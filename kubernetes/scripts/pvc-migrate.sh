#!/usr/bin/env bash
# Moves Flux-managed PVCs to another StorageClass by copying their data with
# pv-migrate. Run through the pvc:* tasks in kubernetes/mise.toml; the manual
# procedure it automates is step 5 of docs/truenas-csi-migration.md.
#
# Each namespace keeps its state in .private/pvc-migrate/<namespace>/ (ignored
# by git): the original PVC manifests, replica counts and the current phase.
# The original manifests are the rollback, so keep that folder until cleanup.
#
#   migrate  new -> stopped -> swapped -> copied
#   copy     swapped|copied -> copied          (retries a copy that failed)
#   finish   copied -> finished                (after the class change is merged)
#   rollback new|stopped|swapped|copied|finished -> rolled-back
#   finish   rolled-back -> rolled-back-done   (after any merged change is reverted)
#   cleanup  finished -> state archived, old volumes deleted
set -euo pipefail

STATE_ROOT="$(git rev-parse --show-toplevel)/.private/pvc-migrate"
OLD_SUFFIX="-old"
WAIT_TIMEOUT=300

log() { mise run //:log "$@"; }
die() {
    log error "$@"
    exit 1
}

confirm() {
    [[ "${usage_yes:-false}" == true ]] && return 0
    gum confirm "$1" || die "Cancelled"
}

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------

state_dir() { echo "${STATE_ROOT}/${NS}"; }

save_state() {
    {
        declare -p NS DEST_SC PHASE PSA_ADDED
        declare -p PVCS HRS KSS
    } | sed -E 's/^declare (-[^ ]+) /declare -g \1 /' >"$(state_dir)/state.env"
}

load_state() {
    local file="${STATE_ROOT}/$1/state.env"
    [[ -f "$file" ]] || die "No migration state for namespace $1 (expected $file)"
    # shellcheck source=/dev/null
    source "$file"
}

set_phase() {
    PHASE="$1"
    save_state
    log info "Phase: ${PHASE}" namespace "$NS"
}

require_phase() {
    local p
    for p in "$@"; do [[ "$PHASE" == "$p" ]] && return 0; done
    die "Namespace ${NS} is in phase '${PHASE}'; this needs one of: $*"
}

orig_json() { echo "$(state_dir)/$1.orig.json"; }
old_pv() { jq -r '.spec.volumeName' "$(orig_json "$1")"; }
src_sc() { jq -r '.spec.storageClassName' "$(orig_json "$1")"; }
new_pv() { cat "$(state_dir)/$1.new-pv" 2>/dev/null || echo none; }

# ---------------------------------------------------------------------------
# Cluster helpers
# ---------------------------------------------------------------------------

# Deployments, StatefulSets and CronJobs whose pod template mounts any of PVCS,
# as "kind name" lines.
workloads() {
    local claims
    claims="$(printf '%s\n' "${PVCS[@]}" | jq -R . | jq -sc .)"
    kubectl get deploy,sts,cronjob -n "$NS" -o json | jq -r --argjson claims "$claims" '
        .items[]
        | (.spec.template.spec // .spec.jobTemplate.spec.template.spec) as $pod
        | select([$pod.volumes[]?.persistentVolumeClaim.claimName] | any(. as $c | $claims | index($c)))
        | "\(.kind) \(.metadata.name)"'
}

# Pods that reference any of the given claims, as "name phase" lines. Finished
# pods count too: PVC protection keeps a claim as long as a scheduled pod lists it.
claim_pods() {
    local claims
    claims="$(printf '%s\n' "$@" | jq -R . | jq -sc .)"
    kubectl get pods -n "$NS" -o json | jq -r --argjson claims "$claims" '
        .items[]
        | select([.spec.volumes[]?.persistentVolumeClaim.claimName] | any(. as $c | $claims | index($c)))
        | "\(.metadata.name) \(.status.phase)"'
}

wait_until() {
    local what="$1"
    shift
    local deadline=$((SECONDS + WAIT_TIMEOUT))
    until "$@"; do
        ((SECONDS < deadline)) || die "Timed out after ${WAIT_TIMEOUT}s waiting for ${what}"
        sleep 5
    done
}

no_running_claim_pods() {
    local out
    out="$(claim_pods "$@")" || return 1
    [[ -z "$out" ]] && return 0
    ! grep -qvE ' (Succeeded|Failed)$' <<<"$out"
}

no_attachments() {
    local pvs
    pvs="$(printf '%s\n' "$@" | jq -R . | jq -sc .)"
    [[ "$(kubectl get volumeattachments -o json | jq --argjson pvs "$pvs" \
        '[.items[] | select(.spec.source.persistentVolumeName as $p | $pvs | index($p))] | length')" == 0 ]]
}

pvc_bound() {
    [[ "$(kubectl get pvc -n "$NS" "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" == Bound ]]
}

pvc_gone() { ! kubectl get pvc -n "$NS" "$1" >/dev/null 2>&1; }
pv_gone() { ! kubectl get pv "$1" >/dev/null 2>&1; }

# Points PV $1 at claim $2 in NS, replacing the whole claimRef so no stale uid
# or resourceVersion is left behind.
bind_pv() {
    local pv="$1" claim="$2" uid
    uid="$(kubectl get pvc -n "$NS" "$claim" -o jsonpath='{.metadata.uid}')"
    kubectl patch pv "$pv" --type json -p "$(jq -nc --arg n "$claim" --arg ns "$NS" --arg uid "$uid" \
        '[{op: "replace", path: "/spec/claimRef",
           value: {apiVersion: "v1", kind: "PersistentVolumeClaim", name: $n, namespace: $ns, uid: $uid}}]')" >/dev/null
    wait_until "claim ${claim} to bind to ${pv}" pvc_bound "$claim"
}

# A PVC manifest built from a saved original: same name, labels and Helm
# annotations, without anything the API server or the PV controller set.
clean_pvc() {
    jq 'del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
            .metadata.managedFields, .metadata.finalizers, .metadata.ownerReferences,
            .metadata.annotations["pv.kubernetes.io/bind-completed"],
            .metadata.annotations["pv.kubernetes.io/bound-by-controller"],
            .metadata.annotations["volume.beta.kubernetes.io/storage-provisioner"],
            .metadata.annotations["volume.kubernetes.io/storage-provisioner"],
            .metadata.annotations["volume.kubernetes.io/selected-node"])' "$1"
}

stop_workloads() {
    local kind name ks hr
    for ks in "${KSS[@]}"; do flux suspend ks "${ks#*/}" -n "${ks%%/*}"; done
    for hr in "${HRS[@]}"; do flux suspend hr "${hr#*/}" -n "${hr%%/*}"; done
    while IFS=$'\t' read -r kind name _; do
        [[ -n "$kind" ]] || continue
        if [[ "$kind" == CronJob ]]; then
            kubecolor patch cronjob "$name" -n "$NS" -p '{"spec":{"suspend":true}}'
        else
            kubecolor scale "$kind" "$name" -n "$NS" --replicas=0
        fi
    done <"$(state_dir)/workloads.tsv"

    log info "Waiting for pods using the claims to stop"
    wait_until "pods to stop" no_running_claim_pods "$@"
    local pod
    while read -r pod _; do
        [[ -n "$pod" ]] || continue
        kubecolor delete pod -n "$NS" "$pod"
    done < <(claim_pods "$@")
}

# ---------------------------------------------------------------------------
# migrate
# ---------------------------------------------------------------------------

cmd_migrate() {
    NS="${usage_namespace:?}"
    DEST_SC="${usage_storage_class:?}"
    eval "PVCS=(${usage_pvc:?})"
    PHASE=new
    PSA_ADDED=0

    [[ ! -e "$(state_dir)" ]] \
        || die "$(state_dir) already exists. Finish, roll back or clean up that migration first."
    kubectl get sc "$DEST_SC" >/dev/null || die "StorageClass ${DEST_SC} does not exist"
    local provisioner
    provisioner="$(kubectl get sc "$DEST_SC" -o jsonpath='{.provisioner}')"

    local pvc json pv pvc_json=() pvc_hrs=() pvc_kss=()
    for pvc in "${PVCS[@]}"; do
        json="$(kubectl get pvc -n "$NS" "$pvc" -o json)" || die "PVC ${NS}/${pvc} not found"
        [[ "$(jq -r '.status.phase' <<<"$json")" == Bound ]] || die "${pvc} is not Bound"
        [[ "$(jq -r '.spec.storageClassName' <<<"$json")" != "$DEST_SC" ]] || die "${pvc} is already on ${DEST_SC}"
        [[ "$(jq '.metadata.ownerReferences // [] | length' <<<"$json")" == 0 ]] \
            || die "${pvc} is owned by $(jq -r '.metadata.ownerReferences[0].kind' <<<"$json"); operator-managed volumes are covered in step 6 of the guide"
        [[ "$(jq -r '.metadata.labels["cnpg.io/cluster"] // ""' <<<"$json")" == "" ]] \
            || die "${pvc} belongs to a CNPG cluster; rebuild instances instead (step 7 of the guide)"
        pvc_gone "${pvc}${OLD_SUFFIX}" || die "${pvc}${OLD_SUFFIX} already exists"
        pv="$(jq -r '.spec.volumeName' <<<"$json")"
        [[ "$(kubectl get pv "$pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}')" == Retain ]] \
            || die "PV ${pv} (${pvc}) is not Retain; deleting its claim would delete the data"

        local hr ks
        hr="$(jq -r '.metadata.labels as $l | if $l["helm.toolkit.fluxcd.io/name"] then
            "\($l["helm.toolkit.fluxcd.io/namespace"])/\($l["helm.toolkit.fluxcd.io/name"])" else "" end' <<<"$json")"
        if [[ -n "$hr" ]]; then
            pvc_hrs+=("$hr")
            ks="$(kubectl get hr -n "${hr%%/*}" "${hr#*/}" -o json | jq -r '.metadata.labels as $l |
                if $l["kustomize.toolkit.fluxcd.io/name"] then
                "\($l["kustomize.toolkit.fluxcd.io/namespace"])/\($l["kustomize.toolkit.fluxcd.io/name"])" else "" end')"
        else
            ks="$(jq -r '.metadata.labels as $l | if $l["kustomize.toolkit.fluxcd.io/name"] then
                "\($l["kustomize.toolkit.fluxcd.io/namespace"])/\($l["kustomize.toolkit.fluxcd.io/name"])" else "" end' <<<"$json")"
        fi
        [[ -n "$ks" ]] || die "${pvc} is not managed by a Flux Kustomization or HelmRelease"
        pvc_kss+=("$ks")
        pvc_json+=("$json")
    done
    mapfile -t HRS < <(printf '%s\n' "${pvc_hrs[@]}" | sort -u | sed '/^$/d')
    mapfile -t KSS < <(printf '%s\n' "${pvc_kss[@]}" | sort -u)

    local wl
    wl="$(workloads)"
    local kind name
    while read -r kind name; do
        [[ -n "$kind" ]] || continue
        [[ "$(kubectl get "$kind" -n "$NS" "$name" -o jsonpath='{.metadata.ownerReferences}')" == "" ]] \
            || die "${kind}/${name} is managed by an operator, which would undo scaling it down"
    done <<<"$wl"

    log info "Plan" namespace "$NS" pvcs "${PVCS[*]}" to "$DEST_SC"
    log info "Will suspend" kustomizations "${KSS[*]}" helmreleases "${HRS[*]:-none}"
    log info "Will stop" workloads "$(tr '\n' ',' <<<"$wl" | sed 's/,$//; s/,/, /g')"
    confirm "Stop these workloads and move ${#PVCS[@]} PVC(s) in ${NS} to ${DEST_SC}?"

    mkdir -p "$(state_dir)"
    local i
    for i in "${!PVCS[@]}"; do printf '%s\n' "${pvc_json[$i]}" >"$(orig_json "${PVCS[$i]}")"; done
    : >"$(state_dir)/workloads.tsv"
    while read -r kind name; do
        [[ -n "$kind" ]] || continue
        if [[ "$kind" == CronJob ]]; then
            printf '%s\t%s\t%s\n' "$kind" "$name" \
                "$(kubectl get cronjob -n "$NS" "$name" -o jsonpath='{.spec.suspend}')" >>"$(state_dir)/workloads.tsv"
        else
            printf '%s\t%s\t%s\n' "$kind" "$name" \
                "$(kubectl get "$kind" -n "$NS" "$name" -o jsonpath='{.spec.replicas}')" >>"$(state_dir)/workloads.tsv"
        fi
    done <<<"$wl"
    save_state

    stop_workloads "${PVCS[@]}"
    local old_pvs=()
    for pvc in "${PVCS[@]}"; do old_pvs+=("$(old_pv "$pvc")"); done
    log info "Waiting for the old volumes to detach"
    wait_until "VolumeAttachments to go" no_attachments "${old_pvs[@]}"
    set_phase stopped

    for pvc in "${PVCS[@]}"; do
        pv="$(old_pv "$pvc")"
        log info "Moving ${pv} to ${pvc}${OLD_SUFFIX}" pvc "$pvc"
        jq --arg name "${pvc}${OLD_SUFFIX}" --arg pv "$pv" '{
            apiVersion: "v1", kind: "PersistentVolumeClaim",
            metadata: {name: $name, namespace: .metadata.namespace, labels: {"ops.ceres.io/pvc-migrate": "source"}},
            spec: (.spec | {accessModes, resources, storageClassName, volumeMode}) + {volumeName: $pv}
        }' "$(orig_json "$pvc")" | kubectl create -f - >/dev/null
        bind_pv "$pv" "${pvc}${OLD_SUFFIX}"
        kubectl delete pvc -n "$NS" "$pvc" --timeout="${WAIT_TIMEOUT}s" >/dev/null

        log info "Creating ${pvc} on ${DEST_SC}" pvc "$pvc"
        clean_pvc "$(orig_json "$pvc")" \
            | jq --arg sc "$DEST_SC" 'del(.spec.volumeName) | .spec.storageClassName = $sc' \
            | kubectl create -f - >/dev/null
        wait_until "${pvc} to bind on ${DEST_SC}" pvc_bound "$pvc"
        kubectl get pvc -n "$NS" "$pvc" -o jsonpath='{.spec.volumeName}' >"$(state_dir)/${pvc}.new-pv"
        [[ "$(kubectl get pv "$(new_pv "$pvc")" -o jsonpath='{.spec.csi.driver}')" == "$provisioner" ]] \
            || die "New PV for ${pvc} is not from ${provisioner}; run pvc:rollback ${NS}"
    done
    set_phase swapped

    copy_data
    set_phase copied

    kubecolor get pvc -n "$NS"
    log info "Data copied. Next: change these classes in git and merge, then run pvc:finish ${NS}"
    for pvc in "${PVCS[@]}"; do log info "Change storage class" pvc "$pvc" from "$(src_sc "$pvc")" to "$DEST_SC"; done
    log warn "Keep the HelmRelease suspended until that change is merged"
}

# pv-migrate's copy pod runs as root with SYS_CHROOT, which the cluster's
# default restricted PodSecurity rejects. Relax a namespace that sets no level
# of its own to baseline for the copy only.
copy_data() {
    local psa pvc
    psa="$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
    if [[ -z "$psa" ]]; then
        PSA_ADDED=1
        save_state
        trap restore_psa EXIT
        kubecolor label ns "$NS" pod-security.kubernetes.io/enforce=baseline
    fi
    for pvc in "${PVCS[@]}"; do
        log info "Copying ${pvc}${OLD_SUFFIX} to ${pvc}" pvc "$pvc"
        pv-migrate --source-namespace "$NS" --source "${pvc}${OLD_SUFFIX}" \
            --dest-namespace "$NS" --dest "$pvc"
    done
    restore_psa
    trap - EXIT
}

restore_psa() {
    [[ "${PSA_ADDED}" == 1 ]] || return 0
    kubecolor label ns "$NS" pod-security.kubernetes.io/enforce-
    PSA_ADDED=0
    save_state
}

# ---------------------------------------------------------------------------
# finish
# ---------------------------------------------------------------------------

cmd_finish() {
    load_state "${usage_namespace:?}"
    require_phase copied rolled-back
    local forward=true
    [[ "$PHASE" == copied ]] || forward=false

    flux reconcile source git flux-system -n flux-system
    local ks
    for ks in "${KSS[@]}"; do
        flux resume ks "${ks#*/}" -n "${ks%%/*}" \
            || die "Kustomization ${ks} failed to apply. Is the git change merged? HelmReleases are still suspended."
    done

    # The Kustomization has now applied the HelmRelease from git while Helm is
    # still suspended. Check its values name the class each PVC is on now, so
    # Helm does not try to change an immutable storageClassName.
    local hr values pvc want
    for hr in "${HRS[@]}"; do
        values="$(kubectl get hr -n "${hr%%/*}" "${hr#*/}" -o json | jq -c '.spec.values // {}')"
        for pvc in "${PVCS[@]}"; do
            if $forward; then want="$DEST_SC"; else want="$(src_sc "$pvc")"; fi
            grep -qF "\"${want}\"" <<<"$values" \
                || die "HelmRelease ${hr} values do not mention ${want}. Is the git change merged? It is still suspended."
        done
        if $forward && grep -qF "\"$(src_sc "${PVCS[0]}")\"" <<<"$values"; then
            log warn "HelmRelease ${hr} values still mention $(src_sc "${PVCS[0]}")" \
                hint "fine if another volume uses it, wrong if it is one of: ${PVCS[*]}"
            confirm "Resume ${hr} anyway?"
        fi
    done

    for hr in "${HRS[@]}"; do
        flux resume hr "${hr#*/}" -n "${hr%%/*}" \
            || die "HelmRelease ${hr} failed. Suspend it now (flux suspend hr ${hr#*/} -n ${hr%%/*}) so remediation cannot replace the PVC, then check its events."
    done

    for pvc in "${PVCS[@]}"; do
        local expect_pv
        if $forward; then expect_pv="$(new_pv "$pvc")"; else expect_pv="$(old_pv "$pvc")"; fi
        [[ "$(kubectl get pvc -n "$NS" "$pvc" -o jsonpath='{.spec.volumeName}')" == "$expect_pv" ]] \
            || die "${pvc} is no longer bound to ${expect_pv}; suspend ${HRS[*]:-${KSS[*]}} and investigate"
    done

    local kind name value
    while IFS=$'\t' read -r kind name value; do
        [[ -n "$kind" ]] || continue
        if [[ "$kind" == CronJob ]]; then
            kubecolor patch cronjob "$name" -n "$NS" -p "{\"spec\":{\"suspend\":${value:-false}}}"
        else
            kubecolor scale "$kind" "$name" -n "$NS" --replicas="${value:-1}"
            kubecolor rollout status "$kind" "$name" -n "$NS" --timeout="${WAIT_TIMEOUT}s"
        fi
    done <"$(state_dir)/workloads.tsv"

    kubecolor get pvc -n "$NS"
    if $forward; then
        set_phase finished
        log info "Check the app has its existing data, then run pvc:cleanup ${NS} once it has run fine for a while"
    else
        set_phase rolled-back-done
        log info "Rolled back. The unused volumes on ${DEST_SC} are Released:"
        for pvc in "${PVCS[@]}"; do log info "Delete when ready" pv "$(new_pv "$pvc")"; done
    fi
}

# ---------------------------------------------------------------------------
# rollback
# ---------------------------------------------------------------------------

cmd_rollback() {
    load_state "${usage_namespace:?}"
    require_phase new stopped swapped copied finished
    confirm "Stop ${NS} and put ${PVCS[*]} back on their original volumes?"

    if [[ "$PHASE" == new ]]; then
        set_phase rolled-back
        log info "Nothing was moved yet. Run pvc:finish ${NS} to resume Flux and restore the workloads"
        return
    fi

    if [[ "$PHASE" == finished ]]; then stop_workloads "${PVCS[@]}"; fi
    local pvc pv
    local claims=()
    for pvc in "${PVCS[@]}"; do claims+=("$pvc" "${pvc}${OLD_SUFFIX}"); done
    wait_until "pods to stop" no_running_claim_pods "${claims[@]}"
    restore_psa

    for pvc in "${PVCS[@]}"; do
        pv="$(old_pv "$pvc")"
        if [[ "$(kubectl get pvc -n "$NS" "$pvc" -o jsonpath='{.spec.volumeName}' 2>/dev/null)" == "$pv" ]] \
            && pvc_bound "$pvc"; then
            log info "${pvc} is already on its original volume" pvc "$pvc"
        else
            if ! pvc_gone "$pvc"; then
                kubectl delete pvc -n "$NS" "$pvc" --timeout="${WAIT_TIMEOUT}s" >/dev/null
            fi
            log info "Restoring ${pvc} on ${pv}" pvc "$pvc"
            clean_pvc "$(orig_json "$pvc")" | kubectl create -f - >/dev/null
            bind_pv "$pv" "$pvc"
        fi
        if ! pvc_gone "${pvc}${OLD_SUFFIX}"; then
            kubectl delete pvc -n "$NS" "${pvc}${OLD_SUFFIX}" --timeout="${WAIT_TIMEOUT}s" >/dev/null
        fi
    done
    set_phase rolled-back

    kubecolor get pvc -n "$NS"
    log info "Next: if the class change was merged, revert it and merge; then run pvc:finish ${NS}"
}

# ---------------------------------------------------------------------------
# cleanup
# ---------------------------------------------------------------------------

cmd_cleanup() {
    load_state "${usage_namespace:?}"
    require_phase finished
    local pvc pv
    for pvc in "${PVCS[@]}"; do log info "Old volume" pvc "$pvc" pv "$(old_pv "$pvc")" class "$(src_sc "$pvc")"; done
    if [[ "${usage_keep_volumes:-false}" == true ]]; then
        confirm "Delete the ${OLD_SUFFIX} claims and old PVs, leaving their zvols on the storage server?"
    else
        confirm "Delete the ${OLD_SUFFIX} claims and old PVs, and have the old driver delete their zvols? This cannot be undone."
    fi

    for pvc in "${PVCS[@]}"; do
        pv="$(old_pv "$pvc")"
        if ! pvc_gone "${pvc}${OLD_SUFFIX}"; then
            kubectl delete pvc -n "$NS" "${pvc}${OLD_SUFFIX}" --timeout="${WAIT_TIMEOUT}s" >/dev/null
        fi
        if [[ "${usage_keep_volumes:-false}" == true ]]; then
            kubectl delete pv "$pv" --timeout="${WAIT_TIMEOUT}s" >/dev/null
        else
            kubectl patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null
            wait_until "the old driver to delete ${pv}" pv_gone "$pv"
        fi
        log info "Removed old volume" pvc "$pvc" pv "$pv"
    done

    local done_dir
    done_dir="$(state_dir).done-$(date +%Y%m%dT%H%M%S)"
    mv "$(state_dir)" "$done_dir"
    log info "Migration of ${NS} complete" state "$done_dir"
}

# ---------------------------------------------------------------------------
# copy
# ---------------------------------------------------------------------------

cmd_copy() {
    load_state "${usage_namespace:?}"
    require_phase swapped copied
    copy_data
    set_phase copied
    log info "Data copied. Next: change the classes in git and merge, then run pvc:finish ${NS}"
}

case "${1:-}" in
migrate) cmd_migrate ;;
copy) cmd_copy ;;
finish) cmd_finish ;;
rollback) cmd_rollback ;;
cleanup) cmd_cleanup ;;
*) die "Usage: $0 migrate|copy|finish|rollback|cleanup (run through the pvc:* mise tasks)" ;;
esac
