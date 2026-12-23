# Sokuryu: the Sokuryu CLI, the authenticated MCP server, and the shared auth kernel.
# Compiled natively by ../r2r (zero Ruby required to compile or serve).
RUNNER_SIBLINGS = ../r2r

export CARGO_TARGET_DIR ?= $(if $(wildcard ../r2r/Cargo.toml),$(abspath ../r2r/target),$(abspath build/target))
export RUSTFLAGS ?= -Dwarnings
R2R_TARGET_DIR ?= $(if $(filter %/$(notdir $(CURDIR)),$(CARGO_TARGET_DIR)),$(dir $(CARGO_TARGET_DIR))r2r,$(abspath ../r2r/target))
R2R_FEATURES ?= web
R2R_BIN ?= $(if $(wildcard ../r2r/Cargo.toml),$(R2R_TARGET_DIR)/fast-release/r2r,r2r)
SOKURYU_BIN ?= $(CARGO_TARGET_DIR)/debug/sokuryu
SOKURYU_RELEASE_BIN ?= $(CARGO_TARGET_DIR)/release/sokuryu
SOKURYU_PKG_BIN ?= $(CARGO_TARGET_DIR)/debug/sokuryu-pkg
PREFIX ?= $(HOME)/.local
COLLECTOR_BIN ?= $(CARGO_TARGET_DIR)/debug/r2r-otel-collector

E2E_JOBS ?= 4
E2E_ENV = R2R_DEV_FEATURE_SUPERSET=1
E2E_TARGETS = e2e-core e2e-t6 e2e-t7-packs e2e-t7b-otel e2e-t7c-realtime e2e-t9-postgres e2e-t10-port e2e-t7c-grpc e2e-deploy-fly e2e-r5a e2e-bindings

.PHONY: r2r-bin check-zero-rs check-core check-cli check-fast packaging-check emit build build-release install test e2e $(E2E_TARGETS) check clean collector-emit collector-build
.DEFAULT_GOAL := build

r2r-bin:
	@if [ -f ../r2r/Cargo.toml ]; then \
		CARGO_TARGET_DIR="$(R2R_TARGET_DIR)" cargo build --profile fast-release --quiet --manifest-path ../r2r/Cargo.toml -p r2r-cli --no-default-features --features $(R2R_FEATURES) --bin r2r --locked; \
	fi

# Native validation for the pieces that do not depend on the MCP surface yet.
check-core: r2r-bin
	$(R2R_BIN) check core.rbst

check-cli: r2r-bin
	$(R2R_BIN) check cli.rbst

check-zero-rs:
	@rs=$$(find . -path ./build -prune -o -name '*.rs' -print); \
	if [ -n "$$rs" ]; then echo "ERROR: hand-written .rs files found in sokuryu/:"; echo "$$rs"; exit 1; fi

# The full compose check needs mcp.rbst; run it as soon as that part exists.
check-fast: check-zero-rs check-core check-cli
	@if [ -f mcp.rbst ]; then $(R2R_BIN) check compose.rbst; fi
	@if [ -f collector/app.rbst ]; then $(R2R_BIN) check collector/app.rbst; fi
	@if [ -f packaging/render_packages.rbst ]; then $(R2R_BIN) check packaging/render_packages.rbst; fi

