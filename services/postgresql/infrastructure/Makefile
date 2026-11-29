TOFU ?= tofu
PLAN_FILE ?= deployment.tfplan

.PHONY: init validate plan apply
init:
	$(TOFU) init

validate:
	$(TOFU) fmt -check
	$(TOFU) validate
	bash -n scripts/deploy-certificate.sh
	python3 -B scripts/postgresql-app.py --help >/dev/null
	python3 -B scripts/backup-age.py --help >/dev/null

plan:
	$(TOFU) plan -out="$(PLAN_FILE)"

apply:
	test -f "$(PLAN_FILE)"
	$(TOFU) apply "$(PLAN_FILE)"
