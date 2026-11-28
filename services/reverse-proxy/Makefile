ROOT := $(abspath ../..)
STORAGE_CHECK := qualification/route-storage/check.sh
RUNTIME := qualification/runtime

.PHONY: validate test-route-storage test-runtime
validate:
	tofu fmt -check -recursive
	bash -n $(STORAGE_CHECK)
	for script in $(RUNTIME)/*.sh; do bash -n "$$script" || exit; done
	python3 -B $(ROOT)/scripts/check-service-boundaries.py

test-route-storage:
	bash $(STORAGE_CHECK)

test-runtime:
	bash $(RUNTIME)/check.sh
