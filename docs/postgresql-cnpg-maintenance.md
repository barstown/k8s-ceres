## PostgreSQL and CNPG Maintenance Runbook

Use this runbook for PostgreSQL image upgrades and CNPG hibernation workflows.

### Purpose

- Prevent app write/read errors during PostgreSQL image upgrades.
- Ensure PostgreSQL-dependent apps are intentionally scaled down first.
- Provide a separate, repeatable hibernation flow for maintenance windows.

### Scope

This applies to workloads labeled with:

- `app.ceres.io/depends-on-postgresql=true`

And CNPG clusters (`kind: Cluster` in `postgresql.cnpg.io`).

### Important Constraint

Do not perform PostgreSQL image updates while clusters are hibernated.

- Hibernation removes CNPG Pods.
- Rolling image updates require running Pods to reconcile and roll.
- For image upgrades: keep clusters running (apps can be scaled down).

### Tasks

Each workflow step has a mise task (`kubernetes/mise.toml`). The raw commands
in each section below are what the tasks run; use them for dry runs or when
doing a step by hand.

| Task | Does | Workflow |
| --- | --- | --- |
| `mise run //kubernetes:pg-apps down` | Scale apps to 0, wait until their pods stop | A1, B step 1 |
| `mise run //kubernetes:pg-apps up` | Scale apps to 1 | A4, B step 7 |
| `mise run //kubernetes:pg-hibernation on` | Suspend Flux owners, hibernate clusters | B1 |
| `mise run //kubernetes:pg-hibernation off` | Wake clusters, wait for all instances ready, resume Flux owners | B2 |
| `mise run //kubernetes:pg-maintenance start` | `pg-apps down`, then `pg-hibernation on` | B steps 1-3 |
| `mise run //kubernetes:pg-maintenance end` | `pg-hibernation off`, then `pg-apps up` | B steps 5-7 |

### Workflow A: PostgreSQL Image Upgrade (No Hibernation)

1. Scale down PostgreSQL-dependent apps.
2. Merge/apply PostgreSQL image changes while CNPG clusters remain running.
3. Verify CNPG clusters are healthy.
4. Scale applications back up.

#### A1) Pre-Merge App Scale-Down

Task: `mise run //kubernetes:pg-apps down`

1. Validate which Deployments will be scaled down (dry run).

    ```bash
    kubectl get deploy -A -l app.ceres.io/depends-on-postgresql=true -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " scale deploy " + .metadata.name + " --replicas=0"'
    ```

2. Execute the generated scale-down commands.

    ```bash
    kubectl get deploy -A -l app.ceres.io/depends-on-postgresql=true -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " scale deploy " + .metadata.name + " --replicas=0"' \
    | sh
    ```

3. Verify all matching Deployments are scaled to zero.

    ```bash
    kubectl get deploy -A -l app.ceres.io/depends-on-postgresql=true \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,REPLICAS:.spec.replicas,READY:.status.readyReplicas
    ```

Expected result: `REPLICAS` is `0` for all listed Deployments.

#### A2) Merge/Apply PostgreSQL Image Updates

Proceed with PostgreSQL image update merge once app scale-down is confirmed.

Clusters get their image from the `postgresql-standard-trixie`
ClusterImageCatalog (`kubernetes/apps/cnpg-system/cloudnative-pg/catalog/`),
one entry per PostgreSQL major. Renovate bumps the digest there, so one merge
rolls every cluster on that major at the same time. Renovate never moves an
entry to a new major.

For a major upgrade, add the new major to the catalog if it isn't there, then
move one cluster at a time by patching `spec.imageCatalogRef.major` in that
app's `kustomization.yaml` (the shared component in `kubernetes/components/cnpg`
sets `18`). Read the CNPG major upgrade docs for the installed version first.

#### A3) Verify CNPG Clusters Are Healthy

```bash
kubectl get clusters.postgresql.cnpg.io -A
```

#### A4) Post-Upgrade App Scale-Up

Task: `mise run //kubernetes:pg-apps up`

