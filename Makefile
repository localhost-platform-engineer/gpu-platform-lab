# gpu-platform-lab — every target is safe to re-run.
# Flow: argocd-upgrade (once) -> bootstrap (once) -> git push changes, Argo CD syncs them.

KUBE_CONTEXT         ?= kind-kind
ARGOCD_CHART_VERSION ?= 10.20.6
KPS_RELEASE          ?= kps
K                    := kubectl --context $(KUBE_CONTEXT)

NODE                 ?= kind-worker2

.PHONY: help check refresh ship argocd-diff argocd-upgrade argocd-password argocd-ui bootstrap status grafana prometheus model-test where ha-probe node-down node-up lb-up lb-down lb-reload lb-logs gateway-url gw-probe native-model native-up native-test metrics-check bench-image bench bench-list bench-results

help: ## List targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

check: ## Render every kustomize dir locally (catches YAML mistakes before you push)
	$(K) kustomize platform/namespaces > /dev/null && echo "namespaces ok"
	$(K) kustomize apps/model-server/overlays/in-cluster > /dev/null && echo "model-server ok"
	$(K) kustomize platform/gateway > /dev/null && echo "gateway ok"
	$(K) kustomize apps/model-server/native > /dev/null && echo "model-server-native ok"
	$(K) kustomize loadtest/infra > /dev/null && echo "loadtest ok"
	$(K) kustomize platform/monitoring/extras > /dev/null && echo "monitoring extras ok"

argocd-diff: ## Show what the Argo CD upgrade would change (needs: helm plugin install https://github.com/databus23/helm-diff)
	helm repo update argo
	helm diff upgrade argocd argo/argo-cd -n argocd --kube-context $(KUBE_CONTEXT) \
	  --version $(ARGOCD_CHART_VERSION) -f platform/argocd/values.yaml

argocd-upgrade: ## Upgrade the existing Argo CD Helm release to the pinned version
	helm repo update argo
	helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace --kube-context $(KUBE_CONTEXT) \
	  --version $(ARGOCD_CHART_VERSION) -f platform/argocd/values.yaml --wait --timeout 10m

argocd-password: ## Print the initial admin password
	@$(K) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

argocd-ui: ## Argo CD UI on http://localhost:8081
	$(K) -n argocd port-forward svc/argocd-server 8081:80

# Root first (it may create new apps), then every app in the lab's project.
refresh: ## Make Argo CD check git NOW (instead of waiting for its next poll)
	@$(K) -n argocd annotate application gpu-platform-lab argocd.argoproj.io/refresh=normal --overwrite >/dev/null
	@sleep 3
	@for a in $$($(K) -n argocd get applications -o jsonpath='{range .items[?(@.spec.project=="gpu-platform-lab")]}{.metadata.name}{" "}{end}'); do \
	  $(K) -n argocd annotate application $$a argocd.argoproj.io/refresh=normal --overwrite >/dev/null; done
	@echo "Refresh requested. Watch with: kubectl -n argocd get applications -w"

ship: ## git push, then make Argo CD pick it up immediately
	git push
	$(MAKE) refresh

bootstrap: ## Hand the lab to Argo CD (apply the root app-of-apps)
	$(K) apply -f argocd/root.yaml

status: ## Argo CD apps + lab pods
	$(K) -n argocd get applications
	$(K) -n inference get pods
	$(K) -n monitoring get pods

grafana: ## Grafana on http://localhost:3000 (admin/admin)
	$(K) -n monitoring port-forward svc/$(KPS_RELEASE)-grafana 3000:80

prometheus: ## Prometheus on http://localhost:9090
	$(K) -n monitoring port-forward svc/$(KPS_RELEASE)-kube-prometheus-stack-prometheus 9090:9090

model-test: ## Port-forward the model server and send one chat request
	@$(K) -n inference port-forward svc/model-server 8080:8080 >/dev/null 2>&1 & PF=$$!; sleep 3; \
	curl -s localhost:8080/health; echo; \
	curl -s localhost:8080/v1/chat/completions -H 'Content-Type: application/json' \
	  -d '{"messages":[{"role":"user","content":"Say hi in five words"}],"max_tokens":20}'; echo; \
	curl -s localhost:8080/metrics | grep '^llamacpp' | head -5; \
	kill $$PF

