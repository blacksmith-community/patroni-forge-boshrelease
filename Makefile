.DEFAULT_GOAL := targets
.PHONY: targets dev check clean

targets:
	@echo "Available targets:"
	@echo "  dev   - Create development release tarball"
	@echo "  check - Render every job template and check it (needs the bosh-template gem)"
	@echo "  clean - Remove the dev release tarball"

dev:
	bosh create-release --force --tarball="$$PWD/patroni-forge-dev.tgz"

check:
	ruby spec/render_check.rb

clean:
	rm -f patroni-forge-dev.tgz
