## Cluster Hardening

Plan for hardening the cluster, in priority order. As of 2026-11-22.

### Current State

The cluster is 6 Talos v1.14.6 nodes (3 control plane, 3 workers) on 10.0.50.0/24, running Cilium in native routing mode with Envoy Gateway in front. The biggest remaining gap is the namespaces still without network policies.

| Area | Today | Gap |
| --- | --- | --- |
| Pod-to-pod access | Default deny in 39 namespaces; Flux's own policies in `flux-system` | 4 platform namespaces with running pods are unrestricted |
| Traffic between nodes | WireGuard between pods | Host-network traffic plain text (`nodeEncryption` beta) |
| App login | authentik forward auth on 16 routes | OIDC apps still use their own login |
| Edge | CrowdSec bouncer on `envoy-external` | Covers the external gateway only |
| Pod security | Talos PodSecurity admission; `kube-system` privileged | Not reviewed per namespace |
| Visibility | Hubble with UI, metrics and a policy drop alert | None for now |

### 1. Cilium: WireGuard Encryption and Hubble (Easy Win)

This encrypts all pod traffic between nodes, using one Helm values change and no app changes. It keeps traffic private from anything else on the node network. It does not prove which workload is talking (see mutual auth below).

Change in `kubernetes/apps/kube-system/cilium/app/helmrelease.yaml`:

```yaml
encryption:
  enabled: true
  type: wireguard
```

Before rolling out:

- Checked for Cilium 1.20.4: DSR with Geneve dispatch is supported with WireGuard; only non-Geneve DSR leaves redirected north-south traffic unencrypted. Current setting: `loadBalancer.mode: dsr` with `dsrDispatch: geneve`.
- Not now: `encryption.nodeEncryption: true` would also encrypt host-network traffic, but Cilium still marks it beta and skips control-plane nodes by default, so 3 of 6 nodes would stay plain text. Revisit when it leaves beta.
- Expect a short interruption to traffic between nodes as the agents restart; apply at a quiet time.
- Verify with `cilium encrypt status` in an agent pod. Talos includes WireGuard in its kernel.

#### Hubble (Same Change)

Hubble shows every flow Cilium handles: source and destination pod, port, DNS and HTTP details, and whether policy allowed or dropped it. It lets you write network policies from real traffic and see what a new policy broke.

```yaml
hubble:
  enabled: true
  relay:
    enabled: true
  ui:
    enabled: true
  metrics:
    enabled: [dns, drop, tcp, flow, port-distribution, icmp, httpV2]
    serviceMonitor:
      enabled: true
```

- It needs the same agent restart as WireGuard, so one maintenance window covers both.
- After rollout, `hubble observe --verdict DROPPED` shows whether anything broke.
- Hubble UI shows all cluster traffic: route it on `envoy-internal` only and put it behind authentik.
- Cost: a relay pod, a UI pod and some agent memory. Flows are kept in a small in-memory buffer, not stored.

### 2. Network Policies (Biggest Impact)

Move each namespace to default deny, then allow only the flows it needs. This contains a compromised app to its own namespace.

1. Use Hubble (section 1) to see each namespace's real traffic before writing any rules.
2. Write a reusable kustomize component in `kubernetes/components/`: default deny, plus allows for DNS, Envoy gateway ingress and Prometheus scraping.
3. Add per-app allows for its database, outbound internet and the APIs it calls (for example Prowlarr → Sonarr).
4. Roll out one namespace at a time, starting with `authentik` (Postgres reachable only from authentik pods).
5. Last, add cluster-wide rules: block pod access to the node LAN and the Talos/Kubernetes APIs except where needed.

`CiliumNetworkPolicy` can also filter by HTTP path and method where a single port needs finer control.

Pods opt into internet, Kubernetes API and Plex access with `app.ceres.io/egress-*` labels (see `docs/labels.md`). Apps marked "component" need nothing beyond it; the rest also have their own `ciliumnetworkpolicy.yaml`.

