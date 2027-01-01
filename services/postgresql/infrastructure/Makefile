TOFU ?= tofu
ALLOY ?= alloy
PLAN_FILE ?= deployment.tfplan

.PHONY: init validate validate-telemetry plan apply
init:
	$(TOFU) init

validate:
	$(TOFU) fmt -check -recursive
	$(TOFU) validate
	$(TOFU) test
	bash -n scripts/deploy-certificate.sh
	python3 -B scripts/backup-age.py --help >/dev/null
	python3 -B scripts/check-firewall.py

validate-telemetry:
	$(ALLOY) fmt --test config/postgresql.alloy
	$(ALLOY) validate config/postgresql.alloy

plan:
	$(TOFU) plan -out="$(PLAN_FILE)"

apply:
	test -f "$(PLAN_FILE)"
	$(TOFU) apply "$(PLAN_FILE)"
