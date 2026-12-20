# Logging lab: kind + kube-logging/logging-operator + Loki + Grafana.
#
#   pod (label clusterFlow: "true")
#     -> Fluent Bit (FluentbitAgent, DaemonSet)
#     -> Fluentd    (Logging, StatefulSet; ClusterFlow matches the label)
#     -> Loki       (ClusterOutput; simple scalable, chunks in MinIO)
#     -> Grafana
#
# PIPELINE=queue puts a queue between Fluentd and Loki (dev/queue/):
#
#     -> Fluentd    (ClusterOutput taba: Kafka protocol)
#     -> taba       (stream "logs", queue namespace)
#     -> Alloy      (Deployment; consumer group, pushes to Loki)
#     -> Loki
#
# CLUSTER_NAME is safe to override (only the kind cluster's own name). The
# namespaces are not: the manifests in dev/ hardcode them.
CLUSTER_NAME ?= logging-lab
LOGGING_NAMESPACE = logging
LOKI_NAMESPACE = loki
MONITORING_NAMESPACE = monitoring
QUEUE_NAMESPACE = queue

# How Fluentd delivers to Loki:
#   direct  Fluentd -> Loki (dev/logging/30-clusterflow.yaml). The default.
#   queue   Fluentd -> taba -> Alloy -> Loki (dev/logging/queue/, dev/queue/).
# Applies to setup and deploy-logging; switch a running lab with
# `make deploy-logging PIPELINE=queue` (or =direct).
PIPELINE ?= direct
ifeq ($(filter $(PIPELINE),direct queue),)
$(error PIPELINE must be direct or queue, not '$(PIPELINE)')
endif

# --- Versions (latest as of 2026-12-20) ---
# logging-operator: chart and operator image share the version. The Fluentd,
# config-reloader and Fluent Bit images are pinned in dev/logging/.
LOGGING_OPERATOR_VERSION ?= 6.10.0
# A locally built operator image (repo:tag, loaded into kind with `kind load
# docker-image`), e.g. to test a patch. Empty: the chart's release image.
LOGGING_OPERATOR_IMAGE ?=
# Loki: the grafana-community chart is the maintained OSS chart (grafana/loki
# now targets Grafana Enterprise Logs). LOKI_VERSION is the image tag.
LOKI_CHART_VERSION ?= 21.6.6
LOKI_VERSION ?= 3.7.11
GRAFANA_CHART_VERSION ?= 14.7.1
KUBE_PROMETHEUS_STACK_VERSION ?= 96.2.1
# KEDA: chart and app share the version.
KEDA_VERSION ?= 2.21.1
KEDA_NAMESPACE = keda
# PIPELINE=queue. taba: chart and image share the version.
TABA_VERSION ?= 0.3.30
# make load-on: demo-load log-generator replicas (~450 records/s each, measured).
LOAD_REPLICAS ?= 3
# make load-on LOAD_ZONE=zone-b: pin the load generators to one zone.
LOAD_ZONE ?=

# HTTPS gateway (dev/gateway/): NGINX Gateway Fabric serving *.localhost.
# Same pair as the kubelynx lab: NGF 2.8.0 pins Gateway API v1.6.3; bump
# both together. Host ports are baked in when kind creates the cluster:
# override them (e.g. 8080/8443) to run next to another lab that already
# holds 80/443, then `make clean setup`.
NGF_VERSION ?= 2.8.0
GATEWAY_API_VERSION ?= v1.6.3
GATEWAY_HTTP_PORT ?= 80
GATEWAY_HTTPS_PORT ?= 443
# Server cert lives in CERT_DIR (gitignored, kept across `make clean`). Its
# CA defaults to the same folder; set CA_DIR to reuse a CA you already
# trust, e.g. CA_DIR=$$HOME/github/rafaelpissolatto/kubelynx/dev/gateway/certs.
CERT_DIR ?= dev/gateway/certs
CA_DIR ?= $(CERT_DIR)
CA_NAME = logging-lab-local-ca
HTTPS_SUFFIX = $(if $(filter 443,$(GATEWAY_HTTPS_PORT)),,:$(GATEWAY_HTTPS_PORT))

