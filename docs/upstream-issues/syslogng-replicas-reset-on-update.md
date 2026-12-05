**Describe the bug**:

Same problem as #2399, for the syslog-ng StatefulSet. When syslog-ng's replica count is managed outside the operator (an HPA, KEDA, `kubectl scale`), any change to `spec.syslogNG` resets the StatefulSet to **1 replica**, and the extra pods are deleted. Without an autoscaler, the count stays at 1.

[`pkg/resources/syslogng/statefulset.go`](https://github.com/kube-logging/logging-operator/blob/6.9.0/pkg/resources/syslogng/statefulset.go) renders the StatefulSet without `replicas` and returns `reconciler.StatePresent`, so the full update from operator-tools lets the API server default `replicas` to 1. In steady state nothing happens, because the last-applied diff is empty.

**Expected behaviour**:

Keep the StatefulSet's current replica count on updates when the spec does not set one, as #2400 does for Fluentd.

**Steps to reproduce the bug**:

```sh
kubectl create namespace syslog-repro

kubectl apply -f - <<'EOF'
apiVersion: logging.banzaicloud.io/v1beta1
kind: Logging
metadata:
  name: srepro
spec:
  loggingRef: srepro
  controlNamespace: syslog-repro
  syslogNG: {}
EOF

kubectl rollout status sts/srepro-syslog-ng -n syslog-repro
kubectl scale sts/srepro-syslog-ng -n syslog-repro --replicas=3
sleep 45
kubectl get sts srepro-syslog-ng -n syslog-repro -o jsonpath='{.spec.replicas}{"\n"}'   # 3

# any change to spec.syslogNG, e.g. a pod template annotation
kubectl patch logging srepro --type merge \
  -p '{"spec":{"syslogNG":{"statefulSet":{"spec":{"template":{"metadata":{"annotations":{"repro":"1"}}}}}}}}'

kubectl get sts srepro-syslog-ng -n syslog-repro -o jsonpath='{.spec.replicas}{"\n"}'   # 1
```

Observed (default `OrderedReady`):

```
before the patch  replicas=3 ready=3 (stable for 45 s)
t+0s              replicas=1 ready=3
t+0s..t+2s        Delete Pod srepro-syslog-ng-2, -1, -0
t+2s              ready=0
t+4s              replicas=1 ready=1
```

**Additional context**:

The fix from #2400 (a `reconciler.DesiredStateHook` that copies the current replicas when the desired StatefulSet has none) should apply here unchanged. I can open a PR once #2400 is settled.

**Environment details**:

- Kubernetes version (e.g. v1.15.2): v1.37.0 (kind)
- Cloud-provider/provisioner (e.g. AKS, GKE, EKS, PKE etc): kind
- logging-operator version (e.g. 2.1.1): 6.9.0 (syslog-ng code unchanged on `master`), syslog-ng image `ghcr.io/axoflow/axosyslog:4.28.0`
- Install method (e.g. helm or static manifests): Helm
- Logs from the misbehaving component (and any other relevant logs): the operator logs nothing for the update; `SuccessfulDelete` events above
- Resource definition (possibly in YAML format) that caused the issue, without sensitive data: the `Logging` in "Steps to reproduce"

/kind bug
