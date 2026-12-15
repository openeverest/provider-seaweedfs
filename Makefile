## Location to install dependencies to
LOCALBIN ?= $(shell pwd)/bin
$(LOCALBIN):
	mkdir -p $(LOCALBIN)

# CONTAINER_TOOL defines the container tool to be used for building images.
CONTAINER_TOOL ?= docker

# Image URL to use for building/pushing image targets
IMG ?= ghcr.io/openeverest/provider-seaweedfs-dev:latest

# Commit of openeverest/openeverest pinned in go.mod (a tag or a pseudo-version).
# CI builds the OpenEverest controller from it. Override it (e.g.
# OPENEVEREST_REF=main) to build against another core ref.
OPENEVEREST_REF ?= $(shell sed -n 's/.*"Hash":"\([0-9a-f]*\)".*/\1/p' \
	"$$(go mod download -json github.com/openeverest/openeverest/v2 | sed -n 's/.*"Info": "\(.*\)",/\1/p')")

# Local checkout of openeverest/openeverest (at OPENEVEREST_REF) used to build
# and deploy the OpenEverest controller for integration tests.
OPENEVEREST_DIR ?= _openeverest

# Image URL for OpenEverest controller used in integration tests (must be pre-built).
OPENEVEREST_CONTROLLER_IMG ?= ghcr.io/openeverest/openeverest-controller-dev:0.0.0

# Split IMG into repository and tag for Helm values
_IMG_REPO = $(firstword $(subst :, ,$(IMG)))
_IMG_TAG  = $(lastword $(subst :, ,$(IMG)))

# controller-gen version
CONTROLLER_TOOLS_VERSION ?= v0.18.0
CONTROLLER_GEN ?= $(LOCALBIN)/controller-gen-$(CONTROLLER_TOOLS_VERSION)

# yq version for YAML processing
YQ_VERSION ?= v4.44.6
YQ ?= $(LOCALBIN)/yq-$(YQ_VERSION)

# golangci-lint version
GOLANGCI_LINT_VERSION ?= v2.14.0
GOLANGCI_LINT ?= $(LOCALBIN)/golangci-lint-$(GOLANGCI_LINT_VERSION)

# Helm chart directory
CHART_DIR ?= charts/provider-seaweedfs
SEAWEEDFS_OPERATOR_HELM_REPO ?= https://seaweedfs.github.io/seaweedfs-operator/

# Ref used to find committed changes that still need a copyright header.
# Matches the CI check (origin/<base>...HEAD) and also includes the local diff.
COPYRIGHT_BASE ?= origin/main

.PHONY: help
help: ## Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

##@ Development

.PHONY: run
run: generate ## Run the provider locally, without the admission webhook (it needs the chart's certificate).
	go run cmd/provider/main.go --admission=false

.PHONY: lint
lint: golangci-lint ## Run golangci-lint.
	$(GOLANGCI_LINT) run

.PHONY: add-copyright
add-copyright: ## Add copyright headers to changed Go files.
	@tmp=$$(mktemp); \
	{ \
		git diff --name-only --diff-filter=ACM; \
		git diff --name-only --diff-filter=ACM --cached; \
		if git rev-parse --verify --quiet $(COPYRIGHT_BASE) >/dev/null; then \
			git diff --name-only --diff-filter=ACM $(COPYRIGHT_BASE)...HEAD; \
		else \
			echo "warning: $(COPYRIGHT_BASE) not found; checking the local diff only" >&2; \
		fi; \
	} | grep -E '\.go$$' | sort -u > "$$tmp" || true; \
	if [ ! -s "$$tmp" ]; then \
		echo "No changed Go files."; \
		rm -f "$$tmp"; \
		exit 0; \
	fi; \
	echo "Checking:"; \
	cat "$$tmp"; \
	set --; \
	while IFS= read -r f; do \
		set -- "$$@" "$$f"; \
	done < "$$tmp"; \
	rm -f "$$tmp"; \
	python3 hack/add_copyright.py "$$@"; \
	status=$$?; \
	if [ "$$status" -eq 1 ]; then \
		echo "Copyright headers updated."; \
		exit 0; \
	fi; \
	if [ "$$status" -eq 0 ]; then \
		echo "Copyright headers already present."; \
	fi; \
	exit "$$status"

