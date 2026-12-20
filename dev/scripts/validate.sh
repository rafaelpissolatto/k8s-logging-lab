#!/usr/bin/env bash
# End-to-end check of the logging lab:
#
#   1. The operator accepted the pipeline: ClusterFlow and ClusterOutput are
#      active with no problems.
#   2. Logs from pods labelled clusterFlow="true" reach Loki, with the
#      stream labels the ClusterOutput sets.
#   3. Logs from pods without the label do not (demo-ignored, and the
#      logging namespace itself).
#   4. Prometheus scrapes the pipeline: Fluent Bit, Fluentd and Loki.
#   5. The HTTPS gateway serves every app with a cert from the local CA.
#
# PIPELINE=queue (make test PIPELINE=queue) checks the queue mode instead:
# the ClusterFlow routes to the taba ClusterOutput, the taba stream and the
# Alloy consumer group are up, and the lines in Loki carry pipeline="queue".
#
# Polls where data needs time to arrive: right after `make setup` the first
# Fluentd buffer flush (10s) and Loki ingestion may not have happened yet.
set -euo pipefail

LOGGING_NAMESPACE="${LOGGING_NAMESPACE:-logging}"
LOKI_NAMESPACE="${LOKI_NAMESPACE:-loki}"
MONITORING_NAMESPACE="${MONITORING_NAMESPACE:-monitoring}"
LOKI_PORT="${LOKI_PORT:-3101}"
PROM_PORT="${PROM_PORT:-9091}"
PIPELINE="${PIPELINE:-direct}"
QUEUE_NAMESPACE="${QUEUE_NAMESPACE:-queue}"
case "$PIPELINE" in
  direct) OUTPUT=loki; OUTPUT_TYPE=loki;     PIPELINE_LABEL=clusterflow ;;
  queue)  OUTPUT=taba; OUTPUT_TYPE=rdkafka2; PIPELINE_LABEL=queue ;;
  *) echo "FAIL: PIPELINE must be direct or queue, not '$PIPELINE'."; exit 1 ;;
esac
echo "Pipeline: $PIPELINE"

PIDS=()
LOGS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  done
  for f in "${LOGS[@]:-}"; do
    [[ -n "$f" ]] && rm -f "$f"
  done
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*"
  exit 1
}

# port_forward <namespace> <svc> <local:remote> <ready-path>
port_forward() {
  local ns="$1" svc="$2" ports="$3" path="$4" log
  log=$(mktemp)
  LOGS+=("$log")
  kubectl port-forward -n "$ns" "svc/$svc" "$ports" >"$log" 2>&1 &
  PIDS+=($!)
  for _ in $(seq 1 30); do
    if curl -sf -o /dev/null "http://localhost:${ports%%:*}$path"; then
      return 0
    fi
    sleep 1
  done
  cat "$log"
  fail "$svc in $ns never answered $path via port-forward after 30s."
}

# --- 1. Pipeline resources -------------------------------------------------
for res in clusterflow/clusterflow-label "clusteroutput/$OUTPUT"; do
  active=$(kubectl get "$res" -n "$LOGGING_NAMESPACE" -o jsonpath='{.status.active}')
  problems=$(kubectl get "$res" -n "$LOGGING_NAMESPACE" -o jsonpath='{.status.problems}')
  if [[ "$active" != "true" ]]; then
    fail "$res is not active (status.active='$active', problems: ${problems:-none})."
  fi
  if [[ -n "$problems" && "$problems" != "[]" ]]; then
    fail "$res reports problems: $problems"
  fi
  echo "PASS: $res is active with no problems."
done
ROUTED=$(kubectl get clusterflow/clusterflow-label -n "$LOGGING_NAMESPACE" -o jsonpath='{.spec.globalOutputRefs[*]}')
[[ "$ROUTED" == "$OUTPUT" ]] || fail "ClusterFlow clusterflow-label routes to '$ROUTED', want '$OUTPUT' for PIPELINE=$PIPELINE: make deploy-logging PIPELINE=$PIPELINE"
echo "PASS: ClusterFlow clusterflow-label routes to $OUTPUT."