Current default for these apps is one instance each. These apps are
HelmReleases without drift detection, so Flux will not correct a different
replica count until the release's next Helm upgrade.

1. Validate which Deployments will be scaled up (dry run).

    ```bash
    kubectl get deploy -A -l app.ceres.io/depends-on-postgresql=true -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " scale deploy " + .metadata.name + " --replicas=1"'
    ```

2. Execute the generated scale-up commands.

    ```bash
    kubectl get deploy -A -l app.ceres.io/depends-on-postgresql=true -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " scale deploy " + .metadata.name + " --replicas=1"' \
    | sh
    ```

3. Verify Deployments are healthy.

    ```bash
    kubectl get deploy -A -l app.ceres.io/depends-on-postgresql=true \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,REPLICAS:.spec.replicas,READY:.status.readyReplicas
    ```

Expected result: `REPLICAS=1` and `READY=1` (or equal to desired replicas) for
each Deployment.

### Workflow B: CNPG Hibernation for Other Maintenance

Use this when you intentionally want all CNPG database Pods stopped.

Because `cnpg.io/hibernation` is now defined in Git (default `off`), Flux
reconciliation must be suspended for the owning Kustomizations before applying
manual hibernation annotations.

Recommended sequence (`mise run //kubernetes:pg-maintenance start` runs steps
1-3, `end` runs steps 5-7):

1. Scale down PostgreSQL-dependent apps.
2. Suspend Flux reconciliation for CNPG cluster owners.
3. Hibernate CNPG clusters.
4. Perform maintenance that does not require running PostgreSQL Pods.
5. Unhibernate clusters and verify health.
6. Resume Flux reconciliation for CNPG cluster owners.
7. Scale applications back up.

#### B1) Hibernate All CNPG Clusters

Task: `mise run //kubernetes:pg-hibernation on`

1. Suspend Flux reconciliation for Kustomizations that own CNPG clusters.

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A -o json \
    | yq -r '.items[] | .metadata.labels."kustomize.toolkit.fluxcd.io/name" | select(. != null and . != "")' \
    | sort -u \
    | xargs -r -I{} flux --namespace flux-system suspend kustomization {}
    ```

2. Dry run: print hibernation commands (no changes made).

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " annotate cluster.postgresql.cnpg.io " + .metadata.name + " --overwrite --field-manager=flux-client-side-apply cnpg.io/hibernation=on"'
    ```

3. Execute hibernation.

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " annotate cluster.postgresql.cnpg.io " + .metadata.name + " --overwrite --field-manager=flux-client-side-apply cnpg.io/hibernation=on"' \
    | sh
    ```

4. Verify annotation:

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A \
    -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,HIBERNATION:.metadata.annotations.cnpg\.io/hibernation
    ```

#### B2) Unhibernate All CNPG Clusters

Task: `mise run //kubernetes:pg-hibernation off` (waits until every cluster is
back to its full instance count before resuming Flux)

1. Dry run: print unhibernate commands.

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " annotate cluster.postgresql.cnpg.io " + .metadata.name + " --overwrite --field-manager=flux-client-side-apply cnpg.io/hibernation=off"'
    ```

2. Execute unhibernate.

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A -o json \
    | yq -r '.items[] | "kubectl -n " + .metadata.namespace + " annotate cluster.postgresql.cnpg.io " + .metadata.name + " --overwrite --field-manager=flux-client-side-apply cnpg.io/hibernation=off"' \
    | sh
    ```

3. Verify cluster Pods return:

    ```bash
    kubectl get pods -A -l cnpg.io/cluster
    ```

4. Resume Flux reconciliation for Kustomizations that own CNPG clusters.

    ```bash
    kubectl get clusters.postgresql.cnpg.io -A -o json \
    | yq -r '.items[] | .metadata.labels."kustomize.toolkit.fluxcd.io/name" | select(. != null and . != "")' \
    | sort -u \
    | xargs -r -I{} flux --namespace flux-system resume kustomization {}
    ```
