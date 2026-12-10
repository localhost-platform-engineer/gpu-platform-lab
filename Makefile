# gpu-platform-lab — every target is safe to re-run.
# Flow: argocd-upgrade (once) -> bootstrap (once) -> git push changes, Argo CD syncs them.

KUBE_CONTEXT         ?= kind-kind
ARGOCD_CHART_VERSION ?= 10.20.6
KPS_RELEASE          ?= kps
K                    := kubectl --context $(KUBE_CONTEXT)

.PHONY: help check argocd-diff argocd-upgrade argocd-password argocd-ui bootstrap status grafana prometheus model-test

help: ## List targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

check: ## Render every kustomize dir locally (catches YAML mistakes before you push)
	$(K) kustomize platform/namespaces > /dev/null && echo "namespaces ok"
	$(K) kustomize apps/model-server/overlays/in-cluster > /dev/null && echo "model-server ok"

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
