#!/bin/bash
# Cluster-level pristine snapshot / reset. Runs on the control plane as root.
# usage: k8s-api.sh snapshot|reset
set -uo pipefail
source /opt/kubelab/lib.sh
export KUBECONFIG=/etc/kubernetes/admin.conf
P=$KL_STATE/pristine/api
CLUSTER_KINDS="namespaces clusterroles clusterrolebindings persistentvolumes storageclasses priorityclasses customresourcedefinitions validatingwebhookconfigurations mutatingwebhookconfigurations validatingadmissionpolicies validatingadmissionpolicybindings ingressclasses runtimeclasses certificatesigningrequests"
SYS_OBJS="configmap/coredns deployment/coredns configmap/kube-proxy daemonset/kube-proxy"
NS_KINDS="deployments,statefulsets,daemonsets,replicasets,jobs,cronjobs,pods,services,configmaps,secrets,serviceaccounts,roles,rolebindings,networkpolicies,ingresses,persistentvolumeclaims,poddisruptionbudgets,horizontalpodautoscalers,resourcequotas,limitranges,leases,endpointslices"

objhash() { kubectl -n kube-system get "$1" -o jsonpath='{.spec.template.spec}{.spec.replicas}{.data}' 2>/dev/null | sha256sum | cut -d' ' -f1; }

snapshot() {
  rm -rf "$P" && mkdir -p "$P" "$KL_STATE/pristine/obj"
  local k o
  for k in $CLUSTER_KINDS; do
    kubectl get "$k" -o name 2>/dev/null | sort >"$P/$k.txt"
  done
  for o in $SYS_OBJS; do
    kubectl -n kube-system get "$o" -o yaml | grep -vE '^\s+(resourceVersion|uid|creationTimestamp|generation):' \
      >"$KL_STATE/pristine/obj/${o%/*}-${o#*/}.yaml"
    objhash "$o" >"$P/$(echo "$o" | tr / -).sum"
  done
  kubectl get nodes -o json | jq -c '[.items[] | {name: .metadata.name, labels: .metadata.labels, taints: (.spec.taints // [])}]' >"$P/nodes.json"
  echo "api snapshot saved"
}

# heal_static_pods — after a manifest was replaced, the kubelet can occasionally
# leave the old sandbox running next to the new one (port conflicts). Keep only the
# newest sandbox of each control-plane component.
heal_static_pods() {
  local c ids
  for c in kube-apiserver kube-controller-manager kube-scheduler etcd; do
    ids=$(crictl pods --name "$c" --state ready -o json 2>/dev/null | jq -r '.items | sort_by(.createdAt) | .[:-1][] | .id')
    for id in $ids; do echo "removing stale $c sandbox $id"; crictl stopp "$id" >/dev/null 2>&1; crictl rmp "$id" >/dev/null 2>&1; done
  done
}

# apiserver_trim — exercises that install large CRD sets (Argo CD, Kyverno, Prometheus…) and
# the reset that deletes them again make the API server's memory grow each round, until the
# control plane runs out. Restart it when it holds more than 1 GiB (the kubelet starts it again).
apiserver_trim() {
  local rss
  rss=$(ps -C kube-apiserver -o rss= 2>/dev/null | sort -n | tail -1)
  [ -n "$rss" ] && [ "$rss" -gt 1048576 ] || return 0
  echo "restarting kube-apiserver (using $((rss / 1024)) MiB)"
  crictl ps --name kube-apiserver -q 2>/dev/null | xargs -r crictl stop >/dev/null 2>&1
  sleep 5
  wait_api 240 || { heal_static_pods; wait_api 240; }
}

# kubeadm's discovery ConfigMap + its RBAC are needed to join nodes
ensure_cluster_info() {
  if ! kubectl -n kube-public get configmap cluster-info >/dev/null 2>&1 ||
     ! kubectl -n kube-public get role kubeadm:bootstrap-signer-clusterinfo >/dev/null 2>&1; then
    kubeadm init phase bootstrap-token --kubeconfig /etc/kubernetes/admin.conf >/dev/null 2>&1 && echo "restored cluster-info"
  fi
}