# --- Queue: taba stream and the Alloy consumer ------------------------------
if [[ "$PIPELINE" == "queue" ]]; then
  kubectl rollout status statefulset/taba -n "$QUEUE_NAMESPACE" --timeout=60s >/dev/null ||
    fail "taba is not ready in $QUEUE_NAMESPACE: make deploy-queue"
  kubectl rollout status deployment/alloy -n "$QUEUE_NAMESPACE" --timeout=60s >/dev/null ||
    fail "the Alloy consumer is not ready in $QUEUE_NAMESPACE: make deploy-queue"
  # The taba image has no shell: read the API through the service proxy.
  partitions() {
    kubectl get --raw "/api/v1/namespaces/$QUEUE_NAMESPACE/services/taba:8080/proxy/topics/logs/partitions"
  }
  P=$(partitions) || fail "taba has no stream 'logs': make deploy-queue"
  echo "PASS: taba stream 'logs' has $(jq '.partitions | length' <<<"$P") partitions."
  # Fluentd writes and the consumer group "alloy" commits on every partition
  # that got records. Polls: the first Fluentd flush and commit take seconds.
  for _ in $(seq 1 36); do
    P=$(partitions)
    END=$(jq '[.partitions[].endOffset] | add' <<<"$P")
    COMMITTED=$(jq '[.partitions[] | .groups.alloy.committed // 0] | add' <<<"$P")
    [[ "$END" -gt 0 && "$COMMITTED" -gt 0 ]] && break
    sleep 5
  done
  [[ "$END" -gt 0 ]] || fail "no records in the taba stream after 3 minutes: make logs-fluentd"
  [[ "$COMMITTED" -gt 0 ]] || fail "the consumer group 'alloy' committed nothing after 3 minutes: kubectl logs -n $QUEUE_NAMESPACE deploy/alloy"
  LAG=$(jq '[.partitions[] | .groups.alloy.lag // 0] | add' <<<"$P")
  echo "PASS: taba stream 'logs': $END records written, $COMMITTED consumed by group 'alloy' (lag $LAG)."
fi

# --- Fluentd autoscaling (KEDA) --------------------------------------------
POLICY=$(kubectl get statefulset/lab-fluentd -n "$LOGGING_NAMESPACE" -o jsonpath='{.spec.podManagementPolicy}')
[[ "$POLICY" == "Parallel" ]] || fail "lab-fluentd podManagementPolicy is '$POLICY', want Parallel (delete the StatefulSet so the operator recreates it)."
echo "PASS: lab-fluentd uses podManagementPolicy Parallel."