# Downloads are cached here, outside git, and survive `make clean`.
DEV_CACHE        = dev/.cache
GATEWAY_API_CRDS = $(DEV_CACHE)/gateway-api-$(GATEWAY_API_VERSION)-standard-install.yaml

# Waits until a resource the operator creates asynchronously exists, then
# for its rollout. $(1)=kind/name $(2)=namespace
define wait_rollout
	@echo "Waiting for $(1) in $(2)..."
	@for i in $$(seq 1 60); do kubectl get $(1) -n $(2) >/dev/null 2>&1 && break; sleep 3; done
	kubectl rollout status $(1) -n $(2) --timeout=300s
endef

.PHONY: all preflight cluster helm-repos deploy-prometheus deploy-minio deploy-loki \
        deploy-logging-operator deploy-logging deploy-grafana deploy-demo \
        deploy-queue queue-status clean-queue \
        deploy-gateway-api certs deploy-gateway trust-ca-macos trust-ca-windows trust-ca-wsl \
        deploy-keda deploy-autoscaling deploy-load load-on load-off loki-outage loki-restore \
        watch-scaling scaling-status repro-rollout zones zone-traffic autoscaling-zones autoscaling-simple \
        setup test status label-ignored unlabel-ignored grafana-password \
        port-grafana port-loki port-prometheus logs-operator logs-fluentd logs-fluentbit \
        fluentd-config clean

all: setup

# --- Cluster ---
# Checks the Docker host has the memory and inotify limits the lab needs
# (see dev/scripts/preflight.sh). SKIP_PREFLIGHT=1 skips it.
preflight:
	./dev/scripts/preflight.sh

cluster: preflight
	@if kind get clusters 2>/dev/null | grep -q "^$(CLUSTER_NAME)$$"; then \
		echo "Cluster '$(CLUSTER_NAME)' already exists, skipping creation."; \
	else \
		mkdir -p $(DEV_CACHE); \
		sed -e 's|@HTTP_PORT@|$(GATEWAY_HTTP_PORT)|' -e 's|@HTTPS_PORT@|$(GATEWAY_HTTPS_PORT)|' \
			dev/kind/kind-config.yaml > $(DEV_CACHE)/kind-config.yaml; \
		kind create cluster --name $(CLUSTER_NAME) --config $(DEV_CACHE)/kind-config.yaml; \
	fi

helm-repos:
	helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
	helm repo add grafana-community https://grafana-community.github.io/helm-charts --force-update
	helm repo add kedacore https://kedacore.github.io/charts --force-update
	helm repo update prometheus-community grafana-community kedacore

# --- Prometheus (pipeline metrics; installs the ServiceMonitor CRDs the
# operator and Loki charts use, so it goes first) ---
deploy-prometheus: helm-repos
	helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
		--version $(KUBE_PROMETHEUS_STACK_VERSION) \
		--namespace $(MONITORING_NAMESPACE) --create-namespace \
		--values dev/prometheus/values.yaml \
		--wait --timeout 5m

# --- MinIO (Silo): Loki's object storage ---
# The credentials Secret is created once with a random password and never
# overwritten (Loki and MinIO both read it). The bucket Job is re-created so
# a re-run checks the buckets again.
deploy-minio:
	kubectl create namespace $(LOKI_NAMESPACE) --dry-run=client -o yaml | kubectl apply -f -
	@if ! kubectl get secret minio-credentials -n $(LOKI_NAMESPACE) >/dev/null 2>&1; then \
		kubectl create secret generic minio-credentials -n $(LOKI_NAMESPACE) \
			--from-literal=MINIO_ROOT_USER=loki \
			--from-literal=MINIO_ROOT_PASSWORD="$$(openssl rand -hex 24)"; \
	fi
	kubectl delete job minio-buckets -n $(LOKI_NAMESPACE) --ignore-not-found
	kubectl apply -f dev/minio/minio.yaml
	kubectl rollout status statefulset/minio -n $(LOKI_NAMESPACE) --timeout=180s
	kubectl wait --for=condition=complete job/minio-buckets -n $(LOKI_NAMESPACE) --timeout=180s

