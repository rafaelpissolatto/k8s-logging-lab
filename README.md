# Logging lab: logging-operator → Loki

A local [kind](https://kind.sigs.k8s.io/) cluster for learning Kubernetes logging with [kube-logging/logging-operator](https://kube-logging.dev/). Fluent Bit collects container logs. Fluentd keeps only pods labelled **`clusterFlow: "true"`** and sends them to Loki, and you explore them in Grafana.

```mermaid
flowchart LR
  subgraph pods["Pods (any namespace)"]
    a["clusterFlow: #quot;true#quot;<br/>demo-collected, Loki, MinIO,<br/>Grafana, Prometheus"]
    b["no label<br/>demo-ignored, logging"]
  end
  fb["Fluent Bit<br/>FluentbitAgent<br/>(DaemonSet)"]
  fd["Fluentd<br/>Logging<br/>(StatefulSet)"]
  co["ClusterOutput loki"]
  x["dropped"]
  gw["loki-gateway"]
  w["loki-write ×2"]
  r["loki-read ×2"]
  bk["loki-backend"]
  s3[("MinIO<br/>(Silo)")]
  graf["Grafana"]
  a -- "/var/log/containers" --> fb
  b -- "/var/log/containers" --> fb
  fb -- "forward" --> fd
  fd -- "ClusterFlow: match clusterFlow=true" --> co
  fd -. "no match" .-> x
  co -- "push" --> gw
  gw --> w
  w --> s3
  r --> s3
  bk --> s3
  graf -- "LogQL" --> gw
  gw --> r
```

The setup follows the [kubelynx](https://github.com/rafaelpissolatto/kubelynx) lab: the same `make` workflow, the same kind layout (1 control plane + 2 workers), and the same HTTPS gateway on `*.localhost` with a local CA.

## Versions

Latest releases as of 2026-12-20, pinned in the [Makefile](Makefile):

| Component | Chart | Image |
|---|---|---|
| logging-operator | `oci://ghcr.io/kube-logging/helm-charts/logging-operator` **6.10.0** | `ghcr.io/kube-logging/logging-operator:6.10.0` |
| Fluentd | (operator) | `ghcr.io/kube-logging/logging-operator/fluentd:6.10.0-full` (fluentd 1.20.1), used in both modes |
| Fluent Bit | (operator) | `ghcr.io/fluent/fluent-bit:5.2.1` (operator 6.10.0's default) |
| Loki | `grafana-community/loki` **21.6.6** | `docker.io/grafana/loki:3.7.11` |
| Grafana | `grafana-community/grafana` 14.7.1 | `grafana/grafana:13.3.2` |
| MinIO (Silo) | plain manifest | `pgsty/silo:RELEASE.2026-11-12T00-00-00Z` |
| KEDA | `kedacore/keda` **2.21.1** | `ghcr.io/kedacore/keda:2.21.1` |
| kube-prometheus-stack | **96.2.1** | `prometheus/prometheus:v3.17.0-distroless`; node-exporter and kube-state-metrics on (for the Kubernetes dashboards) |
| [dotdc/grafana-dashboards-kubernetes](https://github.com/dotdc/grafana-dashboards-kubernetes) | **v3.3.0** (URLs in [dev/grafana/values.yaml](dev/grafana/values.yaml)) | |
| NGINX Gateway Fabric | 2.8.0 (Gateway API v1.6.3) | |
| taba (`PIPELINE=queue`) | `oci://ghcr.io/rafaelpontani/charts/taba` **0.3.30** | `rafaelpontani/taba:0.3.30` |
| Alloy (`PIPELINE=queue`) | plain manifest | `grafana/alloy:v1.22.1` |

Some notes on these choices:

- **Loki chart.** `grafana/loki` (7.x) now targets Grafana Enterprise Logs and still ships Loki 3.6. The maintained OSS chart, with Loki 3.7.11, is `grafana-community/loki`. Grafana's chart moved there too.
- **Simple scalable mode** (read / write / backend) is deprecated upstream and will be removed in Loki 4. It is fully supported on 3.x and shows the read/write split clearly.
- **MinIO.** The community Loki chart no longer bundles MinIO, and MinIO Inc. stopped publishing images. The lab runs Silo, the maintained fork the Loki chart itself switched to. It is a drop-in replacement: same S3 API and env vars.
- **Fluent Bit.** The lab pins 5.2.1, the latest upstream release and the version operator 6.10.0 is built and tested with.

## Requirements

Docker, kind, kubectl, Helm, jq and openssl. The Docker host needs at least 8 GiB of memory (12 GiB is comfortable; 4+ CPUs recommended) and raised inotify limits, because Fluent Bit watches every container log file. `make setup` checks both first (`make preflight`).

The lab uses host ports 80/443 by default, like kubelynx, so both labs can't run at the same time on the defaults. Run one on other ports, e.g. `make setup GATEWAY_HTTP_PORT=8080 GATEWAY_HTTPS_PORT=8443`.

## Quick start

```sh
make setup            # kind + Prometheus + MinIO + Loki + logging-operator + pipeline + Grafana + demo + gateway
make trust-ca-macos   # once, so browsers trust https://*.localhost
make test             # end-to-end check
make grafana-password # Grafana admin password
```

| URL | What |
|---|---|
| https://grafana.localhost | Grafana (`admin` / `make grafana-password`). Dashboard **Logging lab**, folder **Kubernetes** (global, namespaces, nodes, pods, API server, CoreDNS, Prometheus), or Explore → Loki |
| https://prometheus.localhost | Pipeline metrics |
| https://loki.localhost | Loki API (for `logcli --addr=https://loki.localhost`) |
| https://minio.localhost | Object store console: Loki's chunks and index. Credentials: Secret `loki/minio-credentials` |

To reuse the CA you already trusted for kubelynx instead of trusting a new one:

```sh
make setup CA_DIR=/path/to/kubelynx/dev/gateway/certs
```

## How the pipeline is built

The Helm chart installs only the operator and its CRDs. The pipeline is four plain manifests in [dev/logging/](dev/logging/), applied in order, which you can edit and re-apply (`kubectl apply -f dev/logging/`):

| File | Resource | Does |
|---|---|---|
| [00-logging.yaml](dev/logging/00-logging.yaml) | `Logging` `lab` | Root of the pipeline. Creates the Fluentd StatefulSet (`logging/lab-fluentd`) with a 2 GiB buffer PVC and ServiceMonitors |
| [10-fluentbit-agent.yaml](dev/logging/10-fluentbit-agent.yaml) | `FluentbitAgent` `lab` | The Fluent Bit DaemonSet (`logging/lab-fluentbit`). Tails `/var/log/containers/*.log`, adds Kubernetes metadata including pod labels, and forwards to Fluentd. It does **not** filter. **Config hot reload** is on (as in prod): a `config-reloader` sidecar reloads Fluent Bit in place instead of restarting the DaemonSet |
| [20-clusteroutput-loki.yaml](dev/logging/20-clusteroutput-loki.yaml) | `ClusterOutput` `loki` | Pushes to `loki-gateway` with explicit, low-cardinality stream labels |
| [30-clusterflow.yaml](dev/logging/30-clusterflow.yaml) | `ClusterFlow` `clusterflow-label` | **The rule:** `match: select: labels: clusterFlow: "true"` → `loki` |

The label must be on the **pod** (`spec.template.metadata.labels`), because Fluent Bit's Kubernetes filter reads pod labels. Every lab component that should be collected sets it: Loki (all targets + gateway), MinIO, Grafana, Prometheus and `demo-collected/log-generator`. The `logging` namespace is deliberately left out, so Fluentd never ships its own Loki errors into a loop.

> **Gotcha (operator 6.x):** `metrics: {serviceMonitor: true}` on its own creates nothing. The metrics endpoint is off unless `metrics.enabled: true` is also set. Both manifests set it on Fluent Bit, Fluentd and the Fluentd buffer volume.

See the Fluentd config the operator generated from these resources:

```sh
make fluentd-config
```

### Stream labels in Loki

| Label | From |
|---|---|
| `namespace`, `pod`, `container`, `node` | Kubernetes metadata |
| `app` | pod label `app` (when present) |
| `cluster="logging-lab"`, `pipeline="clusterflow"` | `extra_labels` |

```logql
{namespace="demo-collected"}
{cluster="logging-lab"} |= "error"
sum by (namespace) (rate({cluster="logging-lab"}[1m]))
```

## Queue mode (experiment): Fluentd → taba → Alloy → Loki

`PIPELINE=queue` puts a queue between Fluentd and Loki. The default, `PIPELINE=direct`, is the pipeline described above and does not change.

```mermaid
flowchart LR
  fb["Fluent Bit"] -- "forward" --> fd["Fluentd<br/>ClusterFlow clusterflow-label"]
  fd -- "ClusterOutput taba<br/>(Kafka protocol, rdkafka2)" --> t[("taba<br/>stream logs<br/>4 partitions")]
  t -- "consumer group alloy" --> a["Alloy ×2<br/>(Deployment)"]
  a -- "push" --> gw["loki-gateway"]
```

```sh
make setup PIPELINE=queue            # new lab, queue mode
make deploy-logging PIPELINE=queue   # switch a running lab to the queue (installs taba + Alloy)
make deploy-logging                  # back to direct (taba and Alloy stay; make clean-queue removes them)
make test PIPELINE=queue
make queue-status                    # stream partitions: end offset, committed offset and lag per consumer group
```

| Piece | What |
|---|---|
| [taba](https://github.com/rafaelpontani/taba) | Rust messaging server ([values](dev/queue/taba/values.yaml), chart `oci://ghcr.io/rafaelpontani/charts/taba` **0.3.30**, one-node profile, namespace `queue`). The Kafka gateway is on. The stream `logs` is created by a [Job](dev/queue/taba/topic.yaml) (`PUT /topics/logs`: 4 partitions, 1 day, 256 MiB per partition) |
| [ClusterOutput `taba`](dev/logging/queue/20-clusteroutput-taba.yaml) | The operator's `kafka` output with `use_rdkafka: true`: one Kafka record per log record |
| [ClusterFlow](dev/logging/queue/30-clusterflow.yaml) | Same name and match as the direct one, routed to `taba`, plus a filter that stamps the event time (`event_time_ns`) |
| [Alloy](dev/queue/alloy/alloy.yaml) `grafana/alloy:v1.22.1` | The consumer: one Deployment and a config, no code. `loki.source.kafka` → `loki.process` → `loki.write` |
| Fluentd image | The stock `fluentd:6.10.0-full`, as in direct mode (see below) |

How the two modes compare in Loki: Alloy sets the same stream labels (`namespace`, `pod`, `container`, `node`, `app`, `cluster`), the same line (the record without `kubernetes`, as JSON) and the Fluentd event time as the timestamp. Only `pipeline` differs: `clusterflow` (direct) or `queue`. Dashboards and queries work in both modes, and `{pipeline="queue"}` picks the queued lines.

Why these choices:

- **Kafka protocol on both ends.** Taba's Kafka gateway serves streams (partitioned logs with offsets and consumer groups), not its SQS-like queues. That lets Fluentd use the operator's stock `kafka` output and lets Alloy consume with `loki.source.kafka`, so the consumer needs no code. Its SQS and AMQP gateways would also take Fluentd's `sqs` / `rabbitmq` outputs, but nothing in Alloy reads SQS or AMQP, so the consumer would have to be custom code. The HTTP API is not an option for Fluentd's `http` output: one message per log line means one HTTP request each, because the batch endpoint wants `{"messages":[{"body":…}]}`.
- **Scaling the consumer.** Each Alloy replica joins the group `alloy`, and taba gives partition *p* to member *p mod n*: 2 replicas take 2 partitions each. Beyond 4 replicas (the partition count) extra ones sit idle. Partitions can be raised later, never lowered.
- **One node, no auth.** Lab only. Production taba is ≥ 3 nodes with a root token, SASL/PLAIN on the Kafka gateway (the operator's `username` / `password` / `sasl_over_ssl` fields; the password is a taba token) and the S3 backup.

### The Kafka output and the Fluentd image

In `fluentd:6.9.0-full`, neither `kafka2` nor `rdkafka2` loaded:

```
Unable to activate fluent-plugin-kafka-0.19.8, because bigdecimal-4.1.3 conflicts with bigdecimal (~> 3.1)
```

That image carried bigdecimal 3.3.1, 4.0.1 and 4.1.3. RubyGems activated the newest, and fluent-plugin-kafka pins `~> 3.1`. Operator 6.10.0 fixed it ([#2354](https://github.com/kube-logging/logging-operator/pull/2354), [#2421](https://github.com/kube-logging/logging-operator/pull/2421)): `fluentd:6.10.0-full` ships bigdecimal 3.3.1 only, with fluent-plugin-kafka 0.19.9 and rdkafka 0.31.0, and `fluentd --dry-run` loads `rdkafka2`. The lab's patched image is gone, and switching modes no longer changes the Fluentd image, so it no longer rolls the Fluentd pods.

### Delivery and what to watch

- **Fluentd → taba.** Fluentd uses the same on-disk buffer and `retry_forever` as the Loki output. `required_acks: -1` waits for the write quorum. Compression stays off (librdkafka's default), because taba refuses compressed batches.
- **taba → Alloy.** Offsets are committed per partition for the group `alloy`. A restarted or new consumer resumes from the committed offset, and records stay in the stream until `ttl` / `maxBytes`, not until read.
- **Alloy → Loki.** Alloy commits offsets as it reads, not once Loki has stored the lines. Measured with `make loki-outage` (write path down ~2 min): the lag stayed at 0-20 records the whole time, and the backlog sat in Alloy's memory while `loki.write` retried (10 + 9 batch retries, `loki_write_dropped_entries_total` 0). After `make loki-restore` every minute of the outage was in Loki. `loki.write` gives up on a batch after about 30 min (`max_backoff_retries`), and an Alloy restart during an outage loses what it holds in memory: those offsets are already committed. So the queue frees Fluentd from Loki outages but does not buffer them itself. Making it do that needs a consumer that commits only after Loki accepts the push.
- **Switching modes.** `direct` → `queue` on a running lab lost nothing (the minute of the switch: 82 lines direct + 150 queued, against ~240/min).
- **Event time.** The operator's Kafka output has no `use_event_time`, so the Kafka timestamp is the produce time, up to one `flush_interval` (5 s) late. The queue ClusterFlow writes the event time into `event_time_ns`, and Alloy uses that field as the timestamp and removes it from the line. The Loki timestamps match the record's `time` the same way in both modes: off by 1 ns on ~2-3% of lines, from the Fluent Bit → Fluentd hop.
- **Line format.** The same keys as direct mode, in alphabetical order (Alloy's `toJson`), while direct mode keeps the record's order.

## Fluentd autoscaling (KEDA)

[dev/keda/scaledobject-fluentd.yaml](dev/keda/scaledobject-fluentd.yaml) scales `logging/lab-fluentd` between 1 and 4 replicas, on two Prometheus triggers (the HPA follows whichever asks for more):

| Trigger | Query | Per replica |
|---|---|---|
| `records` | `sum(rate(fluentd_router_records_total[1m]))`: everything Fluent Bit sends | 100 records/s |
| `backlog` | `sum(fluentd_output_status_buffer_queue_length{type=~"loki\|rdkafka2"})`: the output's buffer, Loki or taba (`PIPELINE=queue`) | 5 queued chunks |

For KEDA to own the replica count, [00-logging.yaml](dev/logging/00-logging.yaml) leaves `scaling.replicas` unset; the operator only writes `replicas` when it is > 0. Fluentd also runs with `scaling.podManagementPolicy: Parallel` and `scaling.drain.enabled: true`.

| Scenario | Run | What to watch (`make watch-scaling`, dashboard row "Fluentd autoscaling") |
|---|---|---|
| Load | `make load-on` / `make load-off` (`LOAD_REPLICAS=3` × ~450 records/s, `LOAD_ZONE` to pin it to one zone) | Scales 1 → 4 within ~1 min. On load-off, after the 60 s window, three pods go **at once** (Parallel), and the drainer flushes their orphaned buffer PVCs (`drain-status=drained`) |
| Loki outage | `make loki-outage` / `make loki-restore` | Loki output queue grows, the `backlog` trigger adds replicas that cannot flush either |
| Rollout under KEDA | `make repro-rollout` (`REPLICAS=4`, `WATCH=90`) | The known issue below |

## Zone-aware Fluent Bit → Fluentd

On AWS and GCP, traffic between availability zones is billed. The kind nodes carry `topology.kubernetes.io/zone` labels ([kind-config.yaml](dev/kind/kind-config.yaml): `zone-a` for the control plane and `worker`, `zone-b` for `worker2`), and [00-logging.yaml](dev/logging/00-logging.yaml) keeps each Fluent Bit on the Fluentd pods of its own zone:

| Setting | Why |
|---|---|
| `service.spec.trafficDistribution: PreferSameZone` | Fluent Bit reaches Fluentd through the ClusterIP Service. kube-proxy prefers endpoints in the client's zone and only falls back to other zones when its zone has no ready Fluentd pod. (Older clusters: `PreferClose`.) |
| `topologySpreadConstraints` on the zone, `maxSkew: 1` | A ready Fluentd pod in every zone. The buffer PVC pins each ordinal to its first zone, and scale-down removes the highest ordinals, so alternating ordinals stay balanced |
| `readinessProbe` `tcpSocket: 24240` | A pod gets traffic (and a rollout moves on) only once Fluentd accepts connections |

This replaces FluentbitAgent `enableUpstream`, which lists every Fluentd pod in `upstream.conf`: round-robin across all zones, and on every scale the list reaches Fluent Bit only after the kubelet syncs the Secret (18-75 s in this lab). Until then a removed pod keeps getting chunks (`getaddrinfo ... Domain name not found`, `no upstream connections available`), and a new one gets none.

Measured in this lab with `make zone-traffic` (Fluent Bit → Fluentd connections, sampled every 5 s):

| | Cross-zone connections |
|---|---|
| Service, no `trafficDistribution` | 21% |
| Service, `PreferSameZone` | 0%, also during a Fluentd rollout (and no Fluent Bit forward errors) |

Watch for: each zone gets the log volume of its own nodes, so Fluentd capacity per zone has to follow it (traffic does not spill over while the zone has a ready pod). The node networking has to support `trafficDistribution` (kube-proxy does; check Cilium / GKE Dataplane V2 versions). Fluentd → Loki is still cross-zone.

On a cluster created before the zone labels were added: `make zones`.

### Zone-aware autoscaling

With per-zone routing, each zone's Fluentd pods carry that zone's log volume, so the cluster-wide average under-sizes the busiest zone. [scaledobject-fluentd-zones.yaml](dev/keda/scaledobject-fluentd-zones.yaml) (`make autoscaling-zones`; back with `make autoscaling-simple`) sizes on the busiest zone and rounds to a multiple of the zone count, through KEDA `scalingModifiers`:

```
desired replicas = ceil(max(busiest / 300, backlog / 5 / zones)) * zones
```

`busiest` is the records/s of the busiest zone, joined Fluentd pod → node → zone with kube-state-metrics (`kube_pod_info`, `kube_node_labels`, enabled in [dev/prometheus/values.yaml](dev/prometheus/values.yaml)). `make load-on LOAD_ZONE=zone-b LOAD_REPLICAS=1|2` loads one zone only.

| Load (zone-b only) | Busiest zone | Fluentd pods (zone-a + zone-b) |
|---|---|---|
| none | ~5/s | 2 (1+1) |
| 1 generator | ~450/s | 4 (2+2) |
| 2 generators | ~980/s | 6 (3+3), the max |
| off again | | 6 → 4 → 2, even at every step, drained PVCs deleted |

Two things found on the way:

- **Kept buffer PVCs and the zone spread deadlock.** A PVC pins its ordinal to the zone it first ran in. Scaling up in parallel, the scheduler filled that zone with a fresh pod first, and the pinned pod then broke `maxSkew: 1`: Pending for good. `scaling.drain.deleteVolume: true` deletes each PVC once it is drained, so only running pods are pinned and every new pod lands in the emptiest zone.
- **Fallback connections stay cross-zone.** kube-proxy picks the endpoint when Fluent Bit connects. While a zone has no ready Fluentd pod (minReplicaCount below the zone count, a zone outage), its Fluent Bit connects to another zone, and keepalive keeps those connections until they are idle for 30 s or used 100 times: with light traffic, minutes. Keep `minReplicaCount` ≥ zones; a lower `keepalive_max_recycle` (FluentbitAgent `network`) bounds how long it lasts.


## Fixed in 6.10.0: Fluentd rollout under KEDA took every pod down

**Symptom (up to 6.9.0).** With Fluentd autoscaled and `podManagementPolicy: Parallel`, any change to the Fluentd pod template made through the `Logging` resource (image bump, env, resources…) replaced **all Fluentd pods together** instead of rolling one at a time.

**Reported upstream:** [kube-logging/logging-operator#2399](https://github.com/kube-logging/logging-operator/issues/2399) (source: [docs/upstream-issues/](docs/upstream-issues/)), with a minimal reproducer that needs only the operator. Related: [#2401](https://github.com/kube-logging/logging-operator/issues/2401) (same bug for syslog-ng), [#2402](https://github.com/kube-logging/logging-operator/issues/2402) / [PR #2403](https://github.com/kube-logging/logging-operator/pull/2403) (`scaling.updateStrategy`).

**Fix:** [kube-logging/logging-operator PR #2400](https://github.com/kube-logging/logging-operator/pull/2400) (and [#2409](https://github.com/kube-logging/logging-operator/pull/2409) for syslog-ng), released in **6.10.0** together with `scaling.updateStrategy` ([PR #2403](https://github.com/kube-logging/logging-operator/pull/2403)). When `scaling.replicas` is unset, the operator copies the live replica count into its update.

**Reproduce:** `make repro-rollout`. It holds Fluentd at 4 replicas, changes an env var in `spec.fluentd`, and records `spec.replicas` next to the pod events (`dev/.cache/repro-rollout-*.log`). On 6.10.0 (Kubernetes 1.37) `spec.replicas` stays at 4 and the pods roll 3 → 2 → 1 → 0, each Ready before the next goes (about 8 s per pod, 33 s in all):

```
16:35:39 >>> Logging change: spec.fluentd.envVars LAB_ROLLOUT
16:35:39 POD  lab-fluentd-3 Terminating
16:35:47 POD  lab-fluentd-3 Running 3/3, lab-fluentd-2 Terminating
16:35:55 POD  lab-fluentd-2 Running 3/3, lab-fluentd-1 Terminating
16:36:03 POD  lab-fluentd-1 Running 3/3, lab-fluentd-0 Terminating
16:36:12 STS  spec.replicas=4 ready=4      (never below 4, never fewer than 3 ready)
```

To test a locally built operator image: `make deploy-logging-operator LOGGING_OPERATOR_IMAGE=repo:tag` after `kind load docker-image`; without it, the release image.

Observed on logging-operator 6.9.0:

```
11:31:57 STS  spec.replicas=4 ready=4
11:31:59 >>> Logging change: spec.fluentd.envVars LAB_ROLLOUT
11:31:59 STS  spec.replicas=1 ready=4      <- the operator's update
11:31:59 POD  lab-fluentd-0..3 Terminating (all four, same second)
11:32:02 STS  spec.replicas=1 ready=1
11:32:03 STS  spec.replicas=4 ready=1      <- HPA: "below Spec.MinReplicas"
11:32:15 STS  spec.replicas=4 ready=2      (pods 2-3 fight the drainer Jobs for their PVCs)
11:32:36 STS  spec.replicas=4 ready=4
```

**Root cause (6.9.0).** It was not the StatefulSet rolling update itself:

1. With `scaling.replicas` unset, the operator renders the StatefulSet **without** `replicas` (`pkg/resources/fluentd/statefulset.go`: `if Scaling.Replicas > 0 { sts.Replicas = … }`).
2. operator-tools only updates when the last-applied diff changes, which is why KEDA and the operator coexist while nothing changes. On any change it sends a **full `Update`** of that object (`pkg/reconciler/resource.go`, operator-tools v0.38.0), and the API server defaults the missing `replicas` to **1**.
3. The StatefulSet controller then scales 4 → 1 and rolls pod 0 at the same time. With `Parallel`, pods 1-3 are deleted **at once**; with `OrderedReady` they would go one by one, which would limit (but not remove) the damage.
4. With drain enabled, the operator sees PVCs 1-3 as orphaned and starts drainer Jobs plus placeholder pods on them, while the HPA (10-15 s later) recreates pods 1-3 that need the same RWO PVCs. They restart-loop until the drainers end.

Controls that rule out other causes:

- **Plain StatefulSet, no operator:** `Parallel` with `maxUnavailable: 1` rolls one pod at a time on 1.37.
- **Fixed replicas, no KEDA:** with `scaling.replicas: 4`, an image change rolls 3 → 2 → 1 → 0, each pod Ready before the next.

**Related effects:**

- **Fluent Bit config follows the Fluentd replica count.** `pkg/resources/fluentbit/configsecret.go` switches keepalive settings at 1 ↔ >1, and with `enableUpstream` the node list changes on every scale. Setting `spec.network` on the FluentbitAgent explicitly avoids the 1 ↔ >1 toggle.
  - Without hot reload, each such change is a new `checksum/` annotation on the pod template, so the whole Fluent Bit DaemonSet restarts.
  - With `configHotReload` (this lab), the pods stay up: the reloader calls `/api/v2/reload` once kubelet syncs the Secret, about 60 s later. During that window Fluent Bit runs the old config. Tested: Fluentd 1 → 4 gives one reload and 0 restarts, and the rollout repro gives 0 Fluent Bit restarts.
  - A reload pauses the inputs until they drain. `forceHotReloadAfterGrace` (on here, as in prod) forces it after `Grace` if an output is down, at the risk of a Fluent Bit crash that kubelet restarts.
- **No Fluentd readiness probe by default.** "Ready" only means the containers started. `spec.fluentd.readinessDefaultCheck` makes it mean Fluentd is accepting data.
- **`podManagementPolicy` is immutable.** Changing it on a running cluster makes every Logging reconcile fail ("Object has to be recreated, but refusing to remove…") until the StatefulSet is deleted, or `enableRecreateWorkloadOnImmutableFieldChange: true` lets the operator delete it, which is another full outage.

## Exercises

1. **Opt a workload in.** `demo-ignored/log-generator` has no label, so its logs stop at Fluentd. Run `make label-ignored`, then query `{namespace="demo-ignored"}` in Grafana: lines appear within a minute. `make unlabel-ignored` reverts it.
2. **Prove Fluent Bit sees everything.** In the dashboard, compare panel 1 (Fluent Bit input, all logs) with panel 2 (Fluentd → Loki, matched logs only).
3. **Loki outage and buffering.** `kubectl scale sts/loki-write -n loki --replicas=0`: Fluentd's buffer queue and retries grow (dashboard, row 2). Scale back to 2: the backlog flushes and nothing is lost.
4. **A second route.** Add a `ClusterFlow` with `match: - exclude: …` or a `Flow` (namespaced) with a filter (e.g. `parser`, `grep`, `record_modifier`), and watch `make fluentd-config` change.
5. **Multi-tenancy.** Set `loki.auth_enabled: true` in [dev/loki/values.yaml](dev/loki/values.yaml), set `tenant:` in the ClusterOutput, and add an `X-Scope-OrgID` header to the Grafana data source.

## Make targets

| Target | Does |
|---|---|
| `setup` | Everything below, in order |
| `cluster`, `preflight` | kind cluster (and the Docker host check) |
| `deploy-prometheus` | kube-prometheus-stack (goes first: ServiceMonitor CRDs) |
| `deploy-minio`, `deploy-loki` | Object store + buckets, then Loki |
| `deploy-logging-operator`, `deploy-logging` | Operator (+ CRDs), then the four pipeline resources |
| `deploy-grafana`, `deploy-demo` | Grafana + dashboard, the two log-generators |
| `deploy-gateway`, `certs`, `trust-ca-macos` / `-windows` / `-wsl` | HTTPS on `*.localhost` |
| `deploy-keda`, `deploy-autoscaling` | KEDA, then the Fluentd ScaledObject |
| `deploy-queue` | `PIPELINE=queue`: taba + stream + Alloy (run by `deploy-logging PIPELINE=queue`) |
| `queue-status`, `clean-queue` | Stream partitions, offsets and consumer lag; remove taba and Alloy |
| `load-on`, `load-off`, `loki-outage`, `loki-restore` | Scaling scenarios |
| `watch-scaling`, `scaling-status` | Fluentd pods, HPA, buffer PVCs, drainer Jobs |
| `repro-rollout` | The known issue: rollout under KEDA |
| `zones`, `zone-traffic` | Zone labels on a running cluster; Fluent Bit → Fluentd connections by zone |
| `autoscaling-zones`, `autoscaling-simple` | Swap the Fluentd ScaledObject: busiest zone in zone multiples, or the cluster-wide average |
| `test` | End-to-end validation ([dev/scripts/validate.sh](dev/scripts/validate.sh)) |
| `status` | Pipeline resources and pods |
| `label-ignored`, `unlabel-ignored` | Exercise 1 |
| `fluentd-config` | The generated Fluentd config |
| `logs-operator`, `logs-fluentd`, `logs-fluentbit` | Follow component logs |
| `port-grafana`, `port-loki`, `port-prometheus` | Port-forwards, without the gateway |
| `clean` | Delete the kind cluster (certs and downloads are kept) |

## Layout

```
dev/
  kind/              kind cluster (1 control plane + 2 workers, host ports → gateway)
  scripts/           preflight, local CA/certs, end-to-end validation
  prometheus/        kube-prometheus-stack values
  minio/             Silo (MinIO) StatefulSet + bucket Job
  loki/              Loki values (simple scalable, S3)
  logging-operator/  operator chart values (operator + CRDs only)
  logging/           Logging, FluentbitAgent, ClusterOutput, ClusterFlow
    queue/           PIPELINE=queue: ClusterOutput taba, ClusterFlow routed to it
  queue/             PIPELINE=queue: taba values + stream Job, Alloy consumer
  grafana/           Grafana values + the lab dashboard
  keda/              KEDA values + the Fluentd ScaledObject
  demo/              log-generators: labelled, unlabelled, and the load generator (0 replicas)
  gateway/           NGINX Gateway Fabric values, Gateway + HTTPRoutes
```
