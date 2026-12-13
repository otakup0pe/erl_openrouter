ROOT_DIR:=$(shell dirname $(realpath $(lastword $(MAKEFILE_LIST))))

.PHONY: all compile test test-all test-local test-eunit test-ct test-dialyzer clean distclean docker-build docker-test dialyzer shell integration test-integration dev-upgrade lint-secrets lint-secrets-staged resolve-checkouts check-emacs-locks fix-build-volume

.PHONY: verify-release-lock local-dev-upgrade test-locked docker-test-locked docs docker-docs local-docs integration-locked prepare-build lint-secrets-history lint-secrets-tree lint-rebar3-attestation lint-rebar3-pin

REBAR3 ?= rebar3
# Passed to Dockerfile.test so the container runs as the caller rather than
# root, keeping files it writes into the bind-mounted tree owned by the caller.
export HOST_UID ?= $(shell id -u)
export HOST_GID ?= $(shell id -g)
CHECKOUTS_OVERRIDE = docker-compose.checkouts.yml
CHECKOUTS_DIR ?=
COMPOSE_BASE ?= docker compose -f docker-compose.test.yml
COMPOSE ?= $(COMPOSE_BASE) -f $(CHECKOUTS_OVERRIDE)
COMPOSE_LOCKED = $(COMPOSE_BASE) -f docker-compose.locked.yml
export REBAR3_VERSION ?= 3.28.0
REBAR3_URL = https://github.com/erlang/rebar3/releases/download/$(REBAR3_VERSION)/rebar3
GITLEAKS_IMAGE ?= ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
GITLEAKS_SOURCE ?= .
# `git` mode reads COMMITS, so it cannot see staged-but-uncommitted content.
# lint-secrets-staged overrides this with the documented staged invocation.
GITLEAKS_FLAGS ?=
GITLEAKS_TREE_FLAGS ?=

export BUILDX_BUILDER ?= default

all: compile

compile:
	$(REBAR3) compile

test: docker-test
test-locked: docker-test-locked
docs: docker-docs

test-all: docker-test integration

resolve-checkouts:
	@sh scripts/resolve-checkouts "$(CHECKOUTS_DIR)" > $(CHECKOUTS_OVERRIDE)

# An unsaved Emacs buffer leaves a `.#name.erl' symlink pointing at
# user@host.pid:boot_time. rebar3 copies the test directory with `cp -RpL',
# which follows symlinks, so a lock whose target does not resolve kills the
# run with "cannot stat '.#name.erl': No such file or directory" -- an error
# naming a file that does not exist. Releases locks whose owning pid is dead
# on this host; refuses to run while any live one remains.
check-emacs-locks:
	@locks=$$( { find src/ -maxdepth 1 -name '.#*'; find test/ -name '.#*'; } 2>/dev/null ); \
	if [ -z "$$locks" ]; then exit 0; fi; \
	myh=$$(hostname); myhf=$$(hostname -f 2>/dev/null || echo "$$myh"); \
	live=""; \
	for lk in $$locks; do \
		tgt=$$(readlink "$$lk" 2>/dev/null); \
		pid=$$(printf '%s' "$$tgt" | sed -n 's/.*\.\([0-9][0-9]*\):[0-9].*/\1/p'); \
		host=$$(printf '%s' "$$tgt" | sed -n 's/^[^@]*@\(.*\)\.[0-9][0-9]*:[0-9].*/\1/p'); \
		if [ -n "$$pid" ] && { [ "$$host" = "$$myh" ] || [ "$$host" = "$$myhf" ]; } && ! kill -0 "$$pid" 2>/dev/null; then \
			echo "check-emacs-locks: releasing stale lock (dead pid $$pid on $$host): $$lk"; \
			rm -f "$$lk"; \
		else \
			live="$$live $$lk"; \
		fi; \
	done; \
	if [ -n "$$live" ]; then \
		echo "ERROR: Emacs lock files in src/ or test/ (live unsaved buffers, or unparseable) -- these break rebar3 builds:"; \
		for lk in $$live; do \
			echo "  $$lk  owner=$$(readlink "$$lk" 2>/dev/null || echo '<unreadable>')"; \
		done; \
		echo "Save or close the unsaved buffers in Emacs, then retry."; \
		echo "owner= is Emacs's user@host.pid:boot_time. On a shared tree that names WHICH session holds the file, so a blocked agent can ask its owner rather than guessing."; \
		exit 1; \
	fi