.PHONY: test
test: ## Run unit tests.
	go test ./... -coverprofile cover.out

##@ Code Generation

.PHONY: manifests
manifests: controller-gen ## Generate RBAC manifests using controller-gen from kubebuilder markers.
	$(CONTROLLER_GEN) rbac:roleName=manager-role paths="./..." output:rbac:dir=config/rbac

.PHONY: helm-sync-rbac
helm-sync-rbac: yq ## Sync generated RBAC rules into the Helm chart.
	@echo "Syncing RBAC rules from config/rbac/role.yaml to Helm chart..."
	@$(YQ) '.rules' config/rbac/role.yaml > $(CHART_DIR)/generated/rbac-rules.yaml
	@echo "Done."

.PHONY: generate
generate: manifests helm-sync-rbac ## Run all code generation (RBAC + Helm sync + provider spec from definition/).
	go generate ./...
	@echo "All generation complete."

GENERATED_PATHS = config/ definition/ $(CHART_DIR)/generated/ $(CHART_DIR)/Chart.yaml \
	$(CHART_DIR)/templates/_openeverest_contract.tpl \
	$(CHART_DIR)/templates/openeverest-compat-check.yaml

.PHONY: verify
verify: ## Verify that generated files are up-to-date and the chart is stamped with the OpenEverest it is built against (for CI).
	@$(MAKE) generate
	@if [ -z "$$(git status --porcelain -- $(GENERATED_PATHS))" ]; then \
		echo "Generated files are up-to-date."; \
	else \
		echo "ERROR: Generated files are out of date. Run 'make generate' and commit the changes."; \
		git status --short -- $(GENERATED_PATHS); \
		git diff -- $(GENERATED_PATHS); \
		exit 1; \
	fi
	go tool provider-sdk verify --chart-dir $(CHART_DIR)

##@ Release

.PHONY: bump
bump: yq ## Set the provider release to VERSION in Chart.yaml and regenerate; commit the result, then tag vVERSION.
	@if [ -z "$(VERSION)" ]; then echo "Usage: make bump VERSION=X.Y.Z"; exit 1; fi
	$(YQ) -i '.version = "$(VERSION)" | .appVersion = "$(VERSION)"' $(CHART_DIR)/Chart.yaml
	@$(MAKE) generate

##@ Build

.PHONY: build
build: generate ## Build provider binary.
	go build -o bin/provider cmd/provider/main.go

.PHONY: docker-build
docker-build: ## Build docker image.
	$(CONTAINER_TOOL) build -t ${IMG} .

.PHONY: docker-push
docker-push: ## Push docker image.
	$(CONTAINER_TOOL) push ${IMG}

##@ Helm

.PHONY: helm-deps
helm-deps: ## Download Helm chart dependencies.
	@helm repo add seaweedfs-operator $(SEAWEEDFS_OPERATOR_HELM_REPO) >/dev/null 2>&1 || true
	helm repo update seaweedfs-operator
	helm dependency update $(CHART_DIR)

.PHONY: helm-install
helm-install: helm-deps ## Install the provider using Helm.
	helm install provider-seaweedfs $(CHART_DIR) --create-namespace

.PHONY: helm-upgrade
helm-upgrade: helm-deps ## Upgrade the provider using Helm.
	helm upgrade provider-seaweedfs $(CHART_DIR)

.PHONY: helm-uninstall
helm-uninstall: ## Uninstall the provider using Helm.
	helm uninstall provider-seaweedfs

.PHONY: helm-template
helm-template: helm-deps ## Render Helm chart templates locally (dry-run).
	helm template provider-seaweedfs $(CHART_DIR)

##@ Testing

# .PHONY: test-unit
test-unit: ## Run unit tests.
	go test -race ./... -coverprofile cover.out

.PHONY: test-integration
test-integration: ## Run all integration tests against K8S cluster.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration

