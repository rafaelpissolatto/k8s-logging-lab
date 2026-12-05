**Is your feature request related to a problem? Please describe.**

There is no way to set the Fluentd StatefulSet's `updateStrategy`. With a large aggregator tier (we run around 60 Fluentd pods), every rollout (image bump, config change) replaces one pod at a time, which takes a long time.

Setting it on the StatefulSet directly does not stick. `maxUnavailable: 10%` patched on the StatefulSet survives while the `Logging` doesn't change, but the next change to `spec.fluentd` sends a full update without `updateStrategy`, and the API server sets `maxUnavailable` back to 1.

**Describe the solution you'd like**

A `scaling.updateStrategy` field on the Fluentd spec, passed through to the StatefulSet as-is (`appsv1.StatefulSetUpdateStrategy`), next to the existing `scaling.podManagementPolicy`:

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

Unset keeps today's behaviour (the Kubernetes default). Fluent Bit already exposes `updateStrategy` for its DaemonSet the same way. `rollingUpdate.maxUnavailable` needs the `MaxUnavailableStatefulSet` feature gate (beta, on by default in recent Kubernetes versions); without it the StatefulSet controller keeps updating one pod at a time.

**Describe alternatives you've considered**

- A full `statefulSet` override for Fluentd, like `spec.syslogNG.statefulSet`. More flexible, but a much bigger change.
- Patching the StatefulSet by hand: reverted on the next `Logging` change, as described above.

**Additional context**

I have an implementation with tests and can open a PR. Related: #2399 / #2400 (replica count reset on the same update path).
