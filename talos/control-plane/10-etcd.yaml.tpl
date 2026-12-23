{{- /*
Talos 1.15 moved .cluster.etcd to the EtcdMemberConfig document and rejects a
config that sets both. topf generates each node's config for the Talos version
it is running, so pick the format per node while the cluster is mid-upgrade.
.TalosVersion (topf.yaml) is only the fallback for `topf render`, which does
not contact the nodes. Keep only the EtcdMemberConfig branch once every
control-plane node runs Talos 1.15+.
*/ -}}
{{- if semverCompare ">= 1.15.0-0" (.Node.RuntimeData.TalosVersion | default .TalosVersion) }}
apiVersion: v1alpha1
kind: EtcdMemberConfig
extraArgs:
  listen-metrics-urls: http://0.0.0.0:2381
advertisedSubnets:
  - 10.0.50.0/24
{{- else }}
cluster:
  etcd:
    extraArgs:
      listen-metrics-urls: http://0.0.0.0:2381
    advertisedSubnets:
      - 10.0.50.0/24
{{- end }}
