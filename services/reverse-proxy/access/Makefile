TOFU ?= tofu
PLAN_FILE ?= deployment.tfplan

.PHONY: init validate require-token plan apply
init:
	$(TOFU) init

validate:
	$(TOFU) fmt -check
	$(TOFU) validate

require-token:
	@test -n "$$VAULT_TOKEN" || { printf '%s\n' 'Supply the authorised VAULT_TOKEN in the environment.' >&2; exit 1; }

plan: require-token
	$(TOFU) plan -out="$(PLAN_FILE)"

apply: require-token
	test -f "$(PLAN_FILE)"
	$(TOFU) apply "$(PLAN_FILE)"
