ROOT := $(abspath ../..)
STORAGE_CHECK := qualification/route-storage/check.sh

.PHONY: validate test-route-storage
validate:
	tofu fmt -check -recursive
	bash -n $(STORAGE_CHECK)
	python3 -B $(ROOT)/scripts/check-service-boundaries.py

test-route-storage:
	bash $(STORAGE_CHECK)
