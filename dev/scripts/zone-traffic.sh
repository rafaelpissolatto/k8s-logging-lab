#!/usr/bin/env bash
# Which Fluent Bit pods are connected to which Fluentd pods, by zone.
#
# Reads the established connections on Fluentd's forward port (24240) from
# each Fluentd pod's /proc/net/tcp, maps the peer IPs to Fluent Bit pods, and
# compares the zones of both nodes. Prints one snapshot, then SAMPLES more
# snapshots INTERVAL seconds apart (keepalive connections get recycled) and
# a same-zone / cross-zone total.
#
# Usage: zone-traffic.sh   (SAMPLES=12 INTERVAL=5 LOGGING_NAMESPACE=logging)
set -uo pipefail

NS=${LOGGING_NAMESPACE:-logging}
SAMPLES=${SAMPLES:-12}
INTERVAL=${INTERVAL:-5}

node_zone() { kubectl get node "$1" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}'; }

# "ip name zone" for every Fluent Bit pod.
FLUENTBIT=$(kubectl get pods -n "$NS" -l app.kubernetes.io/name=fluentbit \
  -o jsonpath='{range .items[*]}{.status.podIP} {.metadata.name} {.spec.nodeName}{"\n"}{end}' |
  while read -r ip name node; do echo "$ip $name $(node_zone "$node")"; done)
[[ -n "$FLUENTBIT" ]] || { echo "No Fluent Bit pods in $NS."; exit 1; }
if ! echo "$FLUENTBIT" | awk '$3 == "" {exit 1}'; then
  echo "Nodes have no topology.kubernetes.io/zone label: run 'make zones'."
  exit 1
fi

# snapshot [print]: prints "same cross"; with print, one line per Fluentd pod.
snapshot() {
  local same=0 cross=0 pod node zone peers line ip fb
  for pod in $(kubectl get pods -n "$NS" -l app.kubernetes.io/name=fluentd,app.kubernetes.io/component=fluentd -o name); do
    pod=${pod#pod/}
    node=$(kubectl get pod "$pod" -n "$NS" -o jsonpath='{.spec.nodeName}')
    zone=$(node_zone "$node")
    # rem_address of ESTABLISHED (01) sockets whose local port is 24240 (5EB0).
    peers=$(kubectl exec -n "$NS" "$pod" -c fluentd -- cat /proc/net/tcp 2>/dev/null |
      awk '$2 ~ /:5EB0$/ && $4 == "01" {split($3, a, ":"); print a[1]}' | sort -u)
    line=""
    for hex in $peers; do
      ip=$(printf '%d.%d.%d.%d' "0x${hex:6:2}" "0x${hex:4:2}" "0x${hex:2:2}" "0x${hex:0:2}")
      fb=$(echo "$FLUENTBIT" | awk -v ip="$ip" '$1 == ip {print $2 " " $3}')
      [[ -z "$fb" ]] && continue
      line="$line ${fb% *}(${fb#* })"
      if [[ "${fb#* }" == "$zone" ]]; then same=$((same + 1)); else cross=$((cross + 1)); fi
    done
    [[ "${1:-}" == print ]] && echo "  $pod ($zone, $node) <-${line:- none}"
  done
  echo "$same $cross"
}

echo "Fluentd pod (zone, node) <- connected Fluent Bit pods (zone):"
first=$(snapshot print)
echo "$first" | sed '$d'
total_same=0 total_cross=0
read -r s c <<<"$(echo "$first" | tail -1)"
total_same=$((total_same + s)); total_cross=$((total_cross + c))
for _ in $(seq 2 "$SAMPLES"); do
  sleep "$INTERVAL"
  read -r s c <<<"$(snapshot)"
  total_same=$((total_same + s)); total_cross=$((total_cross + c))
done

all=$((total_same + total_cross))
echo
if (( all == 0 )); then
  echo "No forward connections seen (is Fluent Bit sending?)."
  exit 1
fi
echo "Over $SAMPLES samples, ${INTERVAL}s apart: same-zone=$total_same cross-zone=$total_cross ($((100 * total_cross / all))% cross-zone)"
echo "Service lab-fluentd trafficDistribution: $(kubectl get svc lab-fluentd -n "$NS" -o jsonpath='{.spec.trafficDistribution}')"