.PHONY: test-integration-core
test-integration-core: ## Run core integration tests.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration/core

.PHONY: test-integration-core-standalone
test-integration-core-standalone: ## Run core standalone integration tests.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration/core/standalone

.PHONY: test-integration-core-validation
test-integration-core-validation: ## Run core validation integration tests.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration/core/validation

.PHONY: test-integration-monitoring-metrics
test-integration-monitoring-metrics: ## Run metrics exposure integration tests.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration/monitoring/metrics

.PHONY: test-integration-backup-on-demand
test-integration-backup-on-demand: ## Run on-demand backup integration tests.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration/backup/on-demand

.PHONY: test-integration-backup-scheduled
test-integration-backup-scheduled: ## Run scheduled backup integration tests.
	. ./test/vars.sh && chainsaw test --config ./test/integration/.chainsaw.yaml ./test/integration/backup/scheduled

.PHONY: test-e2e-cluster
test-e2e-cluster: ## Run the e2e suite against a real seaweedfs-operator.
	@kubectl get crd seaweeds.seaweed.seaweedfs.com >/dev/null 2>&1 || { \
		echo "Seaweed CRD is missing in context '$$(kubectl config current-context)'."; \
		echo "Install the provider first: make deploy-provider-e2e"; \
		exit 1; \
	}
	@kubectl -n provider-system get deploy/provider-seaweedfs deploy/seaweedfs-operator >/dev/null 2>&1 || { \
		echo "provider-seaweedfs is not installed in provider-system (context '$$(kubectl config current-context)')."; \
		echo "Install the provider first: make deploy-provider-e2e"; \
		exit 1; \
	}
	. ./test/vars.sh && chainsaw test --config ./test/e2e-cluster/.chainsaw.yaml ./test/e2e-cluster

.PHONY: load-image
load-image: ## Import the provider image (IMG) into the k3d cluster.
	k3d image import ${IMG} -c ${K3D_CLUSTER_NAME}

.PHONY: load-openeverest-controller-image
load-openeverest-controller-image: ## Import the OpenEverest controller image into the k3d cluster.
	k3d image import ${OPENEVEREST_CONTROLLER_IMG} -c ${K3D_CLUSTER_NAME}

.PHONY: openeverest-ref
openeverest-ref: ## Print the openeverest/openeverest ref to build the OpenEverest controller from (OPENEVEREST_REF).
	@test -n "$(OPENEVEREST_REF)" || { echo "cannot resolve the openeverest/openeverest commit pinned in go.mod" >&2; exit 1; }
	@echo $(OPENEVEREST_REF)

.PHONY: openeverest-checkout
openeverest-checkout: ## Check out openeverest/openeverest at OPENEVEREST_REF into OPENEVEREST_DIR.
	@ref="$(OPENEVEREST_REF)"; \
	test -n "$$ref" || { echo "cannot resolve the openeverest/openeverest commit pinned in go.mod" >&2; exit 1; }; \
	if [ ! -d "$(OPENEVEREST_DIR)/.git" ]; then \
		git init -q "$(OPENEVEREST_DIR)"; \
		git -C "$(OPENEVEREST_DIR)" remote add origin https://github.com/openeverest/openeverest; \
	fi; \
	git -C "$(OPENEVEREST_DIR)" fetch --depth 1 origin "$$ref"; \
	git -C "$(OPENEVEREST_DIR)" checkout --force FETCH_HEAD

.PHONY: install-crds
install-crds: ## Install OpenEverest CRDs into the cluster (the Seaweed CRD ships with the chart).
	go mod download github.com/openeverest/openeverest/v2
	kubectl apply --server-side --force-conflicts -f "$$(go list -m -f '{{.Dir}}' github.com/openeverest/openeverest/v2)/config/crd/bases"

