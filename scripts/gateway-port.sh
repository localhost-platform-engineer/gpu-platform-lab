#!/usr/bin/env bash
# Prints the localhost port that reaches the lab Gateway from your Mac.
#
# How the path works on macOS + Docker Desktop:
#   Mac localhost:<port>  ->  kindccm-* container (Envoy, started by cloud-provider-kind,
#   its IP == the Service's LoadBalancer IP)  ->  nodes with a ready gateway proxy  ->  pods
# The host port is ephemeral (Docker picks it), so we look it up instead of hard-coding it.
set -euo pipefail
CTX="${KUBE_CONTEXT:-kind-kind}"

ip=$(kubectl --context "$CTX" -n envoy-gateway-system get svc \
  -l gateway.envoyproxy.io/owning-gateway-name=lab \
  -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
if [ -z "$ip" ]; then
  echo "No LoadBalancer IP on the gateway Service yet. Is 'make lb' running in another terminal?" >&2
  exit 1
fi

for c in $(docker ps -q --filter name=kindccm); do
  if docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$c" | grep -qw "$ip"; then
    docker port "$c" 80/tcp | head -1 | sed 's/.*://'
    exit 0
  fi
done
echo "Found LoadBalancer IP $ip but no kindccm container for it yet; wait a few seconds." >&2
exit 1