# The container runs as the caller (see Dockerfile.test), so files an EARLIER
# root-running container left in the build_cache volume cannot be deleted and
# `clean' fails with a screen of "Permission denied". Repairs ownership in
# place rather than discarding the volume, so the cache survives. On demand --
# this is a one-time migration artifact, not a per-build condition.
fix-build-volume: resolve-checkouts
	$(COMPOSE) run --rm --no-deps -T --user 0:0 --entrypoint sh test \
		-c 'chown -R $(HOST_UID):$(HOST_GID) /app/_build'

docker-build: resolve-checkouts check-emacs-locks
	@# docker-compose.test.yml mounts a named volume at /app/_build. If that
	@# directory does not already exist, Docker creates the mount target
	@# inside the bind-mounted project directory as root, and host-side
	@# targets such as `dev-upgrade' can then no longer write there. Creating
	@# it first means Docker finds it and leaves the ownership alone.
	@mkdir -p _build
	@# ⛔ This predicate tests the HOST directory, and the root-owned files
	@# that actually break `clean' live in the build_cache VOLUME mounted
	@# over /app/_build -- so it catches only the case where the host path
	@# itself went root-owned. A screen of "Permission denied" from `clean'
	@# with a writable _build here is the volume, and `make fix-build-volume'
	@# is the repair.
	@if [ ! -w _build ]; then \
		echo "ERROR: _build is not writable by $$(id -un)." >&2; \
		echo "  A previous container run created it as root. Run:" >&2; \
		echo "    sudo chown -R $$(id -u):$$(id -g) _build" >&2; \
		echo "  If the failure is inside the container instead, the volume" >&2; \
		echo "  holds the root-owned files -- run: make fix-build-volume" >&2; \
		exit 1; \
	fi
	$(COMPOSE) build

docker-test: docker-build
	$(COMPOSE) run --rm test

prepare-build:
	@mkdir -p _build
	@if [ ! -w _build ]; then \
		echo "ERROR: _build is not writable by $$(id -un)." >&2; \
		echo "Clear the root-owned directory and stale build volume, then re-run." >&2; \
		exit 1; \
	fi

docker-test-locked: LOCKED_COMMAND := make test-local local-docs
docker-docs: LOCKED_COMMAND := make local-docs
integration-locked: LOCKED_COMMAND := make test-integration
integration-locked: LOCKED_ENV := -e OPENROUTER_API_KEY
dev-upgrade: LOCKED_COMMAND := make local-dev-upgrade
dev-upgrade: LOCKED_ENV := -e DEP
dev-upgrade: export DEP := $(DEP)

docker-test-locked docker-docs integration-locked: LOCK_MOUNT = -v "$(ROOT_DIR)/rebar.lock:/app/rebar.lock:ro"
docker-test-locked docker-docs integration-locked: verify-release-lock

verify-release-lock:
	@sh scripts/verify-erlang-lock

docker-test-locked docker-docs integration-locked dev-upgrade: check-emacs-locks prepare-build
	@set -eu; \
	work="$$(mktemp -d "$${TMPDIR:-/tmp}/erl-openrouter-locked-XXXXXXXX")"; \
	project="$$(basename "$$work" | tr '[:upper:]' '[:lower:]')"; \
	trap 'status=$$?; $(COMPOSE_LOCKED) -p "$$project" down --volumes --rmi local || status=1; rmdir "$$work" || status=1; exit $$status' EXIT; \
	$(COMPOSE_LOCKED) -p "$$project" run --rm --build -T $(LOCK_MOUNT) $(LOCKED_ENV) test $(LOCKED_COMMAND)

local-docs:
	$(REBAR3) ex_doc
	test -s doc/index.html
	test -s doc/api-reference.html

test-local: check-emacs-locks clean test-eunit test-ct test-dialyzer
	$(REBAR3) cover

test-dialyzer:
	$(REBAR3) dialyzer

EUNIT_MODULES = backoff_tests,auth_config_tests,embedding_request_tests,embedding_response_tests,error_classify_tests,generation_response_tests,http_tests,json_tests,key_response_tests,models_response_tests,openrouter_backend_contract_tests,provider_seam_tests,request_build_tests,response_parse_tests,stream_tests,text_tests,tools_tests,usage_tests

test-eunit:
	$(REBAR3) eunit --module=$(EUNIT_MODULES)

test-ct:
	$(REBAR3) ct --dir test

lint-secrets: lint-secrets-history lint-secrets-tree

