#!/usr/bin/env bash
# Checks kx's Cilium on the kind cluster a `task up` in the current directory reached.
#   cilium-checks.sh <version> <hubble tls method> <hubble|full>
set -euo pipefail
export KUBECONFIG="$PWD/.kube/config"
want="${1:?the Cilium version, e.g. v1.20.5}"
method="${2:?helm or cronJob}"
scope="${3:?hubble or full}"
ks=(-n kube-system)

echo "== the release and its workloads"
helm "${ks[@]}" list
helm "${ks[@]}" list -o json \
  | jq -e --arg c "cilium-${want#v}" 'any(.[]; .chart == $c and .status == "deployed")' >/dev/null \
  || { echo "FAIL  no deployed release of cilium ${want#v}"; exit 1; }
kubectl "${ks[@]}" rollout status ds/cilium --timeout=10m
kubectl "${ks[@]}" rollout status ds/cilium-envoy --timeout=10m
kubectl "${ks[@]}" rollout status deploy/cilium-operator --timeout=10m
kubectl "${ks[@]}" rollout status deploy/hubble-relay --timeout=10m
kubectl "${ks[@]}" rollout status deploy/hubble-ui --timeout=10m
img="$(kubectl "${ks[@]}" get ds cilium -o jsonpath='{.spec.template.spec.containers[0].image}')"
echo "agent image: $img"
case "$img" in *":${want}@"* | *":${want}") ;; *) echo "FAIL  the agent runs $img, not $want"; exit 1 ;; esac
for p in $(kubectl "${ks[@]}" get pods -l k8s-app=cilium -o name); do
  echo "$p: $(kubectl "${ks[@]}" exec "$p" -c cilium-agent -- cilium-dbg status --brief)"
done

echo "== Hubble's certificates, issued by the ${method} method"
if [ "$method" = cronJob ]; then
  kubectl "${ks[@]}" wait job -l k8s-app=hubble-generate-certs --for=condition=Complete --timeout=5m
  kubectl "${ks[@]}" get jobs,cronjobs -l k8s-app=hubble-generate-certs
fi
for s in cilium-ca hubble-server-certs hubble-relay-client-certs; do
  if ! kubectl "${ks[@]}" get secret "$s" >/dev/null 2>&1; then
    echo "secret $s: absent"
    [ "$s" = cilium-ca ] && continue
    echo "FAIL  Hubble has no $s"; exit 1
  fi
  rel="$(kubectl "${ks[@]}" get secret "$s" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')"
  echo "secret $s: created $(kubectl "${ks[@]}" get secret "$s" -o jsonpath='{.metadata.creationTimestamp}'), helm release '${rel:-none}'"
  if [ "$method" = cronJob ] && [ "$s" != cilium-ca ] && [ -n "$rel" ]; then
    echo "FAIL  $s is still the helm release's, not certgen's"; exit 1
  fi
done

echo "== Hubble Relay reaches every node's Hubble server over mTLS"
nodes="$(kubectl get nodes --no-headers | wc -l)"
agent="$(kubectl "${ks[@]}" get pods -l k8s-app=cilium -o name | head -1)"
# The agent runs on the host network, whose resolver does not know cluster names, so
# Relay is addressed by its ClusterIP, which the agent's socket load balancing serves.
relay="$(kubectl "${ks[@]}" get svc hubble-relay -o jsonpath='{.spec.clusterIP}'):80"
ok=
for _ in $(seq 1 30); do
  out="$(kubectl "${ks[@]}" exec "$agent" -c cilium-agent -- hubble status --server "$relay" 2>&1 || true)"
  if grep -q "Connected Nodes: ${nodes}/${nodes}" <<<"$out"; then ok=1; break; fi
  sleep 10
done
echo "$out"
if [ -z "$ok" ]; then
  echo "FAIL  Hubble Relay never reached all ${nodes} nodes"
  kubectl "${ks[@]}" logs deploy/hubble-relay --tail=40 || true
  exit 1
fi
kubectl "${ks[@]}" exec "$agent" -c cilium-agent -- hubble observe --server "$relay" --last 5

[ "$scope" = full ] || exit 0

echo "== a Gateway serves its route in the cluster, and an Ingress serves localhost:80"
ns=kx-proof
kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$ns" create deployment web --image=nginx:1.27-alpine --port=80 --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$ns" expose deployment web --port=80 --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$ns" rollout status deploy/web --timeout=5m
kubectl apply -f - <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: proof
  namespace: ${ns}
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web
  namespace: ${ns}
spec:
  parentRefs:
    - name: proof
  rules:
    - backendRefs:
        - name: web
          port: 80
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: web
  namespace: ${ns}
spec:
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: web
                port:
                  number: 80
YAML
kubectl -n "$ns" wait gateway/proof --for=condition=Accepted --timeout=5m
kubectl -n "$ns" get gateway proof -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
accepted=
for _ in $(seq 1 30); do
  accepted="$(kubectl -n "$ns" get httproute web -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}')"
  [ "$accepted" = True ] && break
  sleep 5
done
echo "HTTPRoute web: Accepted=${accepted:-none}"
[ "$accepted" = True ] || { kubectl -n "$ns" get httproute web -o yaml | tail -30; exit 1; }
kubectl -n "$ns" create job gw-curl --image=curlimages/curl:8.11.1 -- \
  curl -sS -o /dev/null -w '%{http_code}\n' --max-time 10 --retry 20 --retry-all-errors --retry-delay 3 \
  "http://cilium-gateway-proof.${ns}.svc.cluster.local/"
kubectl -n "$ns" wait job/gw-curl --for=condition=Complete --timeout=5m || true
code="$(kubectl -n "$ns" logs job/gw-curl 2>&1 | tail -1)"
echo "GET through cilium-gateway-proof -> ${code}"
[ "$code" = 200 ] || { echo "FAIL  the Gateway's route did not answer 200"; exit 1; }
c=000
for _ in $(seq 1 40); do
  c="$(curl -sS -o /tmp/ingress.out -w '%{http_code}' --max-time 5 http://localhost/ || true)"
  [ "$c" = 200 ] && break
  sleep 3
done
echo "GET http://localhost/ through the Ingress -> ${c}"
[ "$c" = 200 ] && grep -q 'Welcome to nginx' /tmp/ingress.out \
  || { echo "FAIL  the Ingress did not serve localhost:80"; head -c 400 /tmp/ingress.out; exit 1; }
echo "every Cilium check passed"