# --- Loki (simple scalable: read, write, backend + gateway) ---
deploy-loki: helm-repos deploy-minio
	helm upgrade --install loki grafana-community/loki \
		--version $(LOKI_CHART_VERSION) \
		--namespace $(LOKI_NAMESPACE) \
		--values dev/loki/values.yaml \
		--set loki.image.tag=$(LOKI_VERSION) \
		--wait --timeout 10m

# --- Logging operator (operator + CRDs only) ---
# --skip-crds: CRDs come from the chart's CRD subchart (values.yaml), so
# they are upgraded along with the operator.
deploy-logging-operator:
	helm upgrade --install logging-operator oci://ghcr.io/kube-logging/helm-charts/logging-operator \
		--version $(LOGGING_OPERATOR_VERSION) \
		--namespace $(LOGGING_NAMESPACE) --create-namespace \
		--values dev/logging-operator/values.yaml \
		$(if $(LOGGING_OPERATOR_IMAGE),--set image.repository=$(firstword $(subst :, ,$(LOGGING_OPERATOR_IMAGE))) --set image.tag=$(lastword $(subst :, ,$(LOGGING_OPERATOR_IMAGE)))) \
		--skip-crds \
		--wait --timeout 5m

# --- The pipeline: Logging, FluentbitAgent, ClusterOutput, ClusterFlow ---
# PIPELINE=direct applies dev/logging/ as it is. PIPELINE=queue swaps the
# ClusterFlow for dev/logging/queue/ (same ClusterFlow, routed to the taba
# ClusterOutput); the Fluentd image and everything else stay the same.
ifeq ($(PIPELINE),queue)
deploy-logging: deploy-logging-operator deploy-queue
	kubectl apply -f dev/logging/00-logging.yaml -f dev/logging/10-fluentbit-agent.yaml \
		-f dev/logging/20-clusteroutput-loki.yaml
	kubectl apply -f dev/logging/queue/
else
deploy-logging: deploy-logging-operator
	kubectl apply -f dev/logging/
	@# Back from PIPELINE=queue: nothing refers to the taba output any more.
	kubectl delete clusteroutput taba -n $(LOGGING_NAMESPACE) --ignore-not-found
endif
	$(call wait_rollout,statefulset/lab-fluentd,$(LOGGING_NAMESPACE))
	$(call wait_rollout,daemonset/lab-fluentbit,$(LOGGING_NAMESPACE))
	@# The operator marks a Flow/Output inactive or with problems in its status.
	kubectl get logging,fluentbitagent -o wide
	kubectl get clusteroutput,clusterflow -n $(LOGGING_NAMESPACE)

# --- Queue (PIPELINE=queue): taba + the Alloy consumer ---
# taba (one node, Kafka gateway on), the "logs" stream, then Alloy. After
# deploy-prometheus (ServiceMonitor/PodMonitor CRDs) and deploy-loki.
deploy-queue:
	helm upgrade --install taba oci://ghcr.io/rafaelpontani/charts/taba \
		--version $(TABA_VERSION) \
		--namespace $(QUEUE_NAMESPACE) --create-namespace \
		--values dev/queue/taba/values.yaml \
		--wait --timeout 5m
	kubectl delete job taba-topics -n $(QUEUE_NAMESPACE) --ignore-not-found
	kubectl apply -f dev/queue/taba/topic.yaml
	kubectl wait --for=condition=complete job/taba-topics -n $(QUEUE_NAMESPACE) --timeout=120s
	kubectl apply -f dev/queue/alloy/alloy.yaml
	kubectl rollout status deployment/alloy -n $(QUEUE_NAMESPACE) --timeout=180s