lint-secrets-history lint-secrets-tree:
	docker run --rm \
		--user "$$(id -u):$$(id -g)" \
		--network none \
		--read-only \
		--cap-drop=ALL \
		--tmpfs /tmp:rw,noexec,nosuid,size=16m \
		-v "$(ROOT_DIR):/repo:ro" \
		-w /repo \
		$(GITLEAKS_IMAGE) $(GITLEAKS_SCAN) $(GITLEAKS_SOURCE) $(GITLEAKS_SCAN_FLAGS) --redact --no-banner --verbose

lint-secrets-history: GITLEAKS_SCAN := git
lint-secrets-history: GITLEAKS_SCAN_FLAGS = $(GITLEAKS_FLAGS)
lint-secrets-tree: GITLEAKS_SCAN := dir
lint-secrets-tree: GITLEAKS_SCAN_FLAGS = $(GITLEAKS_TREE_FLAGS)

lint-secrets-staged: GITLEAKS_FLAGS := --pre-commit --staged
lint-secrets-staged: lint-secrets-history

# No `pre-commit' target: the managed git hook already runs the staged secret
# scan, and with nothing else to add here the hook falls through to `test'.

lint-rebar3-pin:
	@set -eu; \
	pinned_version="$$(sed -n 's/^ARG REBAR3_VERSION=//p' Dockerfile.test)"; \
	pinned_sha256="$$(sed -n 's/^ARG REBAR3_SHA256=//p' Dockerfile.test)"; \
	attested_sha256="$${ATTESTED_REBAR3_SHA256:-}"; \
	if [ "$$pinned_version" != "$$REBAR3_VERSION" ] || \
		! printf '%s\n' "$$attested_sha256" | grep -Eq '^[0-9a-f]{64}$$' || \
		[ "$$pinned_sha256" != "$$attested_sha256" ]; then \
		echo "ERROR: Dockerfile.test rebar3 pin differs from the attested release." >&2; \
		exit 1; \
	fi; \
	printf 'Verified Dockerfile.test rebar3 %s (%s)\n' "$$pinned_version" "$$pinned_sha256"

lint-rebar3-attestation:
	@set -e; \
	tmp="$$(mktemp -d)"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	curl -fsSL "$(REBAR3_URL)" -o "$$tmp/rebar3"; \
	gh attestation verify "$$tmp/rebar3" \
		--repo erlang/rebar3 \
		--signer-workflow erlang/rebar3/.github/workflows/publish.yml \
		--deny-self-hosted-runners; \
	digest="$$(sha256sum "$$tmp/rebar3")"; \
	$(MAKE) lint-rebar3-pin ATTESTED_REBAR3_SHA256="$${digest%% *}"

clean:
	$(REBAR3) clean
	$(REBAR3) as test clean
	rm -rf _build/test/lib/erl_openrouter/test

distclean: clean
	rm -rf _build
	$(COMPOSE) down -v

dialyzer:
	$(REBAR3) dialyzer

shell:
	$(REBAR3) shell

integration: docker-build
	$(COMPOSE) run --rm \
		-e OPENROUTER_API_KEY \
		test make test-integration

test-integration:
	$(REBAR3) ct --dir test/integration

# Resolve in the same fresh Compose environment as the locked build, with
# the repository's lockfile writable through the directory mount.
local-dev-upgrade:
	@set -eu; \
	work=$$(mktemp -d _build/rebar-lock.XXXXXXXX); \
	if [ -f rebar.lock ]; then cp -p rebar.lock "$$work/rebar.lock"; fi; \
	cleanup() { \
		status=$$?; \
		if [ "$$status" -ne 0 ]; then \
			if [ -f "$$work/rebar.lock" ]; then \
				cp -p "$$work/rebar.lock" rebar.lock; \
			else \
				rm -f rebar.lock; \
			fi; \
		fi; \
		rm -f "$$work/rebar.lock" "$$work/refs"; \
		rmdir "$$work"; \
		exit "$$status"; \
	}; \
	trap cleanup EXIT; \
	sh scripts/verify-erlang-lock --snapshot > "$$work/refs"; \
	if [ -n "$${DEP:-}" ]; then \
		$(REBAR3) unlock "$$DEP"; \
	else \
		$(REBAR3) unlock --all; \
	fi; \
	$(REBAR3) deps; \
	$(REBAR3) lock; \
	sh scripts/verify-erlang-lock --since "$$work/refs" $${DEP:+"$$DEP"}