# ---- HA testing -----------------------------------------------------------------------

where: ## Which node each lab / Argo CD pod runs on (check replicas are spread)
	@for ns in inference monitoring argocd; do echo "== $$ns"; \
	  $(K) -n $$ns get pods -o custom-columns='POD:.metadata.name,NODE:.spec.nodeName,READY:.status.containerStatuses[*].ready,STATUS:.status.phase' --no-headers; done

ha-probe: ## From INSIDE the cluster, hit the model Service every second (Ctrl-C to stop). Runs on a node other than NODE
	$(K) -n inference run ha-probe --rm -it --restart=Never --image=curlimages/curl:8.11.1 \
	  --overrides='{"spec":{"affinity":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"NotIn","values":["$(NODE)","kind-control-plane"]}]}]}}}}}' -- \
	  sh -c 'while true; do printf "%s " "$$(date +%T)"; curl -s -o /dev/null -m 2 -w "%{http_code}\n" http://model-server:8080/health || echo DOWN; sleep 1; done'

node-down: ## Simulate a node crash: stop the node's container (NODE=kind-worker2)
	docker stop $(NODE)

node-up: ## Bring the node back (NODE=kind-worker2)
	docker start $(NODE)

# ---- Edge load balancer (HAProxy) -------------------------------------------------------
# A plain container on Docker's "kind" network. No sudo, no Docker socket, no capabilities,
# read-only filesystem; it only publishes ports on 127.0.0.1. Config: edge/haproxy.cfg.

EDGE_IMAGE ?= haproxy:3.4.9-alpine
EDGE_NAME  ?= lab-edge-lb

lb-up: ## Start the edge load balancer on http://*.localtest.me (port 80) + stats on :8404
	docker run -d --name $(EDGE_NAME) --network kind --restart unless-stopped \
	  -p 127.0.0.1:80:8080 -p 127.0.0.1:8404:8404 \
	  --read-only --cap-drop ALL --security-opt no-new-privileges \
	  -v "$(CURDIR)/edge/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
	  $(EDGE_IMAGE)
	@echo "Stats (which nodes are UP): http://localhost:8404"

lb-down: ## Stop and remove the edge load balancer
	docker rm -f $(EDGE_NAME)

lb-reload: ## Apply edits to edge/haproxy.cfg (restarts the container)
	docker restart $(EDGE_NAME)

lb-logs: ## Follow the edge load balancer's logs (health check changes, connections)
	docker logs -f $(EDGE_NAME)

gateway-url: ## Print the URLs for Argo CD, Grafana and the model server
	@echo "  Argo CD : http://argocd.localtest.me"
	@echo "  Grafana : http://grafana.localtest.me"
	@echo "  Model   : http://model.localtest.me/v1/models"
	@echo "  LB stats: http://localhost:8404"

gw-probe: ## From your Mac, through edge LB + gateway, hit the model every 0.5s (Ctrl-C to stop)
	@while true; do printf "%s " "$$(date +%T)"; \
	  curl -s -o /dev/null -m 5 -w '%{http_code} %{time_total}s\n' http://model.localtest.me/health || echo DOWN; \
	  sleep 0.5; done

# ---- Native backend: llama-server on the Mac GPU (Metal) ------------------------------
# Listens on 127.0.0.1 ONLY. Pods reach it via host.docker.internal (Docker Desktop
# forwards that to the Mac's localhost), so it's never exposed to your network.

MODEL_DIR    ?= $(HOME)/models
MODEL_QUANT  ?= q4_k_m
MODEL_FILE   := qwen2.5-1.5b-instruct-$(MODEL_QUANT).gguf
MODEL_URL    := https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/$(MODEL_FILE)
NATIVE_PORT  ?= 8090
NATIVE_SLOTS ?= 4

native-model: ## Download the GGUF model for the native backend (MODEL_QUANT=q4_k_m|q6_k|q8_0)
	@mkdir -p $(MODEL_DIR)
	@if [ -f "$(MODEL_DIR)/$(MODEL_FILE)" ]; then echo "already have $(MODEL_DIR)/$(MODEL_FILE)"; \
	else curl -L --fail -o "$(MODEL_DIR)/$(MODEL_FILE).tmp" "$(MODEL_URL)" && mv "$(MODEL_DIR)/$(MODEL_FILE).tmp" "$(MODEL_DIR)/$(MODEL_FILE)"; fi

