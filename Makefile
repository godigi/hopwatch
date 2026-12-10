# Makefile — top-level entry point for tests, GUI builds, and DMG packaging.
#
# Usage:
#   make test          run both CLI (bats) and GUI test suites
#   make test-fast     run fast CLI contract/unit subset + GUI test suite
#   make test-cli      run bats tests/ in parallel (set BATS_JOBS=1 for serial)
#   make test-gui      run Swift package tests in gui/
#   make lint          run shellcheck (matching CI) and Python syntax checks
#   make gui           build, bundle, and sign the macOS GUI app
#   make dmg           package the signed GUI into a distributable .dmg
#   make clean         clean build artifacts

.PHONY: all test test-fast test-cli test-gui lint gui dmg install-gui clean bump bump-patch bump-minor bump-major hooks ship ship-all

all: test

test: test-cli test-gui

test-fast:
	python3 scripts/run_bats.py --fast
	$(MAKE) -C gui test

test-cli:
	python3 scripts/run_bats.py

test-gui:
	$(MAKE) -C gui test

lint:
	@SHELLCHECK_OPTS="-x" sh -c 'git ls-files -z -- "*.sh" ":!tests/fixtures/*" | xargs -0 shellcheck bin/hopwatch'
	@git ls-files -z -- 'helpers/*.py' 'scripts/*.py' | xargs -0 python3 -m py_compile

visual-audit: gui
	python3 scripts/visual_audit.py

gui:
	$(MAKE) -C gui

dmg:
	$(MAKE) -C gui dmg

install-gui:
	$(MAKE) -C gui install

clean:
	$(MAKE) -C gui clean

hooks:
	git config core.hooksPath .githooks

bump:
	python3 scripts/bump.py

bump-patch:
	python3 scripts/bump.py --type patch

bump-minor:
	python3 scripts/bump.py --type minor

bump-major:
	python3 scripts/bump.py --type major

# Releases on `main` are cut automatically via PR merge -> auto-version.yml ->
# release.yml (main is protected by a GitHub ruleset that requires a reviewed PR).
# `make ship` / `make ship-all` run full local verification and rebuild/install
# the local app; pass HOPWATCH_DIRECT_PUSH=1 only on an unprotected fork/mirror.
ship: lint test-gui
	@if [ "$$HOPWATCH_DIRECT_PUSH" = "1" ]; then \
	  python3 scripts/bump.py && \
	  git push --atomic origin HEAD:main "$$(git tag --points-at HEAD)"; \
	else \
	  echo "Verification passed. Open and merge a PR into main to trigger auto-version.yml and release.yml."; \
	fi
	$(MAKE) install-gui
	open /Applications/Hopwatch.app

ship-all: lint test
	@if [ "$$HOPWATCH_DIRECT_PUSH" = "1" ]; then \
	  python3 scripts/bump.py && \
	  git push --atomic origin HEAD:main "$$(git tag --points-at HEAD)"; \
	else \
	  echo "All CLI + GUI tests and lint passed. Open and merge a PR into main to trigger auto-version.yml and release.yml."; \
	fi
	$(MAKE) install-gui
	open /Applications/Hopwatch.app