reset() {
  if ! wait_api 90; then
    heal_static_pods
    wait_api 240 || { echo "API server not reachable" >&2; exit 1; }
  fi
  local k o n
  # kube-system core objects
  for o in $SYS_OBJS; do
    if [ "$(objhash "$o")" != "$(cat "$P/$(echo "$o" | tr / -).sum")" ]; then
      kl_restore_obj "${o%/*}" "${o#*/}" && echo "restored kube-system $o"
    fi
  done
  # exercise clean-up hooks (after core objects are back)
  /opt/kubelab/hooks.sh
  # a node removed from the cluster (kubectl delete node, half-done rejoin) joins again
  ensure_cluster_info
  for n in $(jq -r '.[].name' "$P/nodes.json"); do
    kubectl get node "$n" >/dev/null 2>&1 && continue
    [ "$n" = node01 ] || continue
    echo "node $n is missing — joining it again"
    join=$(kubeadm token create --ttl 10m --print-join-command 2>/dev/null | tail -1)
    on_node01 "kubeadm reset -f >/dev/null 2>&1; $join --node-name node01 >/dev/null 2>&1" || echo "warning: rejoin of $n failed"
    kubectl wait --for=create node/"$n" --timeout=60s >/dev/null 2>&1
  done
  # nodes: labels, taints, schedulability
  jq -c '.[]' "$P/nodes.json" | while read -r node; do
    n=$(jq -r .name <<<"$node")
    kubectl uncordon "$n" >/dev/null 2>&1
    want=$(jq -c .labels <<<"$node")
    have=$(kubectl get node "$n" -o json | jq -c .metadata.labels)
    for key in $(jq -rn --argjson w "$want" --argjson h "$have" '$h | keys[] | select($w[.] == null)'); do
      kubectl label node "$n" "$key-" >/dev/null
    done
    jq -rn --argjson w "$want" --argjson h "$have" '$w | to_entries[] | select($h[.key] != .value) | "\(.key)=\(.value)"' |
      xargs -r kubectl label node "$n" --overwrite >/dev/null
    kubectl patch node "$n" --type=merge -p "{\"spec\":{\"taints\":$(jq -c .taints <<<"$node")}}" >/dev/null
  done
  # exercise pods die immediately (no 30s grace period)
  kubectl get ns -o name | sort >/tmp/kl-now
  for n in $(comm -13 "$P/namespaces.txt" /tmp/kl-now) namespace/default namespace/kube-public; do
    kubectl -n "${n#namespace/}" delete pods --all --grace-period=0 --force --wait=false >/dev/null 2>&1
  done
  # admission webhooks served from exercise namespaces (Kyverno, cert-manager, …) fail closed
  # once their pods are gone, and then refuse deleting the other namespaces: drop the webhooks,
  # stop the controllers that would register them again, and drop whatever they re-registered
  local wh
  drop_webhooks() {
    for wh in validatingwebhookconfigurations mutatingwebhookconfigurations; do
      kubectl get "$wh" -o name 2>/dev/null | sort >/tmp/kl-wh
      comm -13 "$P/$wh.txt" /tmp/kl-wh | xargs -r kubectl delete --wait=false >/dev/null 2>&1
    done
  }
  drop_webhooks
  for n in $(comm -13 "$P/namespaces.txt" /tmp/kl-now); do
    kubectl -n "${n#namespace/}" delete deploy,statefulset,daemonset --all --wait=false >/dev/null 2>&1
  done
  for n in $(comm -13 "$P/namespaces.txt" /tmp/kl-now); do
    kubectl -n "${n#namespace/}" wait --for=delete pod --all --timeout=60s >/dev/null 2>&1
  done
  drop_webhooks
  # namespaced junk in default + kube-public (never the objects the cluster itself owns)
  for n in default kube-public; do
    kubectl -n "$n" get "$NS_KINDS" -o name 2>/dev/null |
      grep -vE '/(kubernetes|cluster-info|kube-root-ca\.crt|default|kubeadm:.*|system:.*)$' |
      xargs -r kubectl -n "$n" delete --wait=false --ignore-not-found >/dev/null 2>&1
  done
  ensure_cluster_info
  # cluster-scoped objects that were not there at snapshot time
  for k in $CLUSTER_KINDS; do
    kubectl get "$k" -o name 2>/dev/null | sort >/tmp/kl-now
    comm -13 "$P/$k.txt" /tmp/kl-now | xargs -r kubectl delete --wait=false >/dev/null 2>&1
  done
  # wait for extra namespaces to vanish; strip finalizers if stuck
  local end=$((SECONDS + 150))
  while true; do
    kubectl get ns -o name | sort >/tmp/kl-now
    extra=$(comm -13 "$P/namespaces.txt" /tmp/kl-now)
    [ -z "$extra" ] && break
    if [ $SECONDS -ge $((end - 60)) ]; then
      for n in $extra; do
        n=${n#namespace/}
        for r in $(kubectl api-resources --verbs=list --namespaced -o name 2>/dev/null); do
          kubectl -n "$n" get "$r" -o name 2>/dev/null | xargs -r -I{} kubectl -n "$n" patch {} --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
        done
        kubectl get ns "$n" -o json | jq '.spec.finalizers=[]' | kubectl replace --raw "/api/v1/namespaces/$n/finalize" -f - >/dev/null 2>&1
      done
    fi
    [ $SECONDS -ge $end ] && { echo "warning: namespaces still terminating: $extra"; break; }
    sleep 3
  done
  # CRDs an exercise installed must be gone, or the next exercise installing them again is
  # refused ("create not allowed while custom resource definition is terminating")
  # A CRD only goes once every instance of it is gone, so an instance held by a finalizer
  # (or a slow cleanup) keeps it terminating: after a minute strip the instances' finalizers,
  # delete them, and wait again
  kubectl get crd -o name | sort >/tmp/kl-now
  local crds; crds=$(comm -13 "$P/customresourcedefinitions.txt" /tmp/kl-now)
  if [ -n "$crds" ] && ! echo "$crds" | xargs kubectl wait --for=delete --timeout=60s >/dev/null 2>&1; then
    local c ns name
    for c in $crds; do
      c=${c#*/}
      kubectl get "$c" -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null |
        while read -r ns name; do
          [ -z "$name" ] && { name=$ns; ns=; }
          kubectl ${ns:+-n "$ns"} patch "$c" "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
          kubectl ${ns:+-n "$ns"} delete "$c" "$name" --wait=false --ignore-not-found >/dev/null 2>&1
        done
    done
    kubectl get crd -o name | sort >/tmp/kl-now
    comm -13 "$P/customresourcedefinitions.txt" /tmp/kl-now | xargs -r kubectl wait --for=delete --timeout=120s >/dev/null 2>&1 ||
      echo "warning: custom resource definitions still terminating:" $(comm -13 "$P/customresourcedefinitions.txt" /tmp/kl-now)
  fi
  # PVs left behind (Retain policy etc.)
  kubectl get pv -o name | sort >/tmp/kl-now
  comm -13 "$P/persistentvolumes.txt" /tmp/kl-now | xargs -r kubectl patch --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
  apiserver_trim
  # wait for system pods to settle
  kubectl -n kube-system wait --for=condition=Ready pod --all --timeout=180s >/dev/null 2>&1 || echo "warning: some kube-system pods not ready"
  kubectl wait --for=condition=Ready node --all --timeout=180s >/dev/null 2>&1 || echo "warning: some nodes not ready"
  echo "cluster reset"
}

case ${1:-} in
snapshot) snapshot ;;
reset) reset ;;
*) echo "usage: $0 snapshot|reset" >&2; exit 2 ;;
esac
