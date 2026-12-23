# Static list of control-plane addresses, generated from topf.yaml. Workers use
# it to reach trustd and control-plane nodes use it to join etcd, alongside the
# discovery service and Kubernetes endpoints, so neither depends on those being
# up. Unreachable entries are skipped, so a stale list doesn't break anything.
apiVersion: v1alpha1
kind: StaticEndpointsConfig
addresses:
{{- range .Nodes }}
{{- if eq .Role "control-plane" }}
  - "{{ .IP }}"
{{- end }}
{{- end }}
