#!/usr/bin/env bash
# Reproduces the Fluentd mass outage on a rollout when Fluentd is autoscaled
# (KEDA/HPA) and podManagementPolicy is Parallel. See README, "Known issue:
# Fluentd rollout under KEDA".
#
#   1. Hold Fluentd at $REPLICAS through the ScaledObject's minReplicaCount.
#   2. Change the Fluentd pod template through the Logging resource, like an
#      image bump would (here an env var, LAB_ROLLOUT, set to a timestamp).
#   3. Record, side by side, the StatefulSet's spec.replicas (sampled twice
#      a second) and every Fluentd pod event, for $WATCH seconds.
#   4. Restore minReplicaCount 1.
#
# What happens (logging-operator 6.9.0): the operator renders the
# StatefulSet without replicas (scaling.replicas is unset so KEDA can own
# it) and, on any change, sends a full Update. The API server defaults the
# missing replicas to 1, and Parallel removes all the other pods at once
# while pod 0 is replaced. The HPA restores the count ~10-15 s later, and
# the buffer drainer starts Jobs for the "orphaned" PVCs meanwhile.
# Fixed in 6.10.0 (PR #2400): replicas stay put and the pods roll one by one.
#
# Writes the trace to dev/.cache/repro-rollout-<time>.log.
set -euo pipefail

NS="${LOGGING_NAMESPACE:-logging}"
REPLICAS="${REPLICAS:-4}"
WATCH="${WATCH:-90}"
OUT="dev/.cache/repro-rollout-$(date +%Y%m%d-%H%M%S).log"
mkdir -p dev/.cache

restore() {
  kubectl patch scaledobject fluentd -n "$NS" --type merge \
    -p '{"spec":{"minReplicaCount":1}}' >/dev/null 2>&1 || true
}
trap 'restore; kill $(jobs -p) 2>/dev/null || true' EXIT

kubectl get scaledobject fluentd -n "$NS" >/dev/null ||
  { echo "ScaledObject fluentd not found: run make deploy-autoscaling first." >&2; exit 1; }

echo "Holding Fluentd at $REPLICAS replicas (ScaledObject minReplicaCount)..."
kubectl patch scaledobject fluentd -n "$NS" --type merge \
  -p "{\"spec\":{\"minReplicaCount\":$REPLICAS}}" >/dev/null 2>&1
for _ in $(seq 1 60); do
  state=$(kubectl get statefulset/lab-fluentd -n "$NS" \
    -o jsonpath='{.spec.replicas}/{.status.readyReplicas}/{.status.currentRevision}/{.status.updateRevision}')
  IFS=/ read -r want ready cur upd <<<"$state"
  [[ "$want" == "$REPLICAS" && "$ready" == "$REPLICAS" && "$cur" == "$upd" ]] && break
  sleep 5
done
[[ "$ready" == "$REPLICAS" ]] || { echo "Fluentd never reached $REPLICAS ready replicas ($state)." >&2; exit 1; }
# Let the drainer finish with any PVC from earlier scale-downs.
sleep 10

ts() { date +%H:%M:%S; }
{
  echo "# podManagementPolicy=$(kubectl get sts lab-fluentd -n "$NS" -o jsonpath='{.spec.podManagementPolicy}')" \
    "replicas=$REPLICAS operator=$(kubectl get deploy logging-operator -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].image}')"
} >"$OUT"

# spec.replicas, only when it changes.
(
  prev=""
  for _ in $(seq 1 $((WATCH * 2))); do
    cur=$(kubectl get sts lab-fluentd -n "$NS" -o jsonpath='spec.replicas={.spec.replicas} ready={.status.readyReplicas}')
    [[ "$cur" != "$prev" ]] && echo "$(ts) STS  $cur" && prev="$cur"
    sleep 0.5
  done
) >>"$OUT" &

# Fluentd, placeholder and drainer pods, one line per phase change.
kubectl get pods -n "$NS" -l app.kubernetes.io/name=fluentd -w --output-watch-events --no-headers 2>/dev/null |
  awk '{ k = $2 " " $3 " " $4; if (last[$2] != k) { cmd = "date +%H:%M:%S"; cmd | getline t; close(cmd);
         print t " POD  " $1 " " $2 " " $3 " " $4; fflush(); last[$2] = k } }' >>"$OUT" &

sleep 2
echo "$(ts) >>> Logging change: spec.fluentd.envVars LAB_ROLLOUT (pod template change, like an image bump)" | tee -a "$OUT"
value="$(date +%s)"
if kubectl get logging lab -o jsonpath='{.spec.fluentd.envVars[*].name}' | grep -qw LAB_ROLLOUT; then
  idx=$(kubectl get logging lab -o json | jq '[.spec.fluentd.envVars[].name] | index("LAB_ROLLOUT")')
  kubectl patch logging lab --type json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/fluentd/envVars/$idx/value\",\"value\":\"$value\"}]" >/dev/null
else
  kubectl patch logging lab --type json \
    -p "[{\"op\":\"add\",\"path\":\"/spec/fluentd/envVars\",\"value\":[{\"name\":\"LAB_ROLLOUT\",\"value\":\"$value\"}]}]" >/dev/null
fi

echo "Recording for ${WATCH}s..."
sleep "$WATCH"
kill $(jobs -p) 2>/dev/null || true
wait 2>/dev/null || true

echo
cat "$OUT"
echo
min=$(grep -o 'spec.replicas=[0-9]*' "$OUT" | cut -d= -f2 | sort -n | head -1)
terminating=$(grep -cE 'POD  MODIFIED lab-fluentd-[0-9]+ [0-9]/[0-9] Terminating' "$OUT" || true)
echo "Lowest spec.replicas during the rollout: $min (wanted $REPLICAS)"
if [[ "${min:-$REPLICAS}" -lt "$REPLICAS" ]]; then
  echo "REPRODUCED: the operator's update reset replicas to $min; see the STS lines above."
else
  echo "Not reproduced: replicas stayed at $REPLICAS."
fi
echo "Trace: $OUT"
