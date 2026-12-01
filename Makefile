# econaught — minimalist self-upgrading pure Elm executable (eco native)
ECO_VERSION ?= 0.2.0
ECO_DIR ?= $(HOME)/.local/eco-$(ECO_VERSION)
ECO ?= $(ECO_DIR)/bin/eco
ECO_HOME ?= $(ECO_DIR)/home
ECO_BASE_URL ?= https://github.com/eco-lang/eco-compiler/releases/download/v$(ECO_VERSION)

.PHONY: all clean test fetch-eco embed-source

all: build/econaught

build:
	mkdir -p build

fetch-eco:
	@if [ -x "$(ECO)" ]; then \
		mkdir -p "$(ECO_HOME)"; \
		exit 0; \
	fi; \
	os="$$(uname -s)"; arch="$$(uname -m)"; \
	case "$$os:$$arch" in \
		Darwin:arm64) asset="eco-$(ECO_VERSION)-arm64-darwin.tar.gz" ;; \
		Linux:x86_64) asset="eco-$(ECO_VERSION)-x86_64-linux-musl.tar.gz" ;; \
		*) echo "No prebuilt eco $(ECO_VERSION) tarball for $$os/$$arch. Install eco manually and pass ECO=/path/to/eco." >&2; exit 1 ;; \
	esac; \
	tmp="$$(mktemp -d)"; trap 'rm -rf "$$tmp"' EXIT; \
	echo "Fetching $$asset..."; \
	curl -fsSL "$(ECO_BASE_URL)/$$asset" -o "$$tmp/$$asset"; \
	curl -fsSL "$(ECO_BASE_URL)/SHA256SUMS" -o "$$tmp/SHA256SUMS"; \
	expected="$$(awk -v f="$$asset" '$$2 == f || $$2 == ("*" f) { print $$1; exit }' "$$tmp/SHA256SUMS")"; \
	[ -n "$$expected" ] || { echo "Checksum entry for $$asset not found in SHA256SUMS" >&2; exit 1; }; \
	if command -v shasum >/dev/null 2>&1; then \
		actual="$$(shasum -a 256 "$$tmp/$$asset" | awk '{print $$1}')"; \
	else \
		actual="$$(sha256sum "$$tmp/$$asset" | awk '{print $$1}')"; \
	fi; \
	[ "$$actual" = "$$expected" ] || { echo "SHA256 mismatch for $$asset (got $$actual, want $$expected)" >&2; exit 1; }; \
	mkdir -p "$(ECO_DIR)" "$(ECO_HOME)"; \
	top="$$(tar -tzf "$$tmp/$$asset" | head -n 1 | cut -d/ -f1)"; \
	if [ "$$top" = "bin" ] || [ "$$top" = "." ]; then \
		tar -xzf "$$tmp/$$asset" -C "$(ECO_DIR)"; \
	else \
		tar -xzf "$$tmp/$$asset" -C "$(ECO_DIR)" --strip-components=1; \
	fi; \
	[ -x "$(ECO)" ] || { echo "Expected $(ECO) after extracting $$asset" >&2; exit 1; }; \
	echo "Installed eco $(ECO_VERSION) to $(ECO_DIR)"

embed-source:
	@b64="$$(tar -czf - --exclude='src/SelfSource.elm' elm.json src/*.elm | base64 | tr -d '\r\n')"; \
	printf 'module SelfSource exposing (tarGzBase64)\n\ntarGzBase64 : String\ntarGzBase64 =\n    "%s"\n' "$$b64" > src/SelfSource.elm

build/econaught: fetch-eco embed-source elm.json $(filter-out src/SelfSource.elm,$(wildcard src/*.elm)) | build
	rm -f $@
	HOME=$(ECO_HOME) $(ECO) make src/Main.elm --output=$@

test: all
	sh tests/integration.sh

clean:
	rm -rf build eco-stuff src/SelfSource.elm
