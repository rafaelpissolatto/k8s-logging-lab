<!-- Opened 2026-12-05 as https://github.com/kube-logging/logging-operator/pull/2403. Title: feat(fluentd): allow setting the StatefulSet updateStrategy
     Head: rafaelpissolatto:feat/fluentd-update-strategy  Base: master -->

Closes #2402

Adds `scaling.updateStrategy` to the Fluentd spec and passes it through to the StatefulSet, like `updateStrategy` for the Fluent Bit DaemonSet. Today it can't be set, and a manual patch on the StatefulSet is reverted on the next `Logging` change.

With `rollingUpdate.maxUnavailable`, a large Fluentd tier can roll several pods at a time instead of one. Unset keeps the Kubernetes default.

```yaml
spec:
  fluentd:
    scaling:
      podManagementPolicy: Parallel
      updateStrategy:
        type: RollingUpdate
        rollingUpdate:
          maxUnavailable: 10%
```

`maxUnavailable` needs the `MaxUnavailableStatefulSet` feature gate (beta, on by default in recent Kubernetes versions).

**Testing**
- Table test in `pkg/resources/fluentd/statefulset_test.go` (unset, `RollingUpdate` with `maxUnavailable`, `OnDelete`).
- `make check` passes.
- On kind (Kubernetes 1.37) with 4 replicas, `Parallel` and `maxUnavailable: 50%`: a Fluentd change replaced pods two at a time, and the setting stayed on the StatefulSet.

Touches the same test file as #2400; whichever merges second needs a small rebase.