# Partitions of the "logs" stream: end offset, and per consumer group the
# committed offset and lag.
queue-status:
	@kubectl get pods -n $(QUEUE_NAMESPACE) -o wide
	@echo
	@# Through the API server's service proxy: the taba image has no shell.
	@kubectl get --raw /api/v1/namespaces/$(QUEUE_NAMESPACE)/services/taba:8080/proxy/topics/logs/partitions \
		| jq -r '["PARTITION","END","GROUP","COMMITTED","LAG"], (.partitions[] as $$p | ($$p.groups | to_entries[]? // {key:"-",value:{}}) as $$g | [$$p.partition, $$p.endOffset, $$g.key, ($$g.value.committed // "-"), ($$g.value.lag // "-")]) | @tsv' \
		| column -t

# Removes taba and Alloy. Run `make deploy-logging` (PIPELINE=direct) first,
# or Fluentd keeps retrying a queue that is gone.
clean-queue:
	kubectl delete -f dev/queue/alloy/alloy.yaml --ignore-not-found
	helm uninstall taba -n $(QUEUE_NAMESPACE) --ignore-not-found
	kubectl delete namespace $(QUEUE_NAMESPACE) --ignore-not-found

# --- KEDA (autoscales Fluentd on Prometheus metrics) ---
# After deploy-prometheus: its ServiceMonitors need the Prometheus Operator CRDs.
deploy-keda: helm-repos
	helm upgrade --install keda kedacore/keda \
		--version $(KEDA_VERSION) \
		--namespace $(KEDA_NAMESPACE) --create-namespace \
		--values dev/keda/values.yaml \
		--wait --timeout 5m

# The ScaledObject for logging/lab-fluentd, after deploy-logging and deploy-keda.
deploy-autoscaling: deploy-keda
	kubectl apply -f dev/keda/scaledobject-fluentd.yaml
	kubectl wait --for=condition=Ready scaledobject/fluentd -n $(LOGGING_NAMESPACE) --timeout=120s
	kubectl get scaledobject,hpa -n $(LOGGING_NAMESPACE)

# --- Grafana (Loki + Prometheus data sources, lab dashboard) ---
deploy-grafana: helm-repos
	helm upgrade --install grafana grafana-community/grafana \
		--version $(GRAFANA_CHART_VERSION) \
		--namespace $(MONITORING_NAMESPACE) --create-namespace \
		--values dev/grafana/values.yaml \
		--wait --timeout 5m
	kubectl create configmap logging-lab-dashboards -n $(MONITORING_NAMESPACE) \
		--from-file=dev/grafana/dashboards/ --dry-run=client -o yaml \
		| kubectl label --local -f - grafana_dashboard=1 -o yaml \
		| kubectl apply -f -

# --- Demo log sources: one labelled, one not ---
deploy-demo:
	kubectl apply -f dev/demo/log-generators.yaml
	kubectl rollout status deployment/log-generator -n demo-collected --timeout=120s
	kubectl rollout status deployment/log-generator -n demo-ignored --timeout=120s

# The load generator for the scaling scenarios, at 0 replicas (re-applying
# resets it to 0: load is off until `make load-on`).
deploy-load:
	kubectl apply -f dev/demo/load-generator.yaml

# --- HTTPS gateway (NGINX Gateway Fabric; host ports -> NodePort 30080/30443 via kind) ---
$(GATEWAY_API_CRDS):
	@mkdir -p $(DEV_CACHE)
	curl -sSfL --retry 6 --retry-all-errors --retry-delay 3 --connect-timeout 20 --max-time 300 \
		-o $@.tmp https://github.com/kubernetes-sigs/gateway-api/releases/download/$(GATEWAY_API_VERSION)/standard-install.yaml
	mv $@.tmp $@

# Server-side: the CRDs exceed the 256KB annotation limit of client-side apply.
deploy-gateway-api: $(GATEWAY_API_CRDS)
	kubectl apply --server-side -f $(GATEWAY_API_CRDS)