READY=$(kubectl get scaledobject/fluentd -n "$LOGGING_NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
[[ "$READY" == "True" ]] || fail "ScaledObject fluentd is not Ready (Ready=$READY): kubectl describe scaledobject/fluentd -n $LOGGING_NAMESPACE"
# The operator must leave replicas to KEDA: scaling.replicas unset.
if [[ -n "$(kubectl get logging lab -o jsonpath='{.spec.fluentd.scaling.replicas}')" ]]; then
  fail "Logging lab sets spec.fluentd.scaling.replicas: the operator and KEDA would fight over the replica count."
fi
echo "PASS: ScaledObject fluentd is Ready and owns lab-fluentd's replicas (HPA keda-hpa-fluentd)."

# --- Zone-aware Fluent Bit -> Fluentd ---------------------------------------
PROBE=$(kubectl get statefulset/lab-fluentd -n "$LOGGING_NAMESPACE" -o jsonpath='{.spec.template.spec.containers[?(@.name=="fluentd")].readinessProbe.tcpSocket.port}')
[[ "$PROBE" == "24240" ]] || fail "Fluentd has no tcpSocket readiness probe on 24240 (spec.fluentd.readinessProbe)."
echo "PASS: Fluentd is only Ready once it accepts forward connections (tcpSocket 24240)."

TD=$(kubectl get svc lab-fluentd -n "$LOGGING_NAMESPACE" -o jsonpath='{.spec.trafficDistribution}')
[[ "$TD" == "PreferSameZone" ]] || fail "Service lab-fluentd trafficDistribution is '$TD', want PreferSameZone (spec.fluentd.service)."
# Zones that run Fluent Bit but no ready Fluentd pod send their logs cross-zone.
ZONES_FB=$(kubectl get pods -n "$LOGGING_NAMESPACE" -l app.kubernetes.io/name=fluentbit -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' |
  xargs -I{} kubectl get node {} -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}' | sort -u)
ZONES_FD=$(kubectl get endpointslices -n "$LOGGING_NAMESPACE" -l kubernetes.io/service-name=lab-fluentd \
  -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.hints.forZones[0].name}{"\n"}{end}' | sort -u)
[[ -n "$ZONES_FB" && -z "$(echo "$ZONES_FB" | grep -x '')" ]] || fail "Nodes have no topology.kubernetes.io/zone label: make zones."
MISSING=$(comm -23 <(echo "$ZONES_FB") <(echo "$ZONES_FD"))
[[ -z "$MISSING" ]] || fail "No ready, zone-hinted Fluentd endpoint in zone(s): $MISSING (their Fluent Bit goes cross-zone)."
echo "PASS: Service lab-fluentd routes PreferSameZone, and every Fluent Bit zone ($(echo $ZONES_FB)) has a ready Fluentd pod."

# --- 2/3. Logs in Loki -----------------------------------------------------
port_forward "$LOKI_NAMESPACE" loki-gateway "$LOKI_PORT:80" /
LOKI="http://localhost:$LOKI_PORT"

# loki_count <logql-selector> [window]: number of log lines in the window.
loki_count() {
  local selector="$1" window="${2:-10m}"
  curl -s "$LOKI/loki/api/v1/query" \
    --data-urlencode "query=sum(count_over_time($selector[$window]))" |
    jq -r '[.data.result[].value[1] | tonumber] | add // 0'
}

wait_logs() {
  local name="$1" selector="$2" count=0
  echo "Waiting for $name in Loki: $selector"
  for _ in $(seq 1 36); do
    count=$(loki_count "$selector")
    if [[ "$count" -gt 0 ]]; then
      echo "PASS: $name: $count lines in the last 10m."
      return 0
    fi
    sleep 5
  done
  fail "no lines for $selector after 3 minutes."
}

wait_logs "labelled demo (demo-collected)" "{namespace=\"demo-collected\", app=\"log-generator\", pipeline=\"$PIPELINE_LABEL\"}"

# The stream labels the ClusterOutput sets (dev/logging/20-clusteroutput-loki.yaml),
# or, with PIPELINE=queue, the same labels set by Alloy (dev/queue/alloy/alloy.yaml).
STREAM=$(curl -s "$LOKI/loki/api/v1/query_range" \
  --data-urlencode "query={namespace=\"demo-collected\", pipeline=\"$PIPELINE_LABEL\"}" \
  --data-urlencode 'limit=1' --data-urlencode "start=$(( $(date +%s) - 600 ))000000000" |
  jq -c '.data.result[0].stream')
for label in cluster pipeline namespace pod container node app; do
  if [[ "$(jq -r --arg l "$label" '.[$l] // empty' <<<"$STREAM")" == "" ]]; then
    fail "stream is missing the '$label' label: $STREAM"
  fi
done
if jq -e 'has("pod_id") or has("container_id")' <<<"$STREAM" >/dev/null; then
  fail "stream carries high-cardinality labels (pod_id/container_id): $STREAM"
fi
echo "PASS: stream labels: $STREAM"

wait_logs "Loki's own logs (labelled lab component)" "{namespace=\"$LOKI_NAMESPACE\"}"

# Unlabelled pods must stay out of Loki. `make label-ignored` is an exercise
# that labels the demo-ignored pod on purpose; skip that check then.
IGNORED_LABEL=$(kubectl get deployment/log-generator -n demo-ignored \
  -o jsonpath='{.spec.template.metadata.labels.clusterFlow}')
if [[ -z "$IGNORED_LABEL" ]]; then
  # Make sure Fluent Bit does see that pod's logs, so an empty Loki result
  # means "filtered by the ClusterFlow", not "no logs at all".
  if [[ -z "$(kubectl logs -n demo-ignored deploy/log-generator --tail=1 2>/dev/null)" ]]; then
    fail "demo-ignored/log-generator writes no logs; the negative check would prove nothing."
  fi
  # By pod name: earlier runs of make label-ignored legitimately put lines
  # from a labelled pod of this namespace in Loki.
  IGNORED_POD=$(kubectl get pods -n demo-ignored -l app=log-generator \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
  n=$(loki_count "{namespace=\"demo-ignored\", pod=\"$IGNORED_POD\"}" 1h)
  [[ "$n" -eq 0 ]] || fail "$n lines from the unlabelled pod demo-ignored/$IGNORED_POD reached Loki."
  echo "PASS: unlabelled demo-ignored pod: 0 lines in Loki (filtered by the ClusterFlow)."
else
  echo "SKIP: demo-ignored is labelled (make label-ignored); run make unlabel-ignored to restore the negative check."
fi

n=$(loki_count "{namespace=\"$LOGGING_NAMESPACE\"}" 1h)
[[ "$n" -eq 0 ]] || fail "$n lines from the $LOGGING_NAMESPACE namespace reached Loki; the pipeline must not ship its own logs."
echo "PASS: $LOGGING_NAMESPACE namespace (Fluent Bit, Fluentd): 0 lines in Loki."

# --- 4. Pipeline metrics in Prometheus -------------------------------------
port_forward "$MONITORING_NAMESPACE" prometheus-kube-prometheus-prometheus "$PROM_PORT:9090" /-/ready

prom_wait() {
  local name="$1" query="$2" count=0
  for _ in $(seq 1 24); do
    count=$(curl -s "http://localhost:$PROM_PORT/api/v1/query" --data-urlencode "query=$query" |
      jq '.data.result | length')
    if [[ "$count" -gt 0 ]]; then
      echo "PASS: Prometheus has $name ($count series)."
      return 0
    fi
    sleep 5
  done
  fail "no series for $name after 2 minutes. query: $query"
}

prom_wait "Fluent Bit input records" 'fluentbit_input_records_total > 0'
prom_wait "Fluentd output ($OUTPUT_TYPE)" "fluentd_output_status_emit_records{type=\"$OUTPUT_TYPE\"} > 0"
prom_wait "Loki distributor lines received" 'loki_distributor_lines_received_total > 0'

# --- 5. HTTPS gateway ------------------------------------------------------
CA_CERT="${CA_CERT:-dev/gateway/certs/ca.crt}"
HTTP_PORT="${GATEWAY_HTTP_PORT:-80}"
HTTPS_PORT="${GATEWAY_HTTPS_PORT:-443}"

gw_check() {
  local name="$1" url="$2" want="$3" code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert "$CA_CERT" "$url" || true)
  [[ "$code" == "$want" ]] || fail "gateway $name: $url returned ${code:-no response}, want $want."
  echo "PASS: gateway $name: $url -> $code"
}

gw_check "Grafana" "https://grafana.localhost:$HTTPS_PORT/api/health" 200
gw_check "Prometheus" "https://prometheus.localhost:$HTTPS_PORT/-/ready" 200
gw_check "Loki" "https://loki.localhost:$HTTPS_PORT/loki/api/v1/status/buildinfo" 200
gw_check "MinIO console" "https://minio.localhost:$HTTPS_PORT/" 200
gw_check "HTTP -> HTTPS redirect" "http://grafana.localhost:$HTTP_PORT/api/health" 302

if [[ "$PIPELINE" == "queue" ]]; then FLOW="Fluent Bit -> Fluentd -> taba -> Alloy -> Loki"; else FLOW="Fluent Bit -> Fluentd -> Loki"; fi
echo "PASS: logs flow $FLOW for clusterFlow=\"true\" pods only, and every app is served over HTTPS."
