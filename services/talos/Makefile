TOFU ?= tofu
PLAN_FILE ?= deployment.tfplan

.PHONY: init validate plan apply
init:
	$(TOFU) init

validate:
	$(TOFU) fmt -check -recursive
	$(TOFU) validate
	$(TOFU) test

plan:
	umask 077; $(TOFU) plan -out="$(PLAN_FILE)"

apply:
	test -f "$(PLAN_FILE)"
	$(TOFU) apply "$(PLAN_FILE)"