# Local CA + *.localhost server cert (dev/scripts/gen-certs.sh).
certs:
	CERT_DIR=$(CERT_DIR) CA_DIR=$(CA_DIR) ./dev/scripts/gen-certs.sh

# After the apps: the routes live in their namespaces (monitoring, loki).
deploy-gateway: certs deploy-gateway-api
	helm upgrade --install ngf oci://ghcr.io/nginx/charts/nginx-gateway-fabric --version $(NGF_VERSION) \
		--namespace nginx-gateway --create-namespace \
		--values dev/gateway/ngf-values.yaml \
		--wait --timeout 5m
	kubectl -n nginx-gateway create secret tls localhost-tls \
		--cert=$(CERT_DIR)/tls.crt --key=$(CERT_DIR)/tls.key \
		--dry-run=client -o yaml | kubectl apply -f -
	sed 's|@HTTPS_PORT@|$(GATEWAY_HTTPS_PORT)|' dev/gateway/gateway.yaml | kubectl apply -f -
	kubectl wait --for=condition=Programmed gateway/gateway -n nginx-gateway --timeout=180s
	@# Programmed is set before the per-Gateway NGINX pod (gateway-nginx) is up.
	kubectl rollout status deployment/gateway-nginx -n nginx-gateway --timeout=180s

# Adds the CA to your login keychain, trusted for SSL only, so Safari,
# Chrome, Edge and macOS curl accept the gateway cert. macOS asks for your
# password. Undo: security remove-trusted-cert $(CERT_DIR)/ca.crt &&
# security delete-certificate -c "Logging lab local CA" $$HOME/Library/Keychains/login.keychain-db.
trust-ca-macos: certs
	security add-trusted-cert -r trustRoot -p ssl \
		-k $$HOME/Library/Keychains/login.keychain-db $(CERT_DIR)/ca.crt
	@echo "Trusted \"Logging lab local CA\" for SSL in your login keychain."

# Windows user's Trusted Root store (from WSL). Undo with certmgr.msc.
trust-ca-windows: certs
	powershell.exe -NoProfile -Command "Import-Certificate -FilePath '$$(wslpath -w $(CERT_DIR)/ca.crt)' -CertStoreLocation Cert:\\CurrentUser\\Root | Format-List Subject,Thumbprint"

# WSL's system store, plus Linux Chrome's NSS database when certutil exists.
trust-ca-wsl: certs
	sudo cp $(CERT_DIR)/ca.crt /usr/local/share/ca-certificates/$(CA_NAME).crt
	sudo update-ca-certificates
	@if command -v certutil >/dev/null; then \
		mkdir -p $$HOME/.pki/nssdb; \
		[ -f $$HOME/.pki/nssdb/cert9.db ] || certutil -N -d sql:$$HOME/.pki/nssdb --empty-password; \
		certutil -A -d sql:$$HOME/.pki/nssdb -t "C,," -n $(CA_NAME) -i $(CERT_DIR)/ca.crt; \
	fi

# --- Full setup ---
setup: cluster deploy-prometheus deploy-loki deploy-logging deploy-autoscaling deploy-grafana deploy-demo deploy-load deploy-gateway
	@echo ""
	@echo "Setup complete."
	@echo "Grafana:    https://grafana.localhost$(HTTPS_SUFFIX)  (user admin, password: make grafana-password)"
	@echo "Prometheus: https://prometheus.localhost$(HTTPS_SUFFIX)"
	@echo "Loki API:   https://loki.localhost$(HTTPS_SUFFIX)"
	@echo "MinIO:      https://minio.localhost$(HTTPS_SUFFIX)  (credentials: Secret loki/minio-credentials)"
	@echo "Trust CA:   make trust-ca-macos (macOS), make trust-ca-windows / trust-ca-wsl (Windows/WSL)"
	@echo "Pipeline:   $(PIPELINE)$(if $(filter queue,$(PIPELINE)), (Fluentd -> taba -> Alloy -> Loki; make queue-status))"
	@echo "Validate:   make test$(if $(filter queue,$(PIPELINE)), PIPELINE=queue)"