packaging-check: r2r-bin
	$(R2R_BIN) check packaging/render_packages.rbst
	$(R2R_BIN) build --emit-only packaging/render_packages.rbst -o build/sokuryu-pkg
	@if [ -f build/sokuryu-pkg/Cargo.lock ]; then \
		cargo build --manifest-path build/sokuryu-pkg/Cargo.toml --locked; \
		cargo test --manifest-path build/sokuryu-pkg/Cargo.toml --locked; \
	else \
		cargo build --manifest-path build/sokuryu-pkg/Cargo.toml; \
		cargo test --manifest-path build/sokuryu-pkg/Cargo.toml; \
	fi
	$(SOKURYU_PKG_BIN) render-packages --verify-cli-version --repo-root .
	@set -eu; \
	tmp=$$(mktemp -d); \
	trap 'rm -rf "$$tmp"' EXIT; \
	ver=$$(sed -n 's/^cli "sokuryu", version: "\([^"]*\)".*/\1/p' cli.rbst | head -n 1); \
	sha_a=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef; \
	sha_b=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210; \
	sha_c=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; \
	sha_d=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; \
	printf '%s  sokuryu-v%s-aarch64-apple-darwin.tar.gz\n%s  sokuryu-v%s-x86_64-apple-darwin.tar.gz\n%s  sokuryu-v%s-aarch64-unknown-linux-gnu.tar.gz\n%s  sokuryu-v%s-x86_64-unknown-linux-gnu.tar.gz\n' \
		"$$sha_a" "$$ver" "$$sha_b" "$$ver" "$$sha_c" "$$ver" "$$sha_d" "$$ver" > "$$tmp/SHA256SUMS"; \
	$(SOKURYU_PKG_BIN) render-packages --version "$$ver" --checksums "$$tmp/SHA256SUMS" --verify-cli-version --repo-root . --out "$$tmp/out"; \
	ruby -c "$$tmp/out/homebrew/Formula/sokuryu.rb"; \
	grep -Fq 'depends_on "rajangdavis/tap/r2r"' "$$tmp/out/homebrew/Formula/sokuryu.rb"; \
	test -s "$$tmp/out/aur/sokuryu-bin/PKGBUILD"; \
	test -s "$$tmp/out/aur/sokuryu-bin/.SRCINFO"; \
	grep -Fq "$$sha_c" "$$tmp/out/aur/sokuryu-bin/PKGBUILD"; \
	grep -Fq "$$sha_d" "$$tmp/out/aur/sokuryu-bin/PKGBUILD"; \
	grep -Fq "$$sha_c" "$$tmp/out/aur/sokuryu-bin/.SRCINFO"; \
	grep -Fq "$$sha_d" "$$tmp/out/aur/sokuryu-bin/.SRCINFO"; \
	ruby -ryaml -e 'ARGV.each { |f| YAML.safe_load_file(f) }' .github/workflows/ci.yml .github/workflows/release.yml; \
	printf '%s  sokuryu-v%s-x86_64-unknown-linux-gnu.tar.gz\n' "$$sha_d" "$$ver" > "$$tmp/BAD_SUMS"; \
	if $(SOKURYU_PKG_BIN) render-packages --version "$$ver" --checksums "$$tmp/BAD_SUMS" --repo-root . --out "$$tmp/bad_out" >/dev/null 2>&1; then \
		echo "ERROR: expected render-packages to fail closed on missing target checksums" >&2; \
		exit 1; \
	fi

# Emit the composed crate.
emit: r2r-bin
	$(R2R_BIN) build --emit-only compose.rbst -o build/sokuryu

build: emit
	cargo build --manifest-path build/sokuryu/Cargo.toml

build-release: emit
	cargo build --release --manifest-path build/sokuryu/Cargo.toml

install: build-release
	install -d "$(PREFIX)/bin"
	@if [ -f "$(R2R_BIN)" ]; then install -m 755 "$(R2R_BIN)" "$(PREFIX)/bin/r2r"; fi
	install -m 755 "$(SOKURYU_RELEASE_BIN)" "$(PREFIX)/bin/sokuryu"

# Emit and build the standalone OTLP/HTTP collector binary.
collector-emit: r2r-bin
	$(R2R_BIN) build --emit-only collector/app.rbst -o build/collector

collector-build: collector-emit
	cargo build --manifest-path build/collector/Cargo.toml --locked --offline

test: build
	R2R_BIN="$(R2R_BIN)" cargo test --manifest-path build/sokuryu/Cargo.toml

e2e-core:
	$(E2E_ENV) ruby test/e2e.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-t6:
	$(E2E_ENV) ruby test/e2e_t6.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-t7-packs:
	$(E2E_ENV) ruby test/e2e_t7_packs.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-t7b-otel:
	$(E2E_ENV) ruby test/e2e_t7b_otel.rb $(SOKURYU_BIN) $(R2R_BIN) $(COLLECTOR_BIN)

e2e-t7c-realtime:
	$(E2E_ENV) ruby test/e2e_t7c_realtime.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-t9-postgres:
	$(E2E_ENV) ruby test/e2e_t9_postgres.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-t10-port:
	$(E2E_ENV) ruby test/e2e_t10_port.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-t7c-grpc:
	$(E2E_ENV) ruby test/e2e_t7c_grpc.rb $(SOKURYU_BIN) $(R2R_BIN) $(COLLECTOR_BIN)

e2e-deploy-fly:
	$(E2E_ENV) ruby test/e2e_deploy_fly.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-r5a:
	$(E2E_ENV) ruby test/e2e_r5a.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e-bindings:
	$(E2E_ENV) ruby test/e2e_bindings.rb $(SOKURYU_BIN) $(R2R_BIN)

e2e: build collector-build
	$(MAKE) --no-print-directory -j$(E2E_JOBS) $(E2E_TARGETS)

check: check-fast packaging-check build test e2e

clean:
	rm -rf build
