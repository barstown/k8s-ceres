# Migrating from democratic-csi to truenas-csi

How to replace the four democratic-csi `freenas-api-*` drivers with a single
[truenas-csi](https://github.com/truenas/truenas-csi) deployment, and how to move
existing volumes onto it.

democratic-csi's `freenas-api` driver reads `zfs.zvolBlocksize` from the
deployment config only, so each tuned class needed its own deployment. truenas-csi
replaces them with one iSCSI class and one NFS class, served by a single release
(see [Class mapping](#class-mapping)).

Volumes cannot be handed from one CSI driver to the other. Every volume is
**copied** to a new PV, so each workload has a short outage while its data moves.

## Status

truenas-csi has been deployed next to democratic-csi since 2026-12-15 (#2056):
the controller and a node pod on all six nodes are running, and the controller
reaches TrueNAS. No class is the default. Steps 1 and 2 are done, and the trial
(step 4) started with `renovate-cache` on 2026-12-26 instead of the step 3 canary.

Volumes on `truenas-iscsi` as of 2026-12-26:

| Volume                                       | How it moved                                                |
| -------------------------------------------- | ----------------------------------------------------------- |
| `renovate/renovate-cache`                    | Started empty (#2150), the trial volume                     |
| `victoria-metrics/vlsingle-victoria-metrics` | New volume when VictoriaLogs moved to the k8s-stack (#2158) |
| `victoria-metrics/vmalertmanager-…-0`        | Started empty (#2160)                                       |
| `recyclarr/recyclarr`                        | Started empty (#2160)                                       |
| `immich/immich-machine-learning`             | Started empty (#2160)                                       |
| `gatus-sidecar/gatus-sidecar`                | Copied with the `pvc:*` tasks (step 5)                      |

Volumes that hold data worth keeping wait until the trial has been through a node
drain and a Talos upgrade.

The files involved:

| Path                                                           | Purpose                                                                                                                                                                            |
| -------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `kubernetes/apps/truenas-csi/kustomization.yaml`               | Creates the namespace (`privileged` PodSecurity) and includes `./truenas-csi/ks.yaml`                                                                                              |
| `kubernetes/apps/truenas-csi/truenas-csi/ks.yaml`              | Flux Kustomization, depends on `snapshot-controller` in `kube-system`                                                                                                              |
| `kubernetes/apps/truenas-csi/truenas-csi/app/helmrelease.yaml` | Chart source (home-operations `charts-mirror` until upstream publishes OCI, [#83](https://github.com/truenas/truenas-csi/issues/83)), driver, StorageClasses, Talos patch, metrics |
| `kubernetes/apps/truenas-csi/truenas-csi/app/secret.sops.yaml` | API key (`api-key`)                                                                                                                                                                |
| `kubernetes/apps/truenas-csi/truenas-csi/app/podmonitor.yaml`  | Scrapes the node plugin's metrics (port 9810), which count failed `NodeStageVolume` and `NodeUnstageVolume` calls                                                                  |
| `.mise/config.toml`                                            | Adds `pv-migrate`                                                                                                                                                                  |
| `kubernetes/mise.toml`, `kubernetes/scripts/pvc-migrate.sh`    | The `pvc:*` tasks that automate step 5                                                                                                                                             |

## Order relative to the TrueNAS 27 upgrade

TrueNAS 27 removes the REST API. democratic-csi v1.9.5, the latest release, only
speaks REST, and its WebSocket support exists only in the unreleased `next` image,
which in turn drops support for TrueNAS 25.x. truenas-csi uses the WebSocket API
and works on both.

Stay on TrueNAS 25.x until step 9 is finished, then upgrade TrueNAS. Until then,
democratic-csi still provisions, expands and deletes the volumes that have not
moved, and the rollback in step 5 depends on it.

## Class mapping

| democratic-csi class (volblocksize) | truenas-csi class (volblocksize) | PVCs (2026-12-25) |
| ----------------------------------- | -------------------------------- | ----------------- |
| `freenas-api-iscsi` (default, 16K)  | `truenas-iscsi` (16K)            | 35 (8 CNPG)       |
| `freenas-api-iscsi-postgresql` (8K) | `truenas-iscsi` (16K)            | 4 (all CNPG)      |
| `freenas-api-iscsi-sqlite` (4K)     | `truenas-iscsi` (16K)            | 7                 |
| `freenas-api-nfs`                   | `truenas-nfs`                    | 1                 |

The 10 static NFS PVCs (no class) never belonged to democratic-csi and are out of
scope.

The PostgreSQL and SQLite classes are not carried over. On this pool (three
mirror vdevs with a mirrored SLOG) a 4K/16K fio comparison on truenas-csi, run
2026-12-25, measured:

| Test (4K I/O)                         | 4K volblocksize | 16K volblocksize |
| ------------------------------------- | --------------- | ---------------- |
| Random write + `fsync`, queue depth 1 | 613 IOPS        | 604 IOPS         |
| Random write, queue depth 16          | 14.8k IOPS      | 18.9k IOPS       |
| Random 70/30 read/write, depth 16     | 12.4k / 5.3k    | 12.0k / 5.1k     |
| Random read, queue depth 16           | 20.6k IOPS      | 19.1k IOPS       |

The `fsync` case, which is how SQLite commits, is a tie, and 16K has the lower
tail latency under queued writes. The 4K zvols also compress at 1.00x, against
roughly 2-4x for the database volumes at 16K. The 8K PostgreSQL zvols compress at
1.18-1.28x. The busiest iSCSI volume averaged about 13 write IOPS over a week.

Moving from 4K or 8K to 16K needs nothing extra: pv-migrate copies files, and
CNPG rebuilds instances from the primary.

`truenas-iscsi` keeps the current behaviour: xfs, `noatime`, thin zvols
(`sparse`), 4096-byte extents, `Retain`, and online expansion. `truenas-nfs` keeps `nfsvers=3,noatime,nolock` and uses
`nfs.rootSquash: "false"`, which matches the current `maproot root` share. No
truenas-csi class is the default until step 8.

New volumes go under `storage/k8s/ceres/iscsi` and `storage/k8s/ceres/nfs`,
apart from democratic-csi's `storage/k8s/iscsi/v` and `storage/k8s/nfs/v`. The
parent is named after the cluster, not the driver, so the path stays accurate
after democratic-csi is removed, and `storage/k8s/ceres` can carry the cluster's
quota, snapshot task, and replication.

Re-run the inventory before starting, since these counts are a point in time:

```bash
kubectl get pvc -A -o json | jq -r '.items[] | [
  .spec.storageClassName // "-",
  .metadata.namespace + "/" + .metadata.name,
  .spec.resources.requests.storage,
  (.metadata.labels["app.kubernetes.io/managed-by"] // "-")
] | @tsv' | sort | column -t
```

## TrueNAS address

truenas-csi already uses TrueNAS's address on the node subnet, set in three
values in `helmrelease.yaml` (`truenas.url`, `truenas.nfsServer`,
`truenas.iscsiPortal`). democratic-csi's PVs still point at the old address.

[truenas-storage-path-migration.md](truenas-storage-path-migration.md) moves
democratic-csi's volumes to a new address, and most of its work is recreating PVs
by hand because the address is stored in each PV. This migration creates a new PV
for every dynamic volume anyway, so it replaces steps 1, 2, 5, and 6 of that doc.
Steps 3 (DNS, S3, and other consumers such as the `cnpg-instances` network
policy), 7 (static NFS PVs), and 8 (retiring the old address) still apply.

## Cluster policies that affect this migration

- **PodSecurity.** The cluster default (`talos/control-plane/00-cluster.yaml`) is
  `enforce: restricted`. Only a few namespaces override it, and none of the app
  namespaces being migrated, nor `default`, does. Two things here need more:
    - pv-migrate's copy pod runs as root and adds `SYS_CHROOT` to preserve
      ownership. Its `--non-root` flag would pass `restricted` but drops
      ownership, which breaks most apps. Step 5 relaxes the namespace to
      `baseline` for the copy only, except in `crowdsec`, `kapowarr` and
      `sabnzbd`, whose Namespace manifests already set a looser level.
    - The canary pod in step 3 sets a `restricted`-compliant `securityContext`.
- **Network policy.** Every app namespace has the `namespace-defaults`
  CiliumNetworkPolicy from `kubernetes/components/network-policy`: default deny,
  with same-namespace traffic allowed. pv-migrate copies within one namespace, and
  CNPG replicas clone from their primary in the same namespace, so neither needs
  a change. Kubelet and the CSI pods mount volumes from the host network, so the
  policies do not affect iSCSI or NFS traffic.
- **fsGroup.** `csi.truenas.io` has `fsGroupPolicy: File`, democratic-csi had
  `ReadWriteOnceWithFSType`. For iSCSI (RWO with an fstype) nothing changes. For
  NFS, kubelet now applies the pod's `fsGroup` too, which matters for immich
  (step 6).
- **Talos upgrades.** The tuppr TalosUpgrade waits until every CNPG cluster is
  healthy before moving to the next node, so a CNPG instance stuck on a
  truenas-csi volume (#86) stalls an upgrade instead of taking down a database.

## Known issues

Check these upstream before starting, as some may be fixed by then.

- **[#80](https://github.com/truenas/truenas-csi/issues/80), `/etc/iscsi` on
  Talos.** The node DaemonSet's `iscsi-dir` hostPath fails its type check on
  Talos. The HelmRelease's `postRenderers` patch points it at `/var/iscsi` with no
  type check, which matches what democratic-csi uses here
  (`iscsiDirHostPath: /var/iscsi`). The driver runs `iscsiadm` in the host mount
  namespace, so nothing reads that mount. Drop the patch once upstream fixes it.
- **[#86](https://github.com/truenas/truenas-csi/issues/86), stage and unstage
  failures on Talos.** A stray regular file under `/var/lib/iscsi/nodes/`, or a
  stale lock in `/run/lock/iscsi`, makes every `NodeStageVolume` and
  `NodeUnstageVolume` fail with `exit status 6` (`ISCSI_ERR_IDBM`) or a timeout.
  Pods stick in `ContainerCreating` or `Init`, and stale `VolumeAttachment`s cause
  `Multi-Attach` errors. Separately, iSCSI logout is still limited to 3 seconds by
  the pinned `csi-lib-iscsi` (1.4.0 only raised the login timeout). One report, on
  Talos v1.14 with chart 1.4.0, had a CNPG roll leave 7 of 8 instances stuck in
  `Init`. The canary in step 3 and the trial in step 4 check for this, and CNPG
  moves last (step 7).
- **[#91](https://github.com/truenas/truenas-csi/pull/91), no recovery after a
  storage-path outage.** XFS or ext4 mounts that die while TrueNAS is unreachable
  are not recovered. The affected pods need a restart.
- **[#98](https://github.com/truenas/truenas-csi/issues/98), targets not limited
  to the attached node.** `ControllerPublish` does not restrict which initiators
  can log in to a volume's target. With a stale session from #86, two nodes could
  be logged in to the same XFS volume. Check `VolumeAttachment`s after every node
  drain during the trial.
- **[#92](https://github.com/truenas/truenas-csi/issues/92), deprecated login.**
  1.4.0 logs in with `auth.login_with_api_key`, deprecated since TrueNAS 26 but
  still present through API 28.0. [PR #101](https://github.com/truenas/truenas-csi/pull/101)
  adds `auth.login_ex`, which needs the API key owner's username. When it ships,
  add a `username` key next to `api-key` in `truenas-csi-secret` with the chart
  bump. The chart reads it through `truenas.existingSecretUsernameKey` (default
  `username`).
- **Unstage does not flush.** Like democratic-csi, truenas-csi unmounts and logs
  out straight away. See [iscsi-unstage-data-loss.md](iscsi-unstage-data-loss.md).
  The truenas-csi node pods hold no private copies of staging mounts (none mounts
  `/var/lib/kubelet/plugins/kubernetes.io/csi` with propagation `None`), so the
  `mountPropagation` patch the democratic-csi releases need does not apply. The
  writeback sysctls in `talos/all/40-sysctls.yaml` still narrow the window.
- **[#42](https://github.com/truenas/truenas-csi/issues/42), no detached
  snapshots or clones.** Snapshot restores and clones are ZFS clones that stay
  tied to their origin. Nothing here uses VolumeSnapshots today, so the
  VolumeSnapshotClass is left disabled.
- **[#12](https://github.com/truenas/truenas-csi/issues/12), API key scope.**
  TrueNAS cannot scope an API key to a dataset. Sharing Admin can create datasets
  and shares, but deleting datasets needs Full Admin. With `Retain` on every class
  the driver never deletes datasets, so Sharing Admin may be enough, but this has
  not been tested here.
- **No IPv6 iSCSI portals.** Not an issue on this network.

## Prerequisites

- [x] truenas-csi deployed with its API key (steps 1 and 2).
- [x] `snapshot-controller` running in `kube-system`. `ks.yaml` depends on it.
- [x] `pv-migrate` installed by `mise install`.
- [ ] TrueNAS on 25.10 or a later 25.x release, not 27 (see
      [Order relative to the TrueNAS 27 upgrade](#order-relative-to-the-truenas-27-upgrade)).
- [ ] Parent datasets created on TrueNAS. The driver does not create them:
      `storage/k8s/ceres`, `storage/k8s/ceres/iscsi`, and
      `storage/k8s/ceres/nfs`. Set compression on the parent if you want it
      inherited, since the classes do not set `compression`. The canary proves
      this.
- [ ] iSCSI portal listening on the address in `helmrelease.yaml`, and NFS enabled
      with NFSv3. The canary proves this too.
- [ ] Node plugin resources reviewed (see below), before the trial.
- [ ] `kubectl cnpg` plugin, for step 7. It is not managed by mise. Install the
      release matching the operator (1.31.0) from the
      [CloudNativePG releases](https://github.com/cloudnative-pg/cloudnative-pg/releases)
      or with `kubectl krew install cnpg`.
- [ ] Recent ZFS snapshots of `storage/k8s/iscsi/v` and `storage/k8s/nfs/v`.

### Node plugin resources

As of chart 1.4.0, `csi-controller` and `csi-node` request 100m CPU and 128Mi and
are limited to 200m CPU and 256Mi. The sidecars (`csi-provisioner`,
`csi-attacher`, `csi-snapshotter`, `csi-resizer`, `csi-node-driver-registrar`,
`liveness-probe`) have no requests, and unlike `democratic-csi`, the
`truenas-csi` namespace has no `LimitRange` to supply defaults.

The migration runs `mkfs` for every new volume and many stages and unstages in a
row, in `csi-node`, so settle this before the trial rather than after:

- copy `kubernetes/apps/democratic-csi/limitrange.yaml` into the `truenas-csi`
  namespace, so the sidecars get 5m CPU and 16Mi requests;
- override `controller.resources` and `node.resources` to drop the CPU limits,
  and size requests from observed usage.

## 1. Add the API key (done)

The key is in `truenas-csi-secret` under `api-key`. To rotate it:

```bash
sops kubernetes/apps/truenas-csi/truenas-csi/app/secret.sops.yaml
```

## 2. Enable the deployment (done)

To re-check the deployment:

```bash
flux get hr -n truenas-csi
kubectl get pods -n truenas-csi -o wide
kubectl get csidriver csi.truenas.io
kubectl get sc
```

The controller must be `6/6` and the node pods `3/3` on every node. If a node pod
stays in `ContainerCreating`, describe it: a `FailedMount` on `iscsi-dir` means
the postRenderer patch did not apply.

Confirm the controller reaches TrueNAS (`TrueNAS ping successful` every 30s):

```bash
kubectl logs -n truenas-csi deploy/truenas-csi-controller -c csi-controller --tail=50
```

## 3. Canary

Provision one volume per class before moving anything. Nothing existing is
touched, so a failure here costs nothing.

`default` enforces `restricted` PodSecurity, so the pod runs as a non-root user,
and `fsGroup` makes the volume writable for it.

```yaml
# canary.yaml
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
    name: tcsi-canary
    namespace: default
spec:
    accessModes: ["ReadWriteOnce"]
    storageClassName: truenas-iscsi
    resources:
        requests:
            storage: 1Gi
---
apiVersion: v1
kind: Pod
metadata:
    name: tcsi-canary
    namespace: default
spec:
    securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
            type: RuntimeDefault
    containers:
        - name: canary
          image: busybox
          command: ["sh", "-c", "sleep 3600"]
          securityContext:
              allowPrivilegeEscalation: false
              capabilities:
                  drop: ["ALL"]
          volumeMounts:
              - name: data
                mountPath: /data
    volumes:
        - name: data
          persistentVolumeClaim:
              claimName: tcsi-canary
```

```bash
kubectl apply -f canary.yaml
kubectl wait --for=condition=Ready pod/tcsi-canary -n default --timeout=180s
kubectl exec -n default tcsi-canary -- sh -c 'echo ok > /data/test && cat /data/test'
kubectl exec -n default tcsi-canary -- sh -c 'mount | grep /data'     # expect xfs, noatime
```

On TrueNAS, check that the zvol landed under `storage/k8s/ceres/iscsi` with
the class's `volblocksize` (16K).

Repeat with `truenas-nfs` (set
`accessModes: ["ReadWriteMany"]` for NFS, and expect an `nfs` mount from the new
address).

### Exercise the stage and unstage path

#86 shows up on unstage, so a canary that only mounts does not prove much. With
the canary pod running:

```bash
NODE=$(kubectl get pod -n default tcsi-canary -o jsonpath='{.spec.nodeName}')
NODE_IP=$(kubectl get node "$NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')

# restart the node plugin under a mounted volume
kubectl delete pod -n truenas-csi -l app=truenas-csi-node --field-selector spec.nodeName="$NODE"

# move the pod to another node
kubectl exec -n default tcsi-canary -- sync
kubectl delete pod -n default tcsi-canary
kubectl cordon "$NODE"
kubectl apply -f canary.yaml
kubectl wait --for=condition=Ready pod/tcsi-canary -n default --timeout=180s
kubectl exec -n default tcsi-canary -- cat /data/test    # still "ok"
kubectl uncordon "$NODE"

# no failed unstages or stale attachments
kubectl logs -n truenas-csi -l app=truenas-csi-node -c csi-node --tail=200 | grep -iE 'unstage|exit status|deadline'
kubectl get volumeattachments | grep csi.truenas.io

# the old node unmounted XFS before logging out
talosctl -n "$NODE_IP" dmesg | grep -E 'XFS.*(Starting recovery|Block device removal|Unmounting)'
```

A clean unstage logs `Unmounting Filesystem` with no `Block device removal`
before it, and the mount on the new node logs no `Starting recovery`.

### Clean up

Every class uses `Retain`, so the PV and the zvol survive PVC deletion:

```bash
kubectl delete -f canary.yaml
kubectl get pv | grep Released      # delete the canary PVs
```

Then delete the leftover zvols or datasets and their iSCSI targets, extents, or
NFS shares on TrueNAS.

## 4. Trial

Move one or two small volumes whose data does not matter first. `renovate-cache`
was the first: its CronJob attaches and detaches the volume about eight times a
day, often on a different node, which is the path #86 breaks. Leave them for at
least a week, and include a node drain and a Talos upgrade in that time,
since those are the events that exercise unstage. After each, run the
`VolumeAttachment` and `dmesg` checks from step 3 on the nodes involved. Continue
only if nothing got stuck and no volume needed XFS recovery. This query should
return nothing:

```promql
sum by (node, method, code) (increase(truenas_csi_grpc_requests_total{job="truenas-csi-node", code!="OK"}[1d]))
```

## 5. Migrate an app-template volume

This covers the PVCs that app-template creates from `persistence.<name>`, which is
most of them. A PVC's `storageClassName` is immutable, so the old PVC is replaced
by a new one with **the same name** on the new class. Keeping the name means the
git change is only the `storageClass` line, and Helm still owns the PVC.

The old PV is bound to a temporary `<pvc>-old` claim so that pv-migrate can read
it. It stays untouched until the app is verified, which makes it the rollback.

Migrate one namespace at a time, moving all of its volumes together.

### With the `pvc:*` tasks

The tasks in `kubernetes/mise.toml` run the manual procedure below:

```bash
mise run //kubernetes:pvc:migrate <namespace> <pvc>...   # stop, swap claims, copy
# change the class in git and merge
mise run //kubernetes:pvc:finish <namespace>             # resume Flux, restart the app
# check the app has its existing data; after it has run fine for a while:
mise run //kubernetes:pvc:cleanup <namespace>            # delete the old claims and volumes
```

| Task           | Does                                                                                                                                  |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| `pvc:migrate`  | Suspends the owning Kustomization and HelmRelease, stops the workloads that mount the PVCs, swaps the claims, and copies the data     |
| `pvc:copy`     | Retries a copy that failed                                                                                                            |
| `pvc:finish`   | Resumes the Kustomization, checks the HelmRelease values name the PVC's current class, resumes the HelmRelease, and restores replicas |
| `pvc:rollback` | Puts the PVCs back on their original volumes from any phase. Revert the git change if it was merged, then run `pvc:finish`            |
| `pvc:cleanup`  | Deletes the `-old` claims and the old PVs. The old driver deletes the zvols, unless `--keep-volumes` is set                           |

`pvc:migrate` moves to `truenas-iscsi` unless `--storage-class` says otherwise. It
refuses PVCs that are not `Retain`, are owned by an operator or CNPG, or are not
managed by Flux. It suspends CronJobs and deletes finished pods that still list
a claim, since PVC protection would otherwise block the delete. State and the
original PVC manifests are kept in `.private/pvc-migrate/<namespace>/`, which git
ignores, and each task checks the recorded phase before it changes anything.

### Volumes that start empty

A volume with nothing to keep, such as a cache, needs no copy:

```bash
flux suspend ks "$NS" -n "$NS"
flux suspend hr "$NS" -n "$NS"
kubectl scale deploy "$APP" -n "$NS" --replicas=0     # or suspend the CronJob
kubectl delete pvc -n "$NS" "$PVC"
# change the class in git and merge, then:
flux reconcile source git flux-system -n flux-system
flux resume ks "$NS" -n "$NS"
flux resume hr "$NS" -n "$NS"
```

For a CronJob, also delete its finished Jobs before deleting the PVC, or PVC
protection holds the claim until the Jobs' TTL expires. Keep the HelmRelease
suspended until the merge: a Helm upgrade that cannot provision the new PVC rolls
back and recreates it on the old class.

### Manual procedure

What the `pvc:*` tasks do, for reference or for a volume they refuse.

#### Stop the workload

```bash
NS=prowlarr
PVC=prowlarr
NEW_SC=truenas-iscsi

flux suspend ks "$NS" -n "$NS"
flux suspend hr "$NS" -n "$NS"

kubectl get deploy,sts -n "$NS" -o json \
  | jq -r '.items[] | [.kind, .metadata.name, .spec.replicas] | @tsv' | tee "$NS-replicas.tsv"
kubectl scale deploy,sts -n "$NS" --all --replicas=0
```

The HelmRelease must stay suspended until step "Restart". A Helm upgrade
recreates a missing PVC as a new, empty volume.

Wait until no pods use the volume and its attachment is gone:

```bash
kubectl get pods -n "$NS"
OLD_PV=$(kubectl get pvc -n "$NS" "$PVC" -o jsonpath='{.spec.volumeName}')
kubectl get volumeattachments -o json \
  | jq -r --arg pv "$OLD_PV" '.items[] | select(.spec.source.persistentVolumeName == $pv) | .metadata.name'
```

#### Export and recreate

```bash
kubectl get pv "$OLD_PV" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}'   # must be Retain

kubectl get pvc -n "$NS" "$PVC" -o json > "pvc-$PVC.orig.json"

# the new PVC: same name, labels, and Helm annotations, on the new class
jq --arg sc "$NEW_SC" '
  del(.status, .spec.volumeName, .metadata.uid, .metadata.resourceVersion,
      .metadata.creationTimestamp, .metadata.managedFields, .metadata.finalizers,
      .metadata.annotations["pv.kubernetes.io/bind-completed"],
      .metadata.annotations["pv.kubernetes.io/bound-by-controller"],
      .metadata.annotations["volume.beta.kubernetes.io/storage-provisioner"],
      .metadata.annotations["volume.kubernetes.io/storage-provisioner"])
  | .spec.storageClassName = $sc
' "pvc-$PVC.orig.json" > "pvc-$PVC.new.json"

# a temporary claim bound to the old PV
jq --arg pv "$OLD_PV" '
  {apiVersion, kind,
   metadata: {name: (.metadata.name + "-old"), namespace: .metadata.namespace},
   spec: (.spec | del(.dataSource, .dataSourceRef) | .volumeName = $pv)}
' "pvc-$PVC.orig.json" > "pvc-$PVC.old.json"
```

Keep these files until the app is verified. They are the record of which PV held
the data.

```bash
kubectl delete pvc -n "$NS" "$PVC"
kubectl patch pv "$OLD_PV" --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'

kubectl create -f "pvc-$PVC.old.json"
kubectl create -f "pvc-$PVC.new.json"

kubectl get pvc -n "$NS"
```

`$PVC-old` must be `Bound` to `$OLD_PV`, and `$PVC` must be `Bound` to a new PV
whose `spec.csi.driver` is `csi.truenas.io`. Stop if not.

#### Copy

pv-migrate's pod runs as root with `SYS_CHROOT`, which the default `restricted`
PodSecurity rejects. Relax the namespace to `baseline` for the copy only, and
only if its Namespace manifest sets no level of its own. `crowdsec` (`baseline`),
`kapowarr` and `sabnzbd` (`privileged`) already allow the pod and must keep their
labels, because Flux owns them.

```bash
PSA=$(kubectl get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')
echo "${PSA:-restricted (cluster default)}"
[ -z "$PSA" ] && kubectl label ns "$NS" pod-security.kubernetes.io/enforce=baseline

pv-migrate --source-namespace "$NS" --source "$PVC-old" \
           --dest-namespace "$NS" --dest "$PVC"
```

Both PVCs are in the same namespace, so pv-migrate uses its `mount` strategy: one
pod mounts both volumes and runs rsync locally, with no network path. Ownership
and permissions are preserved.

pv-migrate refuses a destination smaller than the source. If a copy is
interrupted, re-running it resumes, because rsync only sends what differs.

#### Point git at the new class

Change `storageClass: freenas-api-iscsi-sqlite` to `storageClass: truenas-iscsi`
under the app's `persistence` in its `helmrelease.yaml`, then commit and push.

The live PVC already has that class, so the Helm upgrade finds nothing to change
on it.

#### Restart

Remove the label only if you added it (`$PSA` was empty):

```bash
[ -z "$PSA" ] && kubectl label ns "$NS" pod-security.kubernetes.io/enforce-
kubectl get ns "$NS" --show-labels        # back to what git sets

flux resume ks "$NS" -n "$NS"
flux resume hr "$NS" -n "$NS"
flux get hr -n "$NS"
```

The Helm upgrade normally restores the replica counts. If not, restore them from
`$NS-replicas.tsv` with `kubectl scale`. Confirm the app has its existing data,
not a first-run screen.

#### Clean up

After the app has run correctly for a while:

```bash
kubectl delete pvc -n "$NS" "$PVC-old"
kubectl delete pv "$OLD_PV"
```

Then delete the old zvol, its target, and its extent on TrueNAS. The zvol name
matches `$OLD_PV` under `storage/k8s/iscsi/v`.

#### Rollback

Before the clean-up, the old data is untouched:

```bash
flux suspend ks "$NS" -n "$NS"
flux suspend hr "$NS" -n "$NS"
kubectl scale deploy,sts -n "$NS" --all --replicas=0

kubectl delete pvc -n "$NS" "$PVC" "$PVC-old"
kubectl patch pv "$OLD_PV" --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'
jq 'del(.status, .metadata.uid, .metadata.resourceVersion,
        .metadata.creationTimestamp, .metadata.managedFields)' \
  "pvc-$PVC.orig.json" | kubectl create -f -
kubectl get pvc -n "$NS" "$PVC"       # Bound to $OLD_PV
[ -z "$PSA" ] && kubectl label ns "$NS" pod-security.kubernetes.io/enforce-
```

Revert the git change, then resume as in "Restart". The truenas-csi PV is left
`Released`; delete it and its zvol once the rollback is verified.

## 6. Special cases

### Operator-managed volumes

`grafana/grafana-pvc` and `victoria-metrics/vmsingle-victoria-metrics` follow
step 5, but their operators recreate PVCs, so stop them first as described in
[truenas-storage-path-migration.md](truenas-storage-path-migration.md#stop-the-workload).
Their classes are set in `kubernetes/apps/grafana/grafana/instance/grafana.yaml`
and `kubernetes/apps/victoria-metrics/victoria-metrics/app/helmrelease.yaml`
(the `vmsingle` storage).

`vmalertmanager` comes from a StatefulSet `volumeClaimTemplate`, which cannot be
changed in place. Its class is the second `storageClassName` in the same
`helmrelease.yaml`. It only holds silences and notification state, so the
simplest path is to let it start empty: change the class in git, then delete the
StatefulSet and its PVC so the operator recreates both. Re-create any silences
you still need.

Do these last among the non-CNPG apps, so monitoring stays up while the others
move.

### Flux-managed PVCs

`immich/immich-library-pvc` (`truenas-nfs`, 100Gi RWX) is defined in
`kubernetes/apps/immich/immich/app/persistentvolumeclaim.yaml`, not by Helm.
`pvc:migrate immich immich-library-pvc --storage-class truenas-nfs` handles it:
it finds the `immich` Kustomization from the PVC's labels. The differences from
other volumes:

- Suspend the `immich` Kustomization before deleting the PVC, as Flux would
  recreate it on the old class.
- The new PVC has no Helm annotations to carry over, which is fine.
- Change `storageClassName` in that file instead of a HelmRelease.
- `immich-server` sets `fsGroup: 2001` with `fsGroupChangePolicy: OnRootMismatch`.
  democratic-csi skipped `fsGroup` on NFS, truenas-csi applies it, so if the
  copied root directory's group is not 2001, the first start recursively changes
  the group of the whole library. Expect that start to be slow.
- immich's CNPG cluster moves in step 7, not here.

It is the largest copy. `pvc:migrate` runs pv-migrate in the foreground, so run
it in `tmux` or `screen`. To let the copy run in the cluster instead, follow the
manual procedure and copy with `--detach`. `immich` sets no PodSecurity level of
its own, so the `baseline` label from step 5 applies, and must stay until the copy
completes:

```bash
kubectl label ns immich pod-security.kubernetes.io/enforce=baseline
pv-migrate --source-namespace immich --source immich-library-pvc-old \
           --dest-namespace immich --dest immich-library-pvc \
           --id immich-library --detach
pv-migrate status immich-library
pv-migrate cleanup immich-library     # after it completes
kubectl label ns immich pod-security.kubernetes.io/enforce-
```

### CronJobs

`pvc:migrate` suspends CronJobs that mount the PVCs and `pvc:finish` restores
them. By hand, suspend the CronJob with
`kubectl patch cronjob <name> -n <ns> -p '{"spec":{"suspend":true}}'`, wait for any
running Job to finish, delete the finished Jobs, and resume it at the end.

## 7. Migrate CloudNativePG clusters

Do not copy these with pv-migrate. Have CNPG rebuild each instance from the
primary instead: a changed `spec.storage.storageClass` only applies to PVCs that
CNPG creates afterwards, so replacing instances moves them.

Do these last, one cluster at a time, and `authentik` last of all, since its
database backs forward auth for other apps. CNPG is where #86 has hit hardest.

| Cluster                                           | Old class                      | New class       | Set in                            |
| ------------------------------------------------- | ------------------------------ | --------------- | --------------------------------- |
| `audiomuse-ai`, `immich`                          | `freenas-api-iscsi-postgresql` | `truenas-iscsi` | component default                 |
| `authentik`, `homebox`, `lubelogger`, `semaphore` | `freenas-api-iscsi`            | `truenas-iscsi` | `CNPG_STORAGE_CLASS` in `ks.yaml` |

All six run two instances, so each has no replica while a clone runs.

1. Take a backup through the barman plugin, the same way the weekly
   ScheduledBackup does, and wait for it to complete:

    ```yaml
    apiVersion: postgresql.cnpg.io/v1
    kind: Backup
    metadata:
        name: immich-postgres-pre-truenas-csi
        namespace: immich
    spec:
        cluster:
            name: immich-postgres
        method: plugin
        pluginConfiguration:
            name: barman-cloud.cloudnative-pg.io
    ```

    ```bash
    kubectl get backup -n immich immich-postgres-pre-truenas-csi -w   # phase: completed
    ```

2. Point the cluster at the new class, then commit and push. The Cluster comes
   from the shared component in `kubernetes/components/cnpg`, whose
   `storageClass` defaults to `freenas-api-iscsi-postgresql`:
    - `authentik`, `homebox`, `lubelogger`, `semaphore`: change
      `CNPG_STORAGE_CLASS` under `postBuild.substitute` in the app's `ks.yaml`
      from `freenas-api-iscsi` to `truenas-iscsi`.
    - `audiomuse-ai`, `immich`: add `CNPG_STORAGE_CLASS: truenas-iscsi` there,
      since they use the default today. Move `audiomuse-ai` first: it is the
      first database to leave the 8K class, and `immich` is still on 8K to
      compare its query latency against.

    Once all six have moved, change the default in
    `kubernetes/components/cnpg/cluster.yaml` to `truenas-iscsi` and drop the
    variable from all six `ks.yaml` files. If Flux reports that the CNPG webhook
    rejected the change, stop and check the CNPG docs for the installed version
    (1.31.0).

3. Replace the instances, using `immich` as the example:

    ```bash
    kubectl cnpg status -n immich immich-postgres        # note the primary; must be healthy

    kubectl cnpg destroy -n immich immich-postgres 2     # replica; replaced on the new class
    kubectl cnpg status -n immich immich-postgres        # wait for 2/2 and streaming

    kubectl cnpg promote -n immich immich-postgres immich-postgres-3   # brief write outage
    kubectl cnpg destroy -n immich immich-postgres 1
    ```

    Instance numbers vary; use the ones `status` shows. If a new instance stays
    in `Init` or `ContainerCreating`, check the node plugin for #86 before
    destroying anything else: the old primary is still the only copy.

4. Confirm both PVCs are on the new class:

    ```bash
    kubectl get pvc -n immich -l cnpg.io/cluster=immich-postgres
    ```

The old PVs stay `Released`. Delete them, then their zvols on TrueNAS.

## 8. Switch the default class

Once every app is on truenas-csi, change the default in one commit, so the
cluster never has two:

- `kubernetes/apps/democratic-csi/freenas-api-iscsi/app/helmrelease.yaml`:
  `defaultClass: false`
- `kubernetes/apps/truenas-csi/truenas-csi/app/helmrelease.yaml`:
  `isDefault: true` on `truenas-iscsi`

```bash
kubectl get sc    # exactly one (default)
```

## 9. Remove democratic-csi

Confirm nothing still uses it:

```bash
kubectl get pv -o json | jq -r '.items[]
  | select(.spec.csi.driver != null and (.spec.csi.driver | startswith("freenas-api")))
  | [.metadata.name, .status.phase, (.spec.claimRef.namespace // "-") + "/" + (.spec.claimRef.name // "-")] | @tsv'
```

Only `Released` PVs you have not cleaned up yet should be listed. Then:

1. Leave `snapshot-controller` in place. It lives in `kube-system`, ships the
   VolumeSnapshot CRDs that truenas-csi's `csi-snapshotter` sidecar watches, and
   `kubernetes/apps/truenas-csi/truenas-csi/ks.yaml` depends on it.
2. Remove the four `freenas-api-*` entries from
   `kubernetes/apps/democratic-csi/kustomization.yaml`, then the directories.
3. The namespace has `prune: disabled`, so delete it by hand once empty.
4. Delete the remaining zvols, datasets, targets, extents, and shares under
   `storage/k8s/iscsi` and `storage/k8s/nfs` on TrueNAS.
5. The "Process registry/tag dependencies" custom manager in `.renovaterc.json5`
   only matches the democratic-csi HelmReleases today. Remove it if nothing else
   has started using `registry:` and `tag:` pairs.
6. The `mountPropagation` postRenderer and the `iscsi-unstage-data-loss.md`
   mitigations that name democratic-csi go with it. Update that doc to say so.
7. Upgrade TrueNAS to 27. Before that, check whether truenas-csi has shipped
   `auth.login_ex` (#92); if so, add the `username` key first.