# --- Validation ---
test:
	LOGGING_NAMESPACE=$(LOGGING_NAMESPACE) LOKI_NAMESPACE=$(LOKI_NAMESPACE) \
	MONITORING_NAMESPACE=$(MONITORING_NAMESPACE) CA_CERT=$(CERT_DIR)/ca.crt \
	GATEWAY_HTTP_PORT=$(GATEWAY_HTTP_PORT) GATEWAY_HTTPS_PORT=$(GATEWAY_HTTPS_PORT) \
	PIPELINE=$(PIPELINE) QUEUE_NAMESPACE=$(QUEUE_NAMESPACE) \
		./dev/scripts/validate.sh

status:
	kubectl get logging,fluentbitagent
	kubectl get clusterflow,clusteroutput,flow,output -A
	kubectl get pods -n $(LOGGING_NAMESPACE) -o wide
	kubectl get pods -n $(LOKI_NAMESPACE) -o wide

# --- Exercises ---
# Adds clusterFlow: "true" to the demo-ignored pod template: a new pod rolls
# out and, within a minute, {namespace="demo-ignored"} appears in Loki.
label-ignored:
	kubectl patch deployment/log-generator -n demo-ignored --type merge \
		-p '{"spec":{"template":{"metadata":{"labels":{"clusterFlow":"true"}}}}}'
	kubectl rollout status deployment/log-generator -n demo-ignored --timeout=120s

# Back to unlabelled: the namespace's logs stop reaching Loki.
unlabel-ignored:
	kubectl patch deployment/log-generator -n demo-ignored --type json \
		-p '[{"op":"remove","path":"/spec/template/metadata/labels/clusterFlow"}]'
	kubectl rollout status deployment/log-generator -n demo-ignored --timeout=120s

# --- Scaling scenarios (dev/keda/scaledobject-fluentd.yaml) ---
# Scenario A, load: ~450 records/s per replica (measured). The records trigger scales
# Fluentd up within ~1 min; load-off scales it back down after the HPA's
# 60s stabilization window, several pods at once (Parallel).
load-on:
	kubectl patch deployment/log-generator -n demo-load --type merge \
		-p '{"spec":{"template":{"spec":{"nodeSelector":$(if $(LOAD_ZONE),{"topology.kubernetes.io/zone":"$(LOAD_ZONE)"},null)}}}}'
	kubectl scale deployment/log-generator -n demo-load --replicas=$(LOAD_REPLICAS)
	@echo "Load on ($(LOAD_REPLICAS) x ~450 records/s$(if $(LOAD_ZONE), in $(LOAD_ZONE) only)). Watch: make watch-scaling"

load-off:
	kubectl scale deployment/log-generator -n demo-load --replicas=0
	@echo "Load off. Fluentd scales down after ~1-2 min. Watch: make watch-scaling"

# Scenario B, Loki outage: no write path, so Fluentd's Loki buffer fills
# and the backlog trigger adds replicas that can't flush either. loki-restore
# brings the write path back; buffered chunks flush, from the PVCs of the
# pods that are still running, or of removed ones through the drainer Jobs.
loki-outage:
	kubectl scale statefulset/loki-write -n $(LOKI_NAMESPACE) --replicas=0
	@echo "Loki write path down. Watch: make watch-scaling"

loki-restore:
	kubectl scale statefulset/loki-write -n $(LOKI_NAMESPACE) --replicas=2
	kubectl rollout status statefulset/loki-write -n $(LOKI_NAMESPACE) --timeout=300s

# Fluentd pods, buffer PVCs (drain-status label) and drainer Jobs, every 5s.
watch-scaling:
	@while true; do clear; date; echo; $(MAKE) -s scaling-status; sleep 5; done

