<!-- Opened 2026-12-05 as https://github.com/kube-logging/logging-operator/pull/2400 (title: fix(fluentd): keep externally scaled replicas on StatefulSet updates). -->

Closes #2399

When `scaling.replicas` is unset (replicas managed by an HPA, KEDA or `kubectl scale`), any change to the Fluentd spec resets the StatefulSet to 1 replica. The operator sends the StatefulSet without `replicas`, the API server defaults it to 1, and every Fluentd pod but one goes down during the rollout. With drain enabled, the reset also starts drainer jobs on the PVCs of pods the autoscaler is about to bring back.

This keeps the live replica count on updates, using a before-update hook like `service()` does for its ClusterIPs. An explicit `scaling.replicas` still wins, and creates are unchanged.

Note: with `scaling.replicas` unset, the operator no longer brings the count back to 1. After removing an autoscaler, set `scaling.replicas` explicitly.

**Testing**
- New unit tests in `pkg/resources/fluentd/statefulset_test.go`, including one through `ReconcileResource` that fails on master.
- `make check` passes.
- On kind with KEDA and `podManagementPolicy: Parallel`: a Fluentd change now rolls one pod at a time and keeps the replica count, instead of dropping to 1.

Follow-up for syslog-ng: #2401
