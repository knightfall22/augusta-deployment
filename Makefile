# Local deployment of Augusta on the kind cluster. Run from this directory:
#
#   make prereqs        # once per cluster: Gateway API CRDs Cilium needs
#   make certs          # mTLS certificates for the workers and schedulers
#   make worker-images  # build the five simulated worker images
#   make kind-load      # load them into kind
#   make deploy         # apply observability/k8s, then k8s
#
# See deployment_guide.md for what each piece does.

KIND_CLUSTER ?= kind
REPO_ROOT    := $(abspath ..)
WORKER_TAG   ?= local
# Gateway API release whose CRDs Cilium 1.20 requires (TLSRoute and
# ReferenceGrant at v1, BackendTLSPolicy).
GATEWAY_API_VERSION ?= v1.5.1

# name:profile settings, passed to deployment/workers/Dockerfile as build args.
WORKERS := quick steady slow flaky batch

quick_ARGS  := --build-arg PROFILE=quick  --build-arg MIN_DURATION=50ms  --build-arg MAX_DURATION=300ms --build-arg FAILURE_RATE=0.02 --build-arg TAGS=sim,quick
steady_ARGS := --build-arg PROFILE=steady --build-arg MIN_DURATION=1s    --build-arg MAX_DURATION=3s    --build-arg FAILURE_RATE=0.05 --build-arg TAGS=sim,steady
slow_ARGS   := --build-arg PROFILE=slow   --build-arg MIN_DURATION=5s    --build-arg MAX_DURATION=20s   --build-arg FAILURE_RATE=0.05 --build-arg TAGS=sim,slow
flaky_ARGS  := --build-arg PROFILE=flaky  --build-arg MIN_DURATION=500ms --build-arg MAX_DURATION=5s    --build-arg FAILURE_RATE=0.30 --build-arg TAGS=sim,flaky
batch_ARGS  := --build-arg PROFILE=batch  --build-arg MIN_DURATION=200ms --build-arg MAX_DURATION=2s    --build-arg FAILURE_RATE=0.05 --build-arg TAGS=sim,batch --build-arg BATCH_TASK=true

.PHONY: prereqs
prereqs:
	kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/$(GATEWAY_API_VERSION)/standard-install.yaml
	# The operator only checks for the CRDs at startup.
	kubectl -n kube-system rollout restart deployment/cilium-operator
	kubectl -n kube-system rollout status deployment/cilium-operator
	kubectl wait --for=condition=Accepted gatewayclass/cilium --timeout=120s

# Signs one certificate per side with the CA from `make gencert` (repo root) and
# writes them where k8s/kustomization.yaml reads them. SERVER_NAME must match the
# gateway's TLS listener and AUGUSTA_WORKER_TLS_SERVER_NAME.
CA_DIR      ?= $(HOME)/.augusta
SERVER_NAME ?= scheduler.augusta.internal
CERT_OUT    := k8s/certs
CFSSL_SIGN   = cfssl gencert -loglevel=3 -ca=$(CA_DIR)/ca.pem -ca-key=$(CA_DIR)/ca-key.pem \
	-config=$(REPO_ROOT)/certs/ca-config.json

.PHONY: certs
certs:
	@test -f $(CA_DIR)/ca-key.pem || { echo "No CA in $(CA_DIR): run 'make gencert' in the repo root first"; exit 1; }
	mkdir -p $(CERT_OUT)
	$(CFSSL_SIGN) -profile=server -hostname=$(SERVER_NAME) $(REPO_ROOT)/certs/server-csr.json | cfssljson -bare $(CERT_OUT)/scheduler
	$(CFSSL_SIGN) -profile=client -hostname=augusta-worker $(REPO_ROOT)/certs/client-csr.json | cfssljson -bare $(CERT_OUT)/worker
	cp $(CA_DIR)/ca.pem $(CERT_OUT)/ca.pem

.PHONY: worker-images
worker-images: $(addprefix worker-image-,$(WORKERS))

worker-image-%:
	docker build -f $(REPO_ROOT)/deployment/workers/Dockerfile $($*_ARGS) -t augusta-worker-$*:$(WORKER_TAG) $(REPO_ROOT)

.PHONY: kind-load
kind-load:
	kind load docker-image --name $(KIND_CLUSTER) $(foreach w,$(WORKERS),augusta-worker-$(w):$(WORKER_TAG))

.PHONY: deploy
deploy: deploy-observability deploy-augusta

# Observability first: the apps send telemetry to its collector from the start.
.PHONY: deploy-observability
deploy-observability:
	kubectl apply -k observability/k8s

.PHONY: deploy-augusta
deploy-augusta:
	kubectl apply -k k8s

.PHONY: undeploy
undeploy:
	kubectl delete -k k8s --ignore-not-found
	kubectl delete -k observability/k8s --ignore-not-found

# Which scheduler holds the lease, according to the label the sidecar sets.
.PHONY: leader
leader:
	kubectl -n augusta get pods -l app.kubernetes.io/name=augusta-scheduler -L augusta.io/leader