native-up: ## Run llama-server on the Mac GPU in the foreground (Ctrl-C to stop)
	llama-server --model "$(MODEL_DIR)/$(MODEL_FILE)" --host 127.0.0.1 --port $(NATIVE_PORT) \
	  --n-gpu-layers 99 --parallel $(NATIVE_SLOTS) --ctx-size $$(( 2048 * $(NATIVE_SLOTS) )) --metrics

native-test: ## Chat request to the native backend THROUGH the edge LB + gateway
	@curl -s -m 60 http://model-gpu.localtest.me/v1/chat/completions -H 'Content-Type: application/json' \
	  -d '{"messages":[{"role":"user","content":"Say hi in five words"}],"max_tokens":20}' \
	  | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["choices"][0]["message"]["content"]); print(d.get("timings",""))'

metrics-check: ## Ask Prometheus which model-server targets it scrapes and whether they're up
	@$(K) -n monitoring port-forward svc/$(KPS_RELEASE)-kube-prometheus-stack-prometheus 9090:9090 >/dev/null 2>&1 & PF=$$!; sleep 3; \
	curl -s 'localhost:9090/api/v1/query?query=up%7Bbackend%21%3D%22%22%7D' | \
	python3 -c 'import sys,json; [print(r["metric"].get("backend"), r["metric"].get("instance"), "UP" if r["value"][1]=="1" else "DOWN") for r in json.load(sys.stdin)["data"]["result"]]'; \
	kill $$PF

# ---- Load testing (step 7): inference-perf as Kubernetes Jobs --------------------------
# Infra (scenarios, results volume, scrape config) is in loadtest/infra via Argo CD.
# A run is an event, so it's started here, not from git.

BENCH_IMAGE ?= inference-perf:v0.7.1-local
BACKEND     ?= in-cluster

bench-image: ## Build inference-perf v0.7.1 for arm64 and load it into the kind nodes (once)
	docker build --platform linux/arm64 -t $(BENCH_IMAGE) https://github.com/kubernetes-sigs/inference-perf.git#v0.7.1
	kind load docker-image $(BENCH_IMAGE) --name kind

bench: ## Start a benchmark Job (BACKEND=in-cluster|native) and follow its output; quantization is read from the server
	@QUANT=$$(./scripts/server-quant.sh $(BACKEND)) && echo "backend=$(BACKEND) quant=$$QUANT" && \
	JOB=$$(sed -e 's/BACKEND/$(BACKEND)/g' -e "s/QUANT/$$QUANT/g" loadtest/job.yaml | $(K) create -f - -o name) && echo "started $$JOB" && \
	$(K) -n loadtest wait --for=condition=Ready pod -l job-name=$${JOB#job.batch/} --timeout=180s || true; \
	$(K) -n loadtest logs -f $$JOB

bench-list: ## List benchmark runs
	$(K) -n loadtest get jobs -l app.kubernetes.io/name=inference-perf -L backend

bench-results: ## Copy all reports from the cluster into ./results
	@mkdir -p results
	$(K) apply -f loadtest/fetch-pod.yaml
	$(K) -n loadtest wait --for=condition=Ready pod/bench-fetch --timeout=120s
	@rm -rf results/.incoming && $(K) -n loadtest cp bench-fetch:/data/reports results/.incoming
	$(K) -n loadtest delete pod bench-fetch --wait=false
	@# Keep only runs not already in ./results (matched on the YYYYMMDD-HHMMSS timestamp,
	@# so renamed folders aren't copied back as duplicates).
	@for d in results/.incoming/*/; do d=$${d%/}; ts=$$(echo $$d | grep -oE '[0-9]{8}-[0-9]{6}$$'); \
	  if ls results | grep -q -- "$$ts$$"; then echo "  have  $$(basename $$d)"; else mv "$$d" results/ && echo "  NEW   $$(basename $$d)"; fi; done
	@rm -rf results/.incoming
