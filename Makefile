.DEFAULT_GOAL := help
.PHONY: help install test coverage cs cs-fix stan check version-check release-check \
	release-line-guard release-line-guard-test contract-drift contract-drift-test \
	harness-up harness-down harness-logs test-integration fixtures php74 rector-rule

help: ## List available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-24s\033[0m %s\n", $$1, $$2}'

install: ## Install Composer dependencies
	composer install

test: ## Run the test suite
	vendor/bin/phpunit

coverage: ## Run tests with coverage (needs Xdebug or PCOV)
	vendor/bin/phpunit --coverage-text

cs: ## Check coding style (PSR-12 / PER-CS)
	vendor/bin/php-cs-fixer fix --dry-run --diff

cs-fix: ## Apply coding style fixes
	vendor/bin/php-cs-fixer fix

# PHPStan's default 128M per worker is not enough for this tree at level 8 (a single process already
# needs about 135M), and which worker crosses it depends on how the files happen to be split.
stan: ## Run static analysis
	vendor/bin/phpstan analyse --memory-limit=512M

check: cs stan test release-line-guard release-line-guard-test contract-drift-test ## Fast pre-push gate (style, static analysis, tests, release-line guard, drift gate tests)

# The integration harness: scripts/octonomy-harness.sh boots a real Octonomy (Postgres plus the
# digest-pinned GHCR image), seeds a global and namespaced corpus, and writes its credentials to
# .octonomy-harness.env. It needs Docker and curl. See docs/development.md.
harness-up: ## Boot and seed the Octonomy container harness, writing .octonomy-harness.env
	@scripts/octonomy-harness.sh up

harness-down: ## Remove the harness containers and their volumes, network, and env file
	@scripts/octonomy-harness.sh down

harness-logs: ## Dump the harness container logs
	@scripts/octonomy-harness.sh logs

