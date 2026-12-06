TOFU ?= tofu
HELM ?= helm
PLAN_FILE ?= deployment.tfplan
KUBE_VERSION ?= 1.36.6
SHELL := /bin/bash
.SHELLFLAGS := -o pipefail -c

.PHONY: init validate render plan apply
init:
	$(TOFU) init

validate:
	$(TOFU) fmt -check -recursive
	$(TOFU) validate
	$(TOFU) test
	yamllint -d relaxed values.yaml

render:
	test -n "$(CHART)"
	printf '%s  %s\n' "$$(cat chart.sha256)" "$(CHART)" \
		| sha256sum --check --status
	$(HELM) template n8n "$(CHART)" --namespace n8n --kube-version "$(KUBE_VERSION)" \
		--values values.yaml $(if $(VALUES),--values "$(VALUES)") \
		| python3 -B post-render.py

plan:
	umask 077; $(TOFU) plan -out="$(PLAN_FILE)"

apply:
	test -f "$(PLAN_FILE)"
	$(TOFU) apply "$(PLAN_FILE)"