# The operator is scaled to 0 so tests drive Seaweed status by hand; its webhook
# would then have no endpoints and reject every Seaweed write, so it is disabled.
.PHONY: deploy-provider-ci
deploy-provider-ci: helm-deps ## Deploy the provider via Helm for CI (IMG must already be imported into k3d).
	helm upgrade --install provider-seaweedfs $(CHART_DIR) \
		--create-namespace \
		--namespace provider-system \
		--set image.repository=$(_IMG_REPO) \
		--set image.tag=$(_IMG_TAG) \
		--set image.pullPolicy=Never \
		--set seaweedfs-operator.replicaCount=0 \
		--set seaweedfs-operator.webhook.enabled=false \
		--wait --timeout 2m

# Real operator: one replica, webhook left at the chart default. The CI target
# disables the webhook only because a scaled-to-zero operator has no endpoints.
.PHONY: deploy-provider-e2e
deploy-provider-e2e: helm-deps ## Deploy the provider via Helm with seaweedfs-operator replicaCount=1.
	helm upgrade --install provider-seaweedfs $(CHART_DIR) \
		--create-namespace \
		--namespace provider-system \
		--set image.repository=$(_IMG_REPO) \
		--set image.tag=$(_IMG_TAG) \
		--set image.pullPolicy=Never \
		--set seaweedfs-operator.replicaCount=1 \
		--wait --timeout 2m

##@ Local Development Cluster

K3D_CLUSTER_NAME ?= provider-seaweedfs-test

.PHONY: k3d-cluster-up
k3d-cluster-up: ## Create a local k3d cluster for development.
	@if k3d cluster list $(K3D_CLUSTER_NAME) >/dev/null 2>&1; then \
		echo "k3d cluster '$(K3D_CLUSTER_NAME)' already exists"; \
	else \
		echo "Creating k3d cluster for testing"; \
		k3d cluster create --config ./dev/k3d_config.yaml; \
	fi

.PHONY: k3d-cluster-down
k3d-cluster-down: ## Delete the local k3d cluster.
	$(info Destroying k3d test cluster)
	k3d cluster delete --config ./dev/k3d_config.yaml

.PHONY: k3d-cluster-reset
k3d-cluster-reset: k3d-cluster-down k3d-cluster-up ## Reset the local k3d cluster.

##@ Tilt Development

.PHONY: dev-up
dev-up: k3d-cluster-up ## Create the k3d cluster and start the Tilt dev environment.
	tilt up -f dev/Tiltfile

.PHONY: dev-down
dev-down: ## Stop the Tilt dev environment (keeps the cluster).
	tilt down -f dev/Tiltfile

.PHONY: dev-destroy
dev-destroy: k3d-cluster-down ## Stop Tilt and delete the k3d cluster.

##@ Tool Dependencies

.PHONY: controller-gen
controller-gen: $(CONTROLLER_GEN) ## Install controller-gen.
$(CONTROLLER_GEN): $(LOCALBIN)
	$(call go-install-tool,$(CONTROLLER_GEN),sigs.k8s.io/controller-tools/cmd/controller-gen,$(CONTROLLER_TOOLS_VERSION))

.PHONY: yq
yq: $(YQ) ## Install yq.
$(YQ): $(LOCALBIN)
	@echo "Installing yq $(YQ_VERSION)..."
	@GOBIN=$(LOCALBIN) go install github.com/mikefarah/yq/v4@$(YQ_VERSION) && mv $(LOCALBIN)/yq $(YQ)

.PHONY: golangci-lint
golangci-lint: $(GOLANGCI_LINT) ## Install golangci-lint.
$(GOLANGCI_LINT): $(LOCALBIN)
	$(call go-install-tool,$(GOLANGCI_LINT),github.com/golangci/golangci-lint/v2/cmd/golangci-lint,$(GOLANGCI_LINT_VERSION))

# go-install-tool will 'go install' any package with custom target and target name. Usage:
# $(call go-install-tool,<target>,<package>,<version>)
define go-install-tool
@[ -f $(1) ] || { \
set -e; \
package=$(2)@$(3); \
echo "Installing $${package}"; \
GOBIN=$(LOCALBIN) go install $${package}; \
mv -f $$(echo "$(1)" | sed "s/-$(3)$$//") $(1); \
}
endef
