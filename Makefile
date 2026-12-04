.PHONY: help generate generate-local bundle-spec test lint fmt-check check build examples \
	sync-readme sync-readme-check config-reference config-reference-check \
	example-coverage docs-md api-compat

help:
	@echo "Camunda Orchestration Cluster API — D SDK"
	@echo ""
	@echo "  make generate                 Fetch + bundle the spec from camunda/camunda (SPEC_REF, default main), then generate"
	@echo "  make generate-local           Regenerate from the committed bundle (what CI checks)"
	@echo "  make bundle-spec              Fetch + bundle only (npm run bundle:spec)"
	@echo "  make test                     dub test (unit tests, @safe gate)"
	@echo "  make lint                     D-Scanner + check-safe.sh"
	@echo "  make build                    dub build -b release"
	@echo "  make examples                 Type-check every example (readme, topology, generated)"
	@echo "  make sync-readme              Inject examples/readme.d regions into README.md"
	@echo "  make sync-readme-check        CI: fail if README snippets drifted"
	@echo "  make config-reference         Inject CAMUNDA_* table into README.md"
	@echo "  make config-reference-check   CI: fail if the table drifted"
	@echo "  make example-coverage         Every spec operation has a region in examples/"
	@echo "  make api-compat [BASE=ref]    Public-API breaks vs a git ref (default origin/stable/10; e.g. BASE=v10.9.1)"
	@echo "  make docs-md                  Generate docs-md/d-sdk/ for camunda-docs"
	@echo "  make check                    Full local CI gate"

bundle-spec:
	npm run bundle:spec

generate: bundle-spec generate-local

generate-local:
	python3 scripts/generate.py

test:
	dub test
	dub test :runtime
	dub run -q --build=unittest --single scripts/api-compat.d -- --DRT-testmode=test-only

lint:
	./scripts/check-safe.sh
	dub run -q dscanner@0.16.0-beta.5 -- --styleCheck --config dscanner.ini source runtime/source

build:
	dub build -b release
	dub build -b release :runtime

examples:
	@set -e; \
	for f in examples/*.d; do \
		echo "dub build --single $$f"; \
		dub build --single "$$f"; \
	done

sync-readme:
	python3 scripts/sync-readme-snippets.py

sync-readme-check:
	python3 scripts/sync-readme-snippets.py --check

config-reference:
	python3 scripts/generate-config-reference.py

config-reference-check:
	python3 scripts/generate-config-reference.py --check

example-coverage:
	python3 scripts/check-example-coverage.py

# Public-API compatibility (see README "API compatibility"). Compares the
# working tree with BASE checked out into a temporary git worktree.
# Exit 1 means breaking changes; 2 means the check itself failed.
BASE ?= origin/stable/10
API_COMPAT_BIN = scripts/.dub/bin/api-compat
api-compat:
	dub build -q --single scripts/api-compat.d
	@set -e; tmp=$$(mktemp -d); \
	trap 'git worktree remove --force "$$tmp/base" >/dev/null 2>&1; rm -rf "$$tmp"' EXIT; \
	git worktree add -q --detach "$$tmp/base" "$(BASE)"; \
	$(API_COMPAT_BIN) --baseline-dir "$$tmp/base" --baseline-tag "$(BASE)"

docs-md:
	python3 scripts/generate-docusaurus-md.py --validate-links

check: test lint examples sync-readme-check config-reference-check example-coverage
	python3 scripts/generate.py
	@git diff --exit-code -- source/camunda/generated docs examples ':(exclude)examples/readme.d' ':(exclude)examples/topology.d' || \
		(echo "generated sources/docs/examples drifted; commit the output of make generate-local" && exit 1)
	python3 scripts/generate-docusaurus-md.py --validate-links
