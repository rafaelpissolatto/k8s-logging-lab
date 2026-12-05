<!--
Filed 2026-12-05 as https://github.com/kube-logging/logging-operator/issues/2399
(source draft; edits here do not update the issue).

Title:  Fluentd StatefulSet replicas reset to 1 on any Logging change when scaling.replicas is unset (HPA/KEDA), taking all Fluentd pods down
Labels: bug (set by the template)

Before filing:
- Duplicate search (2026-12-05): no open or closed issue covers this. Related:
  #595 (podManagementPolicy for Fluentd), #959 (recreate loop with
  enableRecreateWorkloadOnImmutableFieldChange), #1082 (HPA in the Helm chart),
  PR #834 (scale subresource on Logging, closed).
- Fill in "Cloud-provider" and the prod versions in "Environment details" if
  reporting from prod rather than from the kind lab.
- Everything below was reproduced and measured. The fix is
  https://github.com/kube-logging/logging-operator/pull/2400 (`make check`
  passes), tested in the kind lab. PR text: fluentd-replicas-reset-pr.md.
-->

**Describe the bug**:

When `spec.fluentd.scaling.replicas` is left unset so that an autoscaler (HPA / KEDA) can own the Fluentd StatefulSet's replica count, as intended by 0db8328d ("Do not set replica count by default to allow HPA to work with the fluentd statefulset explicitly"), any later change to the Fluentd part of the `Logging` resource resets the StatefulSet's `spec.replicas` to **1**.

The StatefulSet controller then scales down to one pod **and** rolls the remaining pod at the same time, so for a moment there is no ready Fluentd pod at all:

- with `podManagementPolicy: Parallel`, all extra pods are deleted in the same second;
- with the default `OrderedReady`, they are deleted one after another, but the result is the same (0 ready pods for a few seconds);
- an autoscaler restores the count 3-15 s later (the HPA logs `New size: N; reason: Current number of replicas below Spec.MinReplicas`). Without an autoscaler (a manual `kubectl scale`), the count silently stays at 1.

In production this turns every Fluentd image bump into an outage of the aggregator tier instead of a rolling update.

Cause, as far as we can tell from the code:

1. [`pkg/resources/fluentd/statefulset.go#L148-L150`](https://github.com/kube-logging/logging-operator/blob/6.9.0/pkg/resources/fluentd/statefulset.go#L148-L150) only sets `Replicas` when `Scaling.Replicas > 0`, so the desired StatefulSet has `replicas: nil`.
2. operator-tools' `ReconcileResource` ([`pkg/reconciler/resource.go`, v0.38.0](https://github.com/cisco-open/operator-tools/blob/v0.38.0/pkg/reconciler/resource.go#L438-L475)) skips the update while the last-applied patch is empty, which is why the operator and the HPA coexist in steady state. As soon as anything else changes, it sends a full `Client.Update(desired)`, and the API server defaults the missing `replicas` to 1.

The same code is still on `master` (cab10ab4).

**Expected behaviour**:

When `scaling.replicas` is unset, the operator should leave the StatefulSet's current replica count untouched on updates, so that a pod template change becomes a normal rolling update at the current scale (one pod at a time with `maxUnavailable: 1`).

**Steps to reproduce the bug**:

No autoscaler is needed: `kubectl scale` stands in for the HPA. Any cluster with logging-operator 6.9.0 installed:

```sh
kubectl create namespace logging-repro

kubectl apply -f - <<'EOF'
apiVersion: logging.banzaicloud.io/v1beta1
kind: Logging
metadata:
  name: repro
spec:
  loggingRef: repro
  controlNamespace: logging-repro
  fluentd:
    scaling:
      # replicas intentionally unset (autoscaler-owned)
      podManagementPolicy: Parallel   # also reproduces with the default OrderedReady
EOF

kubectl rollout status sts/repro-fluentd -n logging-repro

# What an HPA would do. The operator leaves this alone in steady state:
kubectl scale sts/repro-fluentd -n logging-repro --replicas=3
sleep 60
kubectl get sts repro-fluentd -n logging-repro -o jsonpath='{.spec.replicas}{"\n"}'   # 3

# Any change to the Fluentd spec, e.g. an env var (an image bump behaves the same):
kubectl patch logging repro --type merge \
  -p '{"spec":{"fluentd":{"envVars":[{"name":"REPRO","value":"1"}]}}}'

kubectl get sts repro-fluentd -n logging-repro -o jsonpath='{.spec.replicas}{"\n"}'   # 1
kubectl get events -n logging-repro --field-selector involvedObject.name=repro-fluentd,reason=SuccessfulDelete
```

Observed (sampling `spec.replicas` / `status.readyReplicas` every 0.5 s after the patch):

| | `OrderedReady` | `Parallel` |
|---|---|---|
| before the patch | replicas=3 ready=3 (stable for 30 s) | replicas=3 ready=3 (stable for 30 s) |
| t+0 s | replicas=**1** ready=3 | replicas=**1** ready=3 |
| pod deletions | `repro-fluentd-2`, `-1`, `-0` at +0 s, +2 s, +5 s | `repro-fluentd-0`, `-1`, `-2` all at +0 s |
| 0 ready pods | around t+6 s | around t+2 s |
| end state | replicas=1 ready=1 | replicas=1 ready=1 |

**Additional context**:

*With KEDA (an HPA) and `drain.enabled: true`*, which is how we run it, holding 4 replicas and changing the Fluentd pod template through the `Logging` resource:

```
t+0s   spec.replicas 4 -> 1      all 4 Fluentd pods Terminating in the same second (Parallel)
t+2s   drainer Jobs created for the PVCs of pods 1-3, placeholder (pause) pods take their ordinals
t+3s   ready=1
t+12s  HPA: "New size: 4; reason: Current number of replicas below Spec.MinReplicas"
t+12s  pods 1-3 recreated while the drainers still hold their RWO PVCs; in one run they were
       recreated and killed every ~2 s for ~10 s until the drainer Jobs ended in Error
t+16s  ready=3 ... t+37s ready=4 (worst run)
```

So the replica reset also makes the buffer drainer act on PVCs of pods that are about to come back.

Controls, to rule out Kubernetes itself and the autoscaler:

- A plain StatefulSet (no operator) with `podManagementPolicy: Parallel` and `updateStrategy.rollingUpdate.maxUnavailable: 1` rolls one pod at a time on Kubernetes 1.37 after an image change.
- The operator-managed StatefulSet with `scaling.replicas: 4` (no autoscaler) and `Parallel` also rolls one pod at a time after an image change. Each new pod is Ready before the next old one goes.
- The reset happens before any pod is touched (`spec.replicas` is already 1 in the first sample after the patch), and only on a change: with no `Logging` change, a manually scaled StatefulSet keeps its count indefinitely.

Proposed fix (tested; can open a PR): keep the live replica count when the spec leaves it unset. `ReconcileResource` calls `desiredState.BeforeUpdate(current, desired)` right before `PatchMaker.Calculate`, so `statefulset()` can return a `reconciler.DesiredStateHook`, the same pattern `service()` already uses to keep the allocated `ClusterIP`s:

```diff
 	desired.Annotations = util.MergeLabels(desired.Annotations, r.fluentdSpec.StatefulSetAnnotations)
 
-	return desired, reconciler.StatePresent, nil
+	// Without scaling.replicas the replica count belongs to whoever scales the
+	// StatefulSet (an HPA, KEDA, kubectl scale). The update is a full object
+	// update, so a nil replicas would be defaulted to 1 by the API server and
+	// take every other Fluentd pod down on each change of the Logging.
+	beforeUpdateHook := reconciler.DesiredStateHook(func(current runtime.Object) error {
+		if desired.Spec.Replicas != nil {
+			return nil
+		}
+		if s, ok := current.(*appsv1.StatefulSet); ok {
+			desired.Spec.Replicas = s.Spec.Replicas
+		}
+		return nil
+	})
+
+	return desired, beforeUpdateHook, nil
 }
```

An explicit `scaling.replicas` still wins, and a create still goes out without `replicas`. With unit tests in `pkg/resources/fluentd/statefulset_test.go` (one of them drives `ReconcileResource` against a fake client: external scale to 4, then a spec change, then reconcile; it fails without the change, with `replicas` read back as `nil`) and the image built from the branch (`Version=6.9.0` ldflags, so every default image stays the same):

| Scenario | 6.9.0 | patched |
|---|---|---|
| Minimal repro above, `OrderedReady` | replicas 3 → 1, 0 ready | replicas stays 3, ready ≥ 2, pods replaced 2 → 1 → 0 |
| Minimal repro above, `Parallel` | replicas 3 → 1, all pods deleted at once | replicas stays 3, ready ≥ 2, pods replaced 2 → 1 → 0 |
| KEDA at 4 replicas, `Parallel`, `drain.enabled` | replicas 4 → 1, drainer Jobs on live PVCs, full capacity after 16-37 s | replicas stays 4, ready ≥ 3, no drainer Jobs, rollout done in ~12 s |
| KEDA scales to 3, no Logging change, 60 s | stable | stable (same pods, no operator errors) |

Swapping the operator image itself changed neither the Fluentd StatefulSet nor the Fluent Bit DaemonSet (same generation). The copied value lands in the last-applied annotation, so after an autoscaler changes the count, the next update writes the current count back (one extra write, no effect). The syslog-ng StatefulSet ([`pkg/resources/syslogng/statefulset.go`](https://github.com/kube-logging/logging-operator/blob/6.9.0/pkg/resources/syslogng/statefulset.go)) never sets `replicas`, so it is probably affected the same way when scaled externally (not tested, not changed).

Two related observations from the same setup, in case they are useful (not part of this bug):

- The Fluent Bit config depends on the Fluentd replica count ([`pkg/resources/fluentbit/configsecret.go`](https://github.com/kube-logging/logging-operator/blob/6.9.0/pkg/resources/fluentbit/configsecret.go#L375-L397): keepalive settings at 1 vs >1 replicas, upstream node list with `enableUpstream`). Without `configHotReload`, every autoscaling step that crosses 1 ↔ >1 restarts the whole Fluent Bit DaemonSet through the `checksum/` annotation. With `configHotReload` it is a reload (we saw 0 restarts).
- Fluentd has no readiness probe by default, so during a rollout "Ready" only means the containers started.

**Environment details**:

- Kubernetes version (e.g. v1.15.2): v1.37.0 (kind v0.33.0; `MaxUnavailableStatefulSet` feature gate BETA, enabled)
- Cloud-provider/provisioner (e.g. AKS, GKE, EKS, PKE etc): kind (local reproduction); first seen in production on <!-- fill in -->
- logging-operator version (e.g. 2.1.1): 6.9.0 (chart 6.9.0, image `ghcr.io/kube-logging/logging-operator:6.9.0`, Fluentd `6.9.0-full`, Fluent Bit 5.1.2); the code is unchanged on `master` cab10ab4
- Install method (e.g. helm or static manifests): Helm (`oci://ghcr.io/kube-logging/helm-charts/logging-operator`, CRDs through the `logging-operator-crds` subchart, `--skip-crds`), `Logging`/`FluentbitAgent` as static manifests; KEDA 2.21.1 (`ScaledObject` on the Fluentd StatefulSet) in the full setup
- Logs from the misbehaving component (and any other relevant logs): the operator logs nothing at the default level for the update that resets `replicas` (no error, no `resource diff` line). Relevant events:
  ```
  statefulset-controller    SuccessfulDelete   Delete Pod repro-fluentd-0 in StatefulSet repro-fluentd successful
  statefulset-controller    SuccessfulDelete   Delete Pod repro-fluentd-1 in StatefulSet repro-fluentd successful
  statefulset-controller    SuccessfulDelete   Delete Pod repro-fluentd-2 in StatefulSet repro-fluentd successful   (same second, Parallel)
  horizontal-pod-autoscaler SuccessfulRescale  New size: 4; reason: Current number of replicas below Spec.MinReplicas   (KEDA setup)
  ```
- Resource definition (possibly in YAML format) that caused the issue, without sensitive data: the `Logging` in "Steps to reproduce". The full setup (KEDA `ScaledObject`, `drain.enabled: true`, Fluent Bit `configHotReload` + `forceHotReloadAfterGrace`) can be shared if useful.

/kind bug