#### Namespace Status

Checked against git and the live cluster on 2026-11-22.

Done (40):

| Group | Namespaces |
| --- | --- |
| Identity | authentik (component) |
| Media | sonarr, radarr, lidarr, prowlarr, sabnzbd, seerr, recyclarr, navidrome, audiomuse-ai, kapowarr (component), kavita (component), tautulli (component) |
| Home automation | home-assistant, mosquitto, zigbee2mqtt |
| Photos and records | immich, immich-public-proxy, homebox (component), lubelogger (component), changedetection (component) |
| Tools and exporters | grafana, semaphore, syncthing, chaski, pihole-exporter, unpoller, victoria-logs |
| Scheduled jobs | renovate (component), nebula-sync |
| Platform | flux-system (Flux's built-in policies, see below), kube-state-metrics, silence-operator, gatus-sidecar, system-upgrade, cert-manager, blackbox-exporter, crowdsec, cnpg-system |
| Test | default (component) |

Not done, with running pods (4):

| Namespace | Workloads | Notes |
| --- | --- | --- |
| `network` | Envoy Gateway, cloudflare-tunnel, external-dns | Reaches every backend; edge traffic from outside |
| `victoria-metrics` | operator, vmagent, vmsingle, vmalert, Alertmanager, vmauth, VictoriaLogs (vlsingle) | vmagent scrapes all namespaces and nodes; Alertmanager must accept `silence-operator` on 9093; see [VictoriaLogs Starting Point](#victorialogs-starting-point) |
| `kube-system` | Cilium, CoreDNS, control plane and others | 19 of 32 pods use host networking; do last |
| `democratic-csi` | CSI controller and node plugins | 12 of 19 pods use host networking |

No workloads, so nothing to protect today: `mariadb-operator`, `o11y`, `prometheus-adapter`, `prometheus-operator-crds`, `truenas-csi`, `troubleshooting`. `prometheus-node-exporter` runs on host networking only, which pod policies don't cover.

#### VictoriaLogs Starting Point

VictoriaLogs moved from `victoria-logs` into `victoria-metrics` when it became part of victoria-metrics-k8s-stack, and it lost its policy in the move. Only the collector (`vlagent`) is left in `victoria-logs`. That namespace is privileged because the collector mounts the node's `/var/log`, and it keeps the component plus an egress rule to VictoriaLogs. When `victoria-metrics` gets its policies, start VictoriaLogs from the rules it had in `victoria-logs`:

- Port 9428 (TCP) from vmauth (`app.kubernetes.io/name: vmauth`, now the chart's `vmauth-victoria-metrics-internal`) and from Grafana (`grafana` namespace, `app: grafana`).
- Port 5514 (UDP) from the UDM Pro only (`fromCIDR: 10.0.50.1/32`). The `victoria-logs-syslog` LoadBalancer on `10.0.50.8` maps 514 to it.
- Egress to vmalert on 8080, for the `vmalert.proxyURL` the chart sets.

The component covered the rest, and a namespace policy has to add it:

- Port 9428 from `vlagent` in `victoria-logs`.
- Port 9428 from Envoy, for `vlogs.${SECRET_DOMAIN}`.
- Port 9428 from vmagent, for metrics scraping.
- DNS egress.

Select the pod with `app.kubernetes.io/name: vlsingle`.

#### Flux Uses Its Own Policies

`flux-system` uses Flux's built-in policies (`cluster.networkPolicy: true` in `flux-instance`), not the component. Flux is what applies every other fix, so we use the rules Flux maintains for its own controllers. Custom rules here would be more likely to break later.

| Policy | Pods | Allows |
| --- | --- | --- |
| `allow-egress` | all | All egress; ingress only from `flux-system` |
| `allow-scraping` | all | Port 8080 from any namespace |
| `allow-webhooks` | notification-controller | Port 9292 (GitHub receiver) from any namespace |
| `flux-operator-web` (operator chart) | flux-operator | Ports 9080 (web UI) and 8080 from any namespace |

- This blocks the main risk: source-controller's artifact server (port 9090) is reachable only from Flux's own pods.
- Egress stays open. Because Cilium combines every policy on a pod, egress can't be narrowed later without turning these policies off.
- Verified on 2026-11-22: no drops after rollout, and a request from `default/echo` to source-controller timed out.
- If a change breaks Flux, it can't apply its own fix. Run `flux suspend ks flux-system -n flux-system`, then delete the policies, push the fix and resume.

#### Catching Missed Flows

A Hubble capture only covers its time window. It missed Recyclarr's once-a-day sync, which then failed on 2026-11-16.

For CronJobs, stream `hubble observe --follow --namespace <ns>` from every Cilium agent across a scheduled run. Reading the buffer afterwards misses short jobs. This is how the `nebula-sync` rules were written.

Some flows only happen during rare events and won't show up in any capture. Read the app's code or chart for them. `tuppr` checks that the installer image exists on `factory.talos.dev` before each upgrade, and calls the Talos API on the nodes only while upgrading. The upgrades themselves run as short-lived Jobs (`talos-upgrade`, `kubernetes-upgrade`) with their own labels, so they need their own policy for the Kubernetes API and the Talos API. Its admission webhook is only called when a `TalosUpgrade` or `KubernetesUpgrade` changes.

- Before writing rules, also check each app's settings (UI-configured URLs, scheduled jobs, plugins) for flows the capture may not show.
- The `CiliumPolicyDenied` alert (`kube-system/cilium-rules`) sends to ntfy within about 10 minutes, naming both ends. It also fires briefly when a namespace first gets policies.
- Hubble's flow buffer holds well under a minute of traffic on busy nodes, so check drops soon after a change.
- When a drop is intended and keeps recurring, write it as an `egressDeny` rule. Cilium then reports it as `POLICY_DENY`, which the alert ignores (it only matches `POLICY_DENIED`). Syncthing does this for the private addresses that remote peers announce, which it dials on every reconnect. Plex does it for the same reason: its hourly connection test dials the private addresses of shared servers. It also denies SSDP multicast and NAT-PMP to the node, since neither can work from a pod.
- Node reboots (e.g. Talos upgrades) cause short bursts of drops to `reserved:world`: once a pod's old IP leaves Cilium's IP cache, traffic still sent to it counts as internet traffic. Pods with no workload owner, such as CNPG instances, show up by pod name.

#### Hostname Rules (toFQDNs) and CoreDNS Autopath

A `toFQDNs` rule on its own does not match in this cluster. Pods use `ndots: 5`, so a name with fewer than 5 dots is first looked up with the search domains. CoreDNS `autopath` answers that expanded query (`<name>.<namespace>.svc.cluster.local`) with a CNAME to the real name, and Cilium records the IP only under the expanded name.

This blocked authentik-postgres backups to TrueNAS for about 11 minutes on 2026-11-15, until a CIDR rule was added. That rule (`10.0.10.50/32`, TCP 30292) now lives in the component's `cnpg-instances` policy, so every CNPG namespace gets backups without its own rule.

- LAN targets with fixed IPs: add a `toCIDR` rule for the IP. Keeping the `toFQDNs` rule alongside it is harmless.
- Hostnames whose IPs change: also match the expanded name, e.g. `matchPattern: "<name>.*.svc.cluster.local"`.
- To check what Cilium recorded, run `cilium-dbg fqdn cache list` in the agent on the pod's node.

App policies may apply a few seconds before the component and briefly deny traffic. That gap is accepted.

### 3. SSO with authentik

Put authentik in front of apps so there is one login, with MFA and group-based access.

- **Apps with OIDC** (Grafana, Immich, Semaphore, Homebox, Kavita): use an authentik OIDC provider.
- **Apps without OIDC** (Sonarr, Radarr, Lidarr, Prowlarr, SABnzbd, Tautulli, Changedetection): use a proxy provider in forward auth mode, plus an Envoy Gateway `SecurityPolicy` with `extAuth` on the app's HTTPRoute. No Istio needed.
- Keep `/api` paths that use API keys outside the proxy, and set each app's own auth to External.
- Fail closed: no `failOpen` on these policies.

Done so far: Changedetection, Hubble UI, the media stack (Sonarr, Radarr, Lidarr, Prowlarr, SABnzbd, Kapowarr, Tautulli), the Flux Operator UI, VictoriaMetrics (vmsingle, vmalert, Alertmanager), VictoriaLogs, Zigbee2MQTT and AudioMuse-AI.

- Providers, applications and group bindings are managed by the authentik blueprint `kubernetes/apps/authentik/authentik/app/resources/ceres-access.yaml`. Apps are bound to `home-users`, except Hubble, Flux, VictoriaMetrics and VictoriaLogs, which are `authentik Admins` only. Users and group membership stay in the UI.
- Each HTTPRoute has named `api` and `app` rules, and the `SecurityPolicy` targets the `app` rule.
- Calls between apps go to Services directly and don't pass through authentik.
- Gatus probes these apps on an API path with an annotation, since `/` now redirects to authentik.
- Tautulli has no External auth mode. It needs its admin password cleared and HTTP Proxy enabled (`TAUTULLI_HTTP_PROXY`).
- AudioMuse-AI keeps its own login behind authentik. Its `AUTH_ENABLED=false` turns off auth for every path, API included, and makes every request admin.
- Routes with no API split (Hubble, Flux, VictoriaMetrics, VictoriaLogs, Zigbee2MQTT, AudioMuse-AI) are protected whole. Their Gatus probes follow the redirect to authentik, so they show authentik is up, not the app.

### Deferred: Cilium Mutual Authentication

Deferred while it is beta. It is the closest match to mesh-style mTLS. Cilium uses SPIRE to give each workload a cryptographic identity, and a policy with `authentication.mode: required` makes both ends prove it before traffic flows.

When to revisit:

- It leaves beta in a Cilium release, or its known limitations no longer affect this cluster.
- Network policies (section 2) are in place, since mutual auth is enforced through them.
- The SPIFFE/SPIRE review below is done.

### To Discuss: SPIFFE and SPIRE

This section only lists questions; we'll review them separately. SPIFFE is the standard for workload identity (IDs such as `spiffe://ceres/ns/sonarr/sa/sonarr` and the certificates that prove them). SPIRE is the server and agent that issue them.

- [ ] How SPIRE proves a workload's identity (node and workload attestation) and what it trusts
- [ ] Running SPIRE as Cilium's identity backend versus on its own
- [ ] Where its root CA and data live, and how backup and recovery work
- [ ] What else could use the identities (authentik, Postgres client certs, external services)
- [ ] Running and upgrade cost on Talos

### Checklist

- [x] Enable Cilium WireGuard encryption and Hubble in one change; verify with `cilium encrypt status` and `hubble observe`
- [x] Write the default-deny network policy component
- [x] Lock down the `authentik` namespace
- [x] Alert on network policy drops
- [x] Roll out network policies to the media apps
- [x] Roll out network policies to the remaining app namespaces
- [ ] Roll out network policies to the platform namespaces (see Namespace Status)
- [ ] Decide whether to remove CoreDNS `autopath` before the first internet `toFQDNs` rule
- [x] Put the first app (Changedetection) behind authentik forward auth
- [x] Put Hubble UI and the media stack behind authentik
- [ ] Move apps with OIDC support to authentik OIDC
- [x] Put the Flux Operator web UI, VictoriaMetrics, VictoriaLogs, Zigbee2MQTT and AudioMuse-AI behind authentik
- [ ] Review PodSecurity levels per namespace
- [ ] Review SPIFFE/SPIRE
- [ ] Revisit Cilium mutual auth once it is out of beta
