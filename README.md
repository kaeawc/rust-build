# rust-build

A Rust rewrite of [golang-build](https://github.com/kaeawc/golang-build): the same server, client
tooling and building blocks, plus TLS everywhere, HTTP/2, a TLS tunnel, and a
[Rune](https://github.com/anomalyco/rune) desktop app. The whole thing is set up for a very fast
edit → check → test loop, locally and in CI.

## Layout

| Path | What |
| --- | --- |
| `crates/rb-core` | Dependency-light building blocks: `Clock` (+ `Fake`), id generators, PCG random, retry with backoff + jitter, circuit breaker, token-bucket rate limiter, sharded TTL kv store, sync/async event bus, cursor pagination, latency stats. |
| `crates/rb-tokens` | HS256 JWT-compatible tokens on `ring` (alg pinned, exp/nbf with leeway, clock-injected). |
| `crates/rb-tls` | rustls configs on the `ring` provider: server (optional mTLS), client (webpki roots / custom CA / insecure), self-signed dev certs. |
| `crates/rb-server` | axum app + hyper-util serve loop: HTTP/1.1 and HTTP/2 (ALPN under TLS, h2c in plaintext), WebSockets (incl. RFC 8441 over h2), request ids, traffic stats, health/readiness probes, graceful drain. | <!-- strip-line:server -->
| `crates/rb-client` | Pooled HTTP/1.1 + HTTP/2 client whose connector does TCP + rustls itself, WebSocket client (`ws://`/`wss://`), load-generation engine with live snapshots. | <!-- strip-line:client -->
| `crates/rb-tunnel` | stunnel-style TLS tunnel: server terminates TLS → TCP upstream; client accepts TCP → TLS to the server. HTTP/2 multiplexing (one TLS connection, an extended-CONNECT stream per TCP connection) with fallback to 1:1, per-stream targets checked against an allowlist, SNI routing, idle timeouts/keepalives, mTLS in every mode, `rb_tunnel_*` metrics. | <!-- strip-line:tunnel -->
| `crates/rb-web` | Serves the web UI from inside the binary (feature `web`): precompressed `.br`/`.gz`, SHA-256 ETags, immutable hashed assets, SPA fallback, CSP. | <!-- strip-line:web -->
| `web/` | The web UI: TypeScript SPA (bun, Vite 8, React 19, TanStack Router + Query, Tailwind 4, shadcn/ui on Radix). Types come from the Rust DTOs via ts-rs. | <!-- strip-line:web -->
| `apps/rb` | The `rb` CLI: `serve`, `get`, `ws`, `loadgen`, `tunnel server|client`, `cert`, `token issue|verify`, `env`. | <!-- strip-line:cli -->
| `xtask/` | `cargo xtask strip`: cut the template down to the components a project needs ([below](#start-a-project-from-this-template)). |
| `desktop/` | Rune desktop control panel (its own workspace): health + HTTP version, per-route traffic, 5 s load test, WebSocket ping, embedded server. | <!-- strip-line:desktop -->

## Quick start

<!-- strip-begin:cli -->
```bash
cargo run -p rb -- serve                                  # http://127.0.0.1:8080 (h1 + h2c)
cargo run -p rb -- serve --addr 127.0.0.1:8443 --self-signed   # https, h2 via ALPN
cargo run -p rb -- get -k -i https://127.0.0.1:8443/api/info    # → HTTP/2.0
cargo run -p rb -- ws -k wss://127.0.0.1:8443/ws hello
cargo run -p rb -- loadgen -c 32 -d 10s http://127.0.0.1:8080/healthz
cargo run -p rb -- cert --out certs                       # cert.pem + key.pem for localhost
```
<!-- strip-end:cli -->

<!-- strip-begin:cli,tunnel -->
```bash
cargo run -p rb -- tunnel server --listen :9443 --upstream 127.0.0.1:8080 --cert certs/cert.pem --key certs/key.pem
cargo run -p rb -- tunnel client --listen 127.0.0.1:9000 --remote 127.0.0.1:9443 --ca certs/cert.pem
```
<!-- strip-end:cli,tunnel -->

<!-- strip-begin:desktop -->
```bash
cd desktop && cargo run                                   # desktop app (starts an embedded server)
cd desktop && cargo run -- --snap panel.png --scene demo  # render it headless
```
<!-- strip-end:desktop -->

<!-- strip-begin:tunnel -->
### Tunnel

Each client connection is one TLS connection (raw mode) unless the client names a `--target`.
Then one TLS + HTTP/2 connection carries every forwarded connection as its own stream (RFC 8441
extended CONNECT, `:protocol rb-tunnel`, path `/tcp/{host}/{port}`). The server dials a target only
if `--upstream`, the SNI route's upstream or an `--allow` rule permits it. CIDR rules are checked
against the resolved addresses. A client whose server can't multiplex falls back to raw mode, and
raw clients work against multiplexing servers.

```bash
# Server: default upstream, extra allowed targets, a second service by SNI with its own cert.
rb tunnel server --listen :9443 --cert certs/cert.pem --key certs/key.pem \
  --upstream 127.0.0.1:8080 --allow 10.0.0.0/8:5432 --allow cache.internal:6379-6380 \
  --route admin.example=127.0.0.1:9090,cert=admin.pem,key=admin-key.pem \
  --idle-timeout 10m --keepalive 30s --metrics-addr 127.0.0.1:9100
# Client: several local ports over one multiplexed connection.
rb tunnel client --remote tunnel.example:9443 --ca certs/cert.pem \
  --listen 127.0.0.1:5432 --target 10.0.0.5:5432 --forward 127.0.0.1:6379=cache.internal:6379
```

Add `--client-ca ca.pem` on the server and `--client-cert/--client-key` on the client for mTLS.
It applies to every mode and route. `--metrics-addr` serves `rb_tunnel_connections`,
`_connections_active`, `_streams`, `_denied`, `_failures`, `_idle_closed` and `_bytes`.
The server also accepts a classic HTTP/2 CONNECT whose authority is the target.
<!-- strip-end:tunnel -->

<!-- strip-begin:web -->
### Web UI

`web/` is a React SPA (dashboard, users, tokens, admin, WebSocket console) that `rb serve`
embeds when built with `--features web` (included in `full`). It needs [bun](https://bun.sh)
1.4.5. Nothing else in the build does.

```bash
make serve-web    # bun build → web/dist, then rb serve --features web on :8080
make serve        # dev loop, terminal 1: rb on :8080
make web-dev      # dev loop, terminal 2: Vite on :5173 (HMR), proxying /api, /healthz, /readyz, /ws
make web-test     # lint (+ type-aware), typecheck, bun:test with the coverage gate, knip, build
make web-e2e      # Playwright + axe against the real binary
make types        # regenerate web/src/api/gen from the Rust DTOs (CI fails on drift)
```

- **Caching:** hashed `/assets/*` are `immutable`. `index.html` is `no-cache`, so a redeploy
  shows on the next navigation.
- **Status codes:** a missing asset is a 404, never HTML, and unknown `/api/*` paths keep the
  JSON 404 envelope.
- **CSP:** HTML is served with `default-src 'self'`. `style-src` allows `'unsafe-inline'`,
  because Radix's scroll lock injects a `<style>` when a dialog opens. The e2e suite proves it
  and fails if Radix stops needing it.
- **Removing the UI:** `cargo xtask strip --keep <everything but web>` (see
  [below](#start-a-project-from-this-template)). The `ts` features and
  `cfg_attr(feature = "ts", …)` lines it leaves are inert; `rg 'feature = "ts"'` finds them.
<!-- strip-end:web -->

<!-- strip-begin:server -->
### API

| Route | |
| --- | --- |
| `GET /healthz` | liveness (store ping cached 5 s), `cache-control: no-store` |
| `GET /readyz` | readiness: all probes; 503 once shutdown starts so load balancers drain |
| `GET /api/info` | negotiated HTTP version, peer address, uptime |
| `GET /api/users?pageSize=&cursor=` | cursor-paginated, cached 30 s (`x-cache: hit|miss`) |
| `POST /api/users` | `{"name": ...}`; invalidates the cache |
| `POST /api/token`, `GET /api/me` | issue / verify HS256 bearer tokens |
| `GET /api/admin/traffic` | per-route counts and latency, keyed by matched route |
| `GET /api/admin/healthchecks` | probe results with latency |
| `/ws` | WebSocket echo (HTTP/1.1 upgrade or HTTP/2 extended CONNECT) |

Errors use one envelope: `{"error": {"code": "...", "message": "..."}}`.
<!-- strip-end:server -->

## Start a project from this template

`cargo xtask strip` deletes the components a project doesn't need, and everything that refers to
them: workspace members and dependencies, crate features, `rb` subcommands, tests, CI jobs and
workflows, `deny.toml` entries, the Dockerfile, Makefile and bacon targets, scripts and these docs.
Run it on a clean checkout, then review and commit the result (with the refreshed `Cargo.lock`).

```bash
cargo xtask strip --list                          # components, what each needs, presets
cargo xtask strip --preset cli-only --dry-run     # what would be removed and edited
cargo xtask strip --keep cli,client,server,web    # keep exactly these
```

| Component | Needs | What |
| --- | --- | --- |
| `cli` | `client` | `apps/rb`: the `rb` binary, which also hosts `rb serve`, `rb tunnel`, `rb migrate`, `rb jobs` |
| `client` | | `rb-client` |
| `server` | | `rb-server`, `rb serve`/`env`/`devup`, the e2e suite, the Docker image |
| `tunnel` | `server` | `rb-tunnel`, `rb tunnel` |
| `db` | `server` | `rb-db`, `sql/`, features `postgres`/`valkey`, `rb migrate` |
| `jobs` | `db`, `server` | `rb-jobs`, `rb jobs`, `rb serve --jobs` |
| `telemetry` | | OpenTelemetry export (feature `otel`); logs and Prometheus metrics stay |
| `web` | `server`, `cli` | `web/`, `rb-web`, feature `web`, the Web workflow |
| `desktop` | `server`, `client` | `desktop/`, the Desktop workflow |

`rb-core`, `rb-tls`, `rb-tokens`, `rb-telemetry` and the xtask are always kept. Presets:
`desktop-only` (desktop, server, client), `cli-only` (cli, client) and `server-only` (everything
but desktop and tunnel). An invalid combination is refused with what's missing, a second run with
the same `--keep` changes nothing, and a later run can drop more.
<!-- strip-begin:any -->
CI strips a copy to each preset and runs fmt, clippy (with and without `--all-features`), the
tests and `cargo deny` on it.
<!-- strip-end:any -->

Whole directories and files are listed per component in `xtask/src/strip.rs`. Everything else is
marked in place, in the file's own comment syntax: `strip-begin`/`strip-end` around a block,
`strip-line` at the end of a single line, and `strip-alt` for the line that replaces one when a
component goes (each followed by `:` and the component names, comma-separated; any of them being
dropped applies the marker; `any` applies once anything is dropped). The xtask's tests reject
unknown names and unbalanced blocks.

## The fast loop

```bash
cargo c        # alias: check --all-targets — no codegen, no link
cargo t        # alias: nextest run
cargo lint     # alias: clippy --all-targets -D warnings
bacon          # re-check on save (t: tests, c: clippy, d: desktop)
make ci        # fmt + lint + test, like CI
make tools     # cargo-binstall → nextest, bacon, sccache (prebuilt, seconds)
```

What makes it fast, and why:

<!-- strip-begin:desktop -->
- **Desktop is its own workspace.** Rune is a ~170 MB git dependency with a GPU stack. Excluding
  `desktop/` means root `cargo check`/`test` never fetch it, resolve it, or feature-unify the
  shared crates against it.
<!-- strip-end:desktop -->
- **One feature set per dependency.** Every crate inherits deps from `[workspace.dependencies]`,
  so `cargo test -p rb-core` followed by a full build doesn't rebuild shared deps with different
  features.
- **`ring` everywhere, no aws-lc.** rustls, tokio-rustls and rcgen run on `ring` (default
  features off), so there's no `aws-lc-sys` CMake build in the graph. The HTTP client's connector
  does TCP + rustls itself instead of pulling in reqwest + hyper-rustls + a platform verifier.
- **One version per crate.** `deny.toml` bans duplicate crate versions (each duplicate compiles a
  crate and its subtree twice), aws-lc and OpenSSL; the CI `deny` job enforces it. Versions of
  crates a framework also uses track the framework: `tokio-tungstenite` stays on the version axum
  uses and moves when axum does.
- **Minimal features.** axum, hyper, hyper-util, tokio, tower-http, clap: default features off,
  only what's used switched on.
- **Profiles.** `dev`: `line-tables-only` debuginfo for our crates, none for deps (smaller
  objects, faster links). `ring`/`rustls` are optimized even in dev so TLS tests stay fast.
  `release` keeps incremental + 16 codegen units for quick optimized builds; `dist` (thin LTO,
  1 CGU) is only for shipping. `ci` drops debuginfo and incremental entirely.
- **Linkers.** macOS's ld-prime and Linux x86_64's default rust-lld are already fast; Windows
  MSVC is pointed at rust-lld in `.cargo/config.toml`.
- **Tests.** Doctests are off (each compiles and links its own binary); integration tests live in
  a single `tests/e2e.rs` binary; nextest runs test binaries in parallel. Time is injected via
  `Clock`, retries via `Sleeper`, so unit tests never sleep.
- **sccache (optional).** With `make tools`, `export RUSTC_WRAPPER=sccache` shares compiled deps
  across git worktrees and clones.

CI (`.github/workflows/ci.yml`):

- `fmt` (no compile, no cache), `lint` (clippy, check-mode cache), `test` (nextest, JUnit)
- `strip`: each preset, on a copy of the repository <!-- strip-line:any -->
- `build`: release `rb` artifact <!-- strip-line:cli -->

Each job has its own [rust-cache](https://github.com/Swatinem/rust-cache) key saved only from
`main`, `--locked`, `CARGO_INCREMENTAL=0`, debuginfo-free `ci` profile, prebuilt tools via
`taiki-e/install-action`, and superseded runs cancelled.
<!-- strip-begin:desktop -->
The desktop workflow builds nightly on macOS, Linux and Windows, and only when something it depends
on changed since the last successful nightly (or on demand).
<!-- strip-end:desktop -->

## Mapping from golang-build

| golang-build | rust-build |
| --- | --- |
| `cmd/server` (gorilla/mux) | `rb serve` / `rb-server` (axum + hyper-util) |
| `internal/handlers`, `internal/middleware`, `internal/httpmw` | `rb-server` routes + tower layers (request id, trace, catch-panic, timeout, gzip, secure headers, traffic) |
| `internal/httpserver`, `internal/shutdown` | `rb_server::serve` + `shutdown_signal` (graceful drain, readiness flip) |
| `internal/healthcheck` | `rb_server::Probe`, parallel with per-probe timeout |
| `cmd/loadgen` | `rb loadgen` / `rb_client::loadgen`, and the desktop app's load card |
| `cmd/onboard --preset --yes` | `rb env --preset` |
| `cmd/admin` TUI | desktop app (traffic, health, embedded server) |
| `internal/clock`, `idgen`, `random`, `retry`, `circuitbreaker`, `ratelimit`, `kv`, `eventbus`, `paginator`, `tokens` | `rb-core` modules, `rb-tokens` |
| — | `rb-tls`, `rb-tunnel`, HTTP/2, `wss://`, mTLS |

Not ported (yet): Postgres/Valkey backends, migrations, River jobs, the web SPA. The server's
`UserStore` trait is the seam for a real database.

<!-- strip-begin:cli -->
## Releases

Pushing a `vX.Y.Z` tag runs `.github/workflows/release.yml`. The design is in
`docs/research/release-pipeline.md`.

```bash
make release VERSION=0.2.0        # scripts/release/bump.sh: bump both versions, run checks, commit, tag
git push --atomic origin main v0.2.0
```

- **Gates:** the tag must match `workspace.package.version` and `desktop/Cargo.toml`, the commit
  must be on `main`, and the CI workflow must have passed on that SHA (it waits up to 20 minutes).
  A `-` suffix (`v0.2.0-rc.1`) makes a prerelease: no `latest`, no Homebrew.
- **CLI:** `rb` is built for 7 targets on native runners, with no caches and with
  `--locked --profile dist --features full` (web UI included):
  - Linux gnu and musl, x86_64 and aarch64
  - macOS aarch64 and x86_64
  - Windows MSVC (static CRT)

  Each target ships an archive `rb-<ver>-<target>.tar.gz|zip` and a CycloneDX SBOM.
- **Desktop app:** a macOS `.app` (ad-hoc signed), a Linux tar.gz and a Windows zip. <!-- strip-line:desktop -->
- **Checks before publishing:** one sorted `SHA256SUMS`. Each archive is smoke-tested on a clean
  runner of its own OS/arch (musl inside Alpine). The image is smoke-tested per arch.
- **Publishing:** a draft release is uploaded, gets an `actions/attest` provenance attestation
  over `SHA256SUMS`, is verified with `gh attestation verify`, and is then published. After that:
  SBOM attestations, the multi-arch `ghcr.io/kaeawc/rust-build` image (BuildKit provenance + SBOM
  and an attestation), and `Formula/rust-build.rb` in `kaeawc/homebrew-tap`.
- **Dry runs:** "Run workflow" (`workflow_dispatch`), and any PR touching `release.yml`,
  `scripts/release/` or `ci/Dockerfile`, run everything up to publishing. Nothing is pushed, and
  the artifacts are kept for 14 days.

**One-time setup before the first tag:**

1. Settings → Environments → New environment `release`. Add a deployment branch/tag rule: tags
   `v*`. Optionally add yourself as a required reviewer for a last check before anything goes
   public.
2. In that environment, add the secret **`HOMEBREW_TAP_TOKEN`**: a fine-grained personal access
   token for `kaeawc/homebrew-tap` with **Contents: Read and write**. It is the only secret.
   GHCR, the release and the attestations use the workflow's `GITHUB_TOKEN`. Without the secret,
   only the `homebrew` job fails; the release itself still publishes.
3. Optional repository variables: `RELEASE_DESKTOP=false` skips the desktop app,
   `HOMEBREW_TAP=false` skips the tap.
4. After the first publish, make the GHCR package public (Package settings → Change visibility).
   Then update the tap's `formula-audit.yml`, which only audits `auto-mobile` today.
<!-- strip-end:cli -->

## Repository security

- Only collaborators can open issues and pull requests (interaction limit; GitHub caps it at six
  months, so it needs renewing — currently until 2027-05-21).
- `main` can't be deleted, force-pushed, or given merge commits. Pull requests need CI (`fmt`,
  `lint`, `deny`, `test`, `build`) green and squash-merge; repository admins may push directly. Tags are
  immutable.
- Actions: only GitHub-owned actions plus `Swatinem/rust-cache` and `taiki-e/install-action`,
  all pinned to commit SHAs (Dependabot updates the pins); the workflow token is read-only;
  checkout doesn't persist credentials; outside contributors' workflow runs need approval.
- Secret scanning with push protection, Dependabot alerts and security updates, private
  vulnerability reporting ([SECURITY.md](SECURITY.md)).