scaling-status:
	@kubectl get scaledobject/fluentd hpa -n $(LOGGING_NAMESPACE) 2>/dev/null || true
	@echo
	@kubectl get statefulset/lab-fluentd -n $(LOGGING_NAMESPACE) \
		-o custom-columns='STATEFULSET:.metadata.name,POLICY:.spec.podManagementPolicy,DESIRED:.spec.replicas,READY:.status.readyReplicas'
	@echo
	@kubectl get pods -n $(LOGGING_NAMESPACE) -l app.kubernetes.io/name=fluentd -o wide 2>/dev/null || true
	@echo
	@kubectl get pvc -n $(LOGGING_NAMESPACE) -L logging.banzaicloud.io/drain-status
	@echo
	@kubectl get jobs -n $(LOGGING_NAMESPACE) 2>/dev/null || true

# Known issue: a Fluentd pod-template change (image bump, env, resources)
# while KEDA owns the replicas takes every Fluentd pod down at once.
# REPLICAS (default 4) and WATCH (seconds, default 90) are passed through.
repro-rollout:
	LOGGING_NAMESPACE=$(LOGGING_NAMESPACE) ./dev/scripts/repro-rollout.sh

# --- Zones ---
# Zone labels from dev/kind/kind-config.yaml, for a cluster created before
# they were added there (kind only sets node labels at creation).
zones:
	kubectl label node $(CLUSTER_NAME)-control-plane $(CLUSTER_NAME)-worker topology.kubernetes.io/zone=zone-a --overwrite
	kubectl label node $(CLUSTER_NAME)-worker2 topology.kubernetes.io/zone=zone-b --overwrite
	@kubectl get nodes -L topology.kubernetes.io/zone

# Swap the Fluentd ScaledObject: zone-aware (busiest zone, multiples of the
# zone count) or the simple one (cluster-wide average).
autoscaling-zones:
	kubectl apply -f dev/keda/scaledobject-fluentd-zones.yaml
	kubectl wait --for=condition=Ready scaledobject/fluentd -n $(LOGGING_NAMESPACE) --timeout=120s

autoscaling-simple:
	kubectl apply -f dev/keda/scaledobject-fluentd.yaml
	kubectl wait --for=condition=Ready scaledobject/fluentd -n $(LOGGING_NAMESPACE) --timeout=120s

# Fluent Bit -> Fluentd connections by zone (same-zone vs cross-zone).
# SAMPLES (default 12) and INTERVAL (seconds, default 5) are passed through.
zone-traffic:
	LOGGING_NAMESPACE=$(LOGGING_NAMESPACE) ./dev/scripts/zone-traffic.sh

# --- Utilities ---
grafana-password:
	@kubectl get secret grafana -n $(MONITORING_NAMESPACE) -o jsonpath='{.data.admin-password}' | base64 -d; echo

port-grafana:
	kubectl port-forward -n $(MONITORING_NAMESPACE) svc/grafana 3000:80

port-loki:
	kubectl port-forward -n $(LOKI_NAMESPACE) svc/loki-gateway 3100:80

port-prometheus:
	kubectl port-forward -n $(MONITORING_NAMESPACE) svc/prometheus-kube-prometheus-prometheus 9090:9090

logs-operator:
	kubectl logs -n $(LOGGING_NAMESPACE) deploy/logging-operator -f

logs-fluentd:
	kubectl logs -n $(LOGGING_NAMESPACE) statefulset/lab-fluentd -c fluentd -f

logs-fluentbit:
	kubectl logs -n $(LOGGING_NAMESPACE) -l app.kubernetes.io/name=fluentbit -c fluent-bit -f --max-log-requests 5

# The Fluentd config the operator generated from the ClusterFlow/ClusterOutput.
fluentd-config:
	@kubectl get secret lab-fluentd-app -n $(LOGGING_NAMESPACE) -o jsonpath='{.data.fluentd\.conf}' | base64 -d

# --- Cleanup ---
clean:
	kind delete cluster --name $(CLUSTER_NAME)
