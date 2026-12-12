# Fast paths for the inner loop. Everything is plain cargo underneath.
.PHONY: check test lint fmt deny unsafe ci hooks watch worktree run serve serve-tls desktop desktop-test desktop-snap dist docker docker-dev tools web web-dev web-test web-e2e serve-web types types-check release

check:            ## type-check everything (no codegen, no link): the inner loop
	cargo check --all-targets

test:             ## run tests with nextest (falls back to cargo test)
	@command -v cargo-nextest >/dev/null && cargo nextest run || cargo test

lint:
	cargo clippy --all-targets -- -D warnings

fmt:
	cargo fmt --all

deny:             ## dependency policy: duplicates, banned crates, advisories, licenses
	cargo deny check

unsafe:           ## unsafe only in the boundary crates AGENTS.md lists
	scripts/check-unsafe.sh

ci:               ## CI's exact commands, fastest first; `scripts/check.sh` alone runs only what your change affects
	scripts/check.sh --all

hooks:            ## pre-push runs scripts/check.sh (skip once: git push --no-verify)
	scripts/install-hooks.sh

watch:            ## re-check on save (bacon); `bacon test`, `bacon clippy` for other jobs
	bacon

worktree:         ## new worktree NAME beside this checkout (REUSE=old reuses a finished one's target/)
	@test -n "$(NAME)" || { echo "usage: make worktree NAME=branch [REUSE=finished-worktree]" >&2; exit 2; }
	scripts/worktree.sh $(if $(REUSE),--reuse $(REUSE)) $(NAME)

serve:
	cargo run -p rb -- serve

serve-tls:
	cargo run -p rb -- serve --addr 127.0.0.1:8443 --self-signed

web:              ## build the web UI into web/dist (embedded by `--features web`)
	cd web && bun install --frozen-lockfile && bun run build

web-dev:          ## Vite dev server on :5173, proxying /api, /healthz, /readyz, /ws to `make serve`
	cd web && bun run dev

web-test:         ## web lint, types, unit tests with coverage gate, dead code
	cd web && bun run validate

serve-web: web    ## rb serve with the embedded UI on http://127.0.0.1:8080
	cargo run -p rb --features web -- serve

web-e2e: web      ## Playwright + axe against `rb serve --features web`
	cargo build --profile ci -p rb --features web
	cd web && RB_BIN=../target/ci/rb bun run e2e

TYPES_GEN = TS_RS_LARGE_INT=number cargo test -q -p rb-server -p rb-core -p rb-tokens --features ts export_bindings
types:            ## regenerate web/src/api/gen from the Rust DTOs (ts-rs); CI fails on drift
	rm -rf web/src/api/gen
	TS_RS_EXPORT_DIR=$(CURDIR)/web/src/api/gen $(TYPES_GEN)

types-check:      ## fail if web/src/api/gen is stale (generates into target/types-check, leaves the tree alone)
	rm -rf target/types-check
	TS_RS_EXPORT_DIR=$(CURDIR)/target/types-check $(TYPES_GEN)
	diff -r target/types-check web/src/api/gen

release:          ## open the release PR for VERSION; merging it publishes (manual tag: scripts/release/bump.sh)
	@test -n "$(VERSION)" || { echo "usage: make release VERSION=x.y.z" >&2; exit 2; }
	scripts/release/release.sh $(VERSION)

desktop:
	cd desktop && cargo run

desktop-test:
	cd desktop && cargo test

desktop-snap:     ## render the desktop app headless to panel.png
	cd desktop && cargo run -- --snap ../panel.png --scene demo

dist:             ## smallest, fastest binary (thin LTO, 1 CGU)
	cargo build --profile dist -p rb

docker:           ## shipping image (thin LTO)
	docker build -f ci/Dockerfile -t rust-build:latest .

docker-dev:       ## quick local image (release profile, incremental)
	docker build -f ci/Dockerfile --build-arg PROFILE=release -t rust-build:dev .

tools:            ## optional dev tools, as prebuilt binaries
	@command -v cargo-binstall >/dev/null || curl -L --proto '=https' --tlsv1.2 -sSf https://raw.githubusercontent.com/cargo-bins/cargo-binstall/main/install-from-binstall-release.sh | bash
	cargo binstall -y cargo-nextest bacon sccache cargo-deny