# Sources the harness env file when one exists, so the suite reaches a booted harness without the
# caller exporting anything. With no harness every test skips, which is the normal case on a laptop;
# CI sets OCTONOMY_INTEGRATION_REQUIRED=1 to turn that skip into a failure. --fail-on-empty-test-suite
# closes the other vacuous green: a suite that no longer selects any test exits 0 having asserted
# nothing.
test-integration: ## Run the integration suite against a booted harness (skips when none is up)
	@set -e; \
	env_file=$$(scripts/octonomy-harness.sh env); \
	case "$$env_file" in /*) ;; *) env_file="./$$env_file" ;; esac; \
	if [ -f "$$env_file" ]; then set -a; . "$$env_file"; set +a; fi; \
	vendor/bin/phpunit --testsuite integration --fail-on-empty-test-suite

# Re-captures resources/fixtures, the response bodies the unit suite and Testing\FixtureClient replay,
# from a real server.
# Capture writes, so it boots its own fresh harness (replacing a running one, as harness-up always
# does) and removes it afterwards, leaving nothing behind for the read-only integration suite to trip
# over. Commit the result in a PR of its own: a refresh is reviewed, never automatic. See
# docs/development.md.
fixtures: ## Re-capture the response fixtures from a fresh harness (replaces a running harness)
	@set -e; \
	trap 'scripts/octonomy-harness.sh down' EXIT; \
	scripts/octonomy-harness.sh up; \
	env_file=$$(scripts/octonomy-harness.sh env); \
	case "$$env_file" in /*) ;; *) env_file="./$$env_file" ;; esac; \
	set -a; . "$$env_file"; set +a; \
	php scripts/capture-fixtures.php

# The contract drift gate (#31): the newest stable server release, its specs and a fixture capture
# against its image, compared with the vendored baseline. It prints the report and exits 0 when
# nothing moved, 1 on drift, 2 when it could not compare. It boots its own harness under the
# octonomy-php-drift prefix, so yours keeps running (set OCTONOMY_HARNESS_PORT if 8000 is taken), and
# writes nothing into the repository: the baseline moves only in a reviewed PR. Needs Docker, curl,
# PHP and an authenticated gh. OCTONOMY_DRIFT_TAG=vX.Y.Z checks that release instead. CI runs it
# weekly (contract-drift.yml) and opens an issue on drift; see docs/development.md. Make exits 2 for
# drift and a failed run alike: run scripts/contract-drift.sh directly to tell them apart.
contract-drift: ## Compare the newest stable server release with the vendored baseline (needs Docker, gh)
	@set -e; \
	work=$$(mktemp -d); trap 'rm -rf "$$work"' EXIT; \
	status=0; scripts/contract-drift.sh run "$$work" || status=$$?; \
	if [ -f "$$work/report.md" ]; then cat "$$work/report.md"; fi; \
	exit $$status

contract-drift-test: ## Run the drift gate's own tests (offline)
	@scripts/contract-drift-test.sh

# The PHP 7.4 line (epic #4). scripts/php74-downgrade.sh writes the Rector-downgraded tree into a
# temp dir, and scripts/php74-check.sh proves it on a real PHP 7.4 in Docker: lint, @PSR12, PHPStan at
# phpVersion 70400, and PHPUnit 9.6 running exactly the tests main runs. Then the opt-in Rector rule's
# fixture project runs against the tree, where the rule finds writes through @readonly docblocks. CI's
# php74 job runs the same scripts. Dependencies are resolved on the host for PHP 7.4.33: the tree's by
# compat/composer.json's platform setting, the project's by PLATFORM_PHP. The project's symlink to the
# tree is an absolute path, so its container mounts the temp dir at that same path. The image is
# pinned by digest, like the harness's.
PHP74_IMAGE := php:7.4-cli@sha256:620a6b9f4d4feef2210026172570465e9d0c1de79766418d3affd09190a7fda5

php74: ## Downgrade into a temp dir and prove it on PHP 7.4 (needs Docker)
	@set -e; \
	work=$$(mktemp -d); trap 'rm -rf "$$work"' EXIT; \
	composer install --working-dir=tools/rector --no-interaction --no-progress --quiet; \
	scripts/php74-downgrade.sh "$$work/tree"; \
	vendor/bin/phpunit --log-junit "$$work/main-junit.xml"; \
	composer install --working-dir="$$work/tree" --no-interaction --no-progress --quiet; \
	docker run --rm --user "$$(id -u):$$(id -g)" -v "$$PWD/scripts:/scripts:ro" -v "$$work:/work" \
		$(PHP74_IMAGE) /scripts/php74-check.sh /work/tree /work/main-junit.xml; \
	PLATFORM_PHP=7.4.33 scripts/rector-rule-check.sh install "$$work/tree" "$$work/rector-rule"; \
	docker run --rm --user "$$(id -u):$$(id -g)" -v "$$PWD/scripts:/scripts:ro" -v "$$work:$$work" \
		$(PHP74_IMAGE) /scripts/rector-rule-check.sh check "$$work/rector-rule"

# The opt-in Rector rule (#33) the way a project runs it: the SDK from this tree and the newest Rector 2
# go into a copy of rector/tests/project, and scripts/rector-rule-check.sh runs a dry run, the applied
# result against expected/, a second dry run, and PHPStan level 8 on the rule. Composer needs network
# access. make php74 runs the same project on PHP 7.4 against the 1.x tree.
rector-rule: ## Prove the opt-in Rector rule against its fixture project (needs network)
	@set -e; \
	work=$$(mktemp -d); trap 'rm -rf "$$work"' EXIT; \
	scripts/rector-rule-check.sh install . "$$work/project"; \
	scripts/rector-rule-check.sh check "$$work/project"

# Before the first release CHANGELOG.md has only [Unreleased], so there is no heading to match and
# Client::VERSION must stay at this placeholder until the release PR replaces it (docs/versioning.md).
# release-check sets REQUIRE_RELEASE so a release cannot skip the check.
VERSION_PLACEHOLDER := 0.1.0

version-check: ## Verify Client::VERSION matches the latest released CHANGELOG.md heading
	@code_ver=$$(grep -E "const VERSION" src/Client.php | sed -E "s/.*'([^']+)'.*/\1/"); \
	log_ver=$$(grep -m1 -E '^## \[[0-9]' CHANGELOG.md | sed -E 's/^## \[([^]]+)\].*/\1/'); \
	if [ -z "$$code_ver" ]; then \
		echo "could not read Client::VERSION from src/Client.php"; exit 1; \
	fi; \
	if [ -z "$$log_ver" ]; then \
		if [ -n "$(REQUIRE_RELEASE)" ]; then \
			echo "no release heading in CHANGELOG.md: set Client::VERSION to the release version, then add a matching '## [X.Y.Z] - <date>' heading (docs/release.md)"; exit 1; \
		fi; \
		if [ "$$code_ver" != "$(VERSION_PLACEHOLDER)" ]; then \
			echo "version mismatch: Client::VERSION=$$code_ver but CHANGELOG.md has no release heading: keep the $(VERSION_PLACEHOLDER) placeholder outside a release PR, or add '## [$$code_ver] - <date>' in one (docs/release.md)"; exit 1; \
		fi; \
		echo "version OK: nothing released yet (Client::VERSION=$$code_ver is the placeholder)"; exit 0; \
	fi; \
	if [ "$$code_ver" != "$$log_ver" ]; then \
		echo "version mismatch: Client::VERSION=$$code_ver CHANGELOG.md=$$log_ver"; exit 1; \
	fi; \
	echo "version OK: $$code_ver"

# The release-line guard (#30, docs/release.md): asserts that composer.json's php constraint and
# Client::VERSION fit the branch, the release PR and the tag, so a 2.x tag can never publish the 7.4
# line's tree, nor a 1.x tag main's. CI's release-line workflow runs both targets on every PR into a
# line, every push to one, and every tag push. TAG=vX.Y.Z runs the tag checks against the checked-out
# commit, which is the step before `git push origin vX.Y.Z` in the runbook.
release-line-guard: ## Assert this tree fits its release line (TAG=vX.Y.Z: check a tag before pushing it)
	@scripts/release-line-guard.sh $(if $(TAG),--tag $(TAG))

release-line-guard-test: ## Run the release-line guard's fixture tests
	@scripts/release-line-guard-test.sh

release-check: cs stan test release-line-guard release-line-guard-test ## Full pre-release gate (requires a release heading in CHANGELOG.md)
	@$(MAKE) --no-print-directory version-check REQUIRE_RELEASE=1
	@echo "release-check passed"
