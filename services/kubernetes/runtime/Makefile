TOFU ?= tofu
PLAN_FILE ?= deployment.tfplan

.PHONY: init fmt fmt-check tofu-validate test validate envoy-gateway-validate plan apply

init:
	$(TOFU) init

fmt:
	$(TOFU) fmt -recursive

test:
	$(TOFU) test

fmt-check:
	$(TOFU) fmt -check -recursive
	$(TOFU) fmt -check -recursive ../../../modules

tofu-validate:
	$(TOFU) validate

validate: fmt-check tofu-validate test
	$(MAKE) -C ../../../modules/openbao-deployment-access validate

envoy-gateway-validate:
	jq -n --arg controller "$(ENVOY_CONTROLLER_CHART)" --arg crds "$(ENVOY_CRDS_CHART)" \
		'{controller_archive: $$controller, crds_archive: $$crds}' \
		| python3 -B ../scripts/charts/prepare-envoy-gateway.py >/dev/null

plan:
	$(TOFU) plan -out="$(PLAN_FILE)"

apply:
	test -f "$(PLAN_FILE)"
	$(TOFU) apply "$(PLAN_FILE)"
