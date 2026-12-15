#!/usr/bin/env bash
# workspace-cache.sh on a scratch repository with a fake `cargo metadata`: pack takes the members'
# artifacts only, in every profile directory, with sub-second mtimes; unpack dates unchanged files
# old and leaves changed, edited and new ones at the checkout's time, and extracts nothing when a
# manifest, the lockfile, .cargo/ or the toolchain changed. Then the same on a real build with the
# pinned toolchain (#273: cargo 1.100 moved every unit to build/<package>/<hash>/, and pack found
# nothing): a toolchain bump runs it on its pull request, where the cache steps themselves don't.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/cargo" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == metadata ]] || exit 1
echo '{"packages":[{"name":"demo-core","targets":[{"name":"demo_core"}]},{"name":"demo","targets":[{"name":"demo"},{"name":"e2e"}]}]}'
EOF
chmod +x "$tmp/bin/cargo"
host_path=$PATH
export PATH="$tmp/bin:$PATH"
unset CARGO_TARGET_DIR
fail() { echo "FAIL: $*" >&2; exit 1; }
ws() { "$here/workspace-cache.sh" "$@"; }
h=0123456789abcdef
mtime() { stat -c %Y "$1"; }

repo=$tmp/repo
mkdir -p "$repo/src" "$repo/.cargo"
cd "$repo"
git init -q
git config user.email t@example.com
git config user.name t
echo a >src/a.rs
echo b >src/b.rs
echo c >src/c.rs
echo '[package]' >Cargo.toml
echo '[build]' >.cargo/config.toml
echo /target >.gitignore
git add -A
git commit -qm one

# A unit as cargo 1.100 lays it out: <profile>/build/<package>/<hash>/{fingerprint,out}.
unit() { mkdir -p "$1/build/$2/$3/fingerprint" "$1/build/$2/$3/out"; touch "$1/build/$2/$3/fingerprint/$4"; }
# Members' units in target/ci and target/<triple>/ci; a dependency's next to them, and one whose
# name only starts like a member's.
g=fedcba9876543210
for p in target/ci target/x86_64-pc-windows-msvc/ci; do
  unit "$p" demo-core "$h" lib-demo_core
  unit "$p" demo "$h" bin-demo
  unit "$p" demo "$g" test-integration-test-e2e
  unit "$p" rand "$h" lib-rand
  unit "$p" demo-corex "$h" lib-demo_corex
  touch "$p/build/demo-core/$h/out/libdemo_core-$h.rlib" "$p/build/demo/$g/out/e2e-$g" "$p/build/rand/$h/out/librand-$h.rlib"
done
touch -d '2026-01-02 03:04:05.678' "target/ci/build/demo-core/$h/out/libdemo_core-$h.rlib"

# pack: members only, both profile directories; no artifacts at all fails.
ws pack "$tmp/entry" >/dev/null || fail "pack"
list=$(tar -tf "$tmp/entry/ws.tar")
for f in ci/build/demo-core/$h/out/libdemo_core-$h.rlib ci/build/demo-core/$h/fingerprint/lib-demo_core \
  ci/build/demo/$h/fingerprint/bin-demo ci/build/demo/$g/out/e2e-$g x86_64-pc-windows-msvc/ci/build/demo/$g/out/e2e-$g; do
  grep -qxF "./$f" <<<"$list" || fail "pack left out $f"
done
grep -qE 'rand|demo-corex' <<<"$list" && fail "pack took a dependency's artifacts: $list"
[[ -s "$tmp/entry/files" ]] || fail "pack wrote no file list"
empty=$tmp/empty
mkdir -p "$empty/target"
(cd "$empty" && git init -q && ! "$here/workspace-cache.sh" pack "$tmp/none" 2>/dev/null) || fail "pack with no artifacts passed"

# unpack with no entry: nothing to do, exit 0.
grep -q 'no entry' <<<"$(ws unpack "$tmp/none")" || fail "unpack without an entry"

# A later checkout: b.rs changed and committed, c.rs edited in the worktree, d.rs new. Every file
# has the checkout's time, and the artifacts are gone (the dependencies' entry doesn't keep them).
echo b2 >src/b.rs
echo d >src/d.rs
git add -A
git commit -qm two
echo c2 >src/c.rs
rm -rf target
git ls-files -z | xargs -0 touch
out=$(ws unpack "$tmp/entry") || fail "unpack: $out"
[[ -f "target/ci/build/demo-core/$h/out/libdemo_core-$h.rlib" ]] || fail "unpack extracted nothing"
[[ $(stat -c %y "target/ci/build/demo-core/$h/out/libdemo_core-$h.rlib") == *05.678* ]] || fail "sub-second mtime lost"
[[ $(mtime src/a.rs) -eq 946684800 && $(mtime Cargo.toml) -eq 946684800 ]] || fail "unchanged files not dated old"
for f in src/b.rs src/c.rs src/d.rs; do
  [[ $(mtime "$f") -gt 946684800 ]] || fail "$f was dated old though it changed"
done

# A manifest, the lockfile, .cargo/ or the toolchain changed: nothing extracted, nothing dated.
# Each on its own, from commit two.
two=$(git rev-parse HEAD)
for f in Cargo.toml crates/x/Cargo.toml Cargo.lock .cargo/config.toml rust-toolchain.toml; do
  git checkout -q -f --detach "$two"
  mkdir -p "$(dirname "$f")"
  echo changed >>"$f"
  git add -A
  git commit -qm "change $f"
  rm -rf target
  git ls-files -z | xargs -0 touch
  out=$(ws unpack "$tmp/entry") || fail "unpack after $f: $out"
  grep -q 'builds in full' <<<"$out" || fail "no fallback after $f changed: $out"
  [[ ! -e target ]] || fail "extracted after $f changed"
  [[ $(mtime src/a.rs) -gt 946684800 ]] || fail "dated files after $f changed"
done

# trim: the dependencies' artifacts stay, in both profile directories. The members', what is in a
# profile directory beside them, and what tests, docs and tools wrote go, a symlink out of target/ too.
rm -rf target
for p in target/ci target/x86_64-pc-windows-msvc/ci; do
  unit "$p" demo "$h" bin-demo
  unit "$p" rand "$h" lib-rand
  mkdir -p "$p/examples" "$p/incremental/demo-1"
  touch "$p/build/rand/$h/out/gen.rs" "$p/build/demo/$h/out/demo-$h" "$p/demo" "$p/.cargo-lock"
done
mkdir -p target/tmp target/doc/demo target/nextest/ci
ln -s / target/tmp/out
touch target/CACHEDIR.TAG target/.rustc_info.json target/nextest/ci/junit.xml
ws trim >/dev/null || fail "trim"
left=$(find target -mindepth 1 ! -type d | LC_ALL=C sort)
want=$(LC_ALL=C sort <<EOF
target/.rustc_info.json
target/CACHEDIR.TAG
$(for p in target/ci target/x86_64-pc-windows-msvc/ci; do
  printf '%s\n' "$p/build/rand/$h/fingerprint/lib-rand" "$p/build/rand/$h/out/gen.rs"
done)
EOF
)
[[ "$left" == "$want" ]] || fail "trim left: $left"
[[ ! -e target/doc && ! -e target/nextest && ! -e target/ci/examples && ! -e target/ci/build/demo ]] \
  || fail "trim left a directory"
(PATH=$tmp/broken:$PATH; mkdir -p "$tmp/broken"; printf '#!/bin/sh\nexit 1\n' >"$tmp/broken/cargo"; chmod +x "$tmp/broken/cargo"
  ! ws trim >/dev/null 2>&1) || fail "trim passed though cargo metadata failed"
rm -rf target
ws trim || fail "trim without a target/"
ws trim x 2>/dev/null && fail "trim took a directory"

ws bogus x 2>/dev/null && fail "bad mode accepted"

# The real layout: a workspace of two members built by the pinned toolchain, with a path
# dependency outside it. CI's `static` job has the toolchain; elsewhere a missing cargo skips this.
PATH=$host_path
if ! command -v cargo >/dev/null; then
  [[ -z "${CI:-}" ]] || fail "no cargo: the real-layout check needs the pinned toolchain"
  echo "workspace-cache.test.sh: real layout skipped (no cargo)"
  echo "workspace-cache.test.sh: ok"
  exit 0
fi
real=$tmp/real
mkdir -p "$real/dep/src" "$real/ws/core/src" "$real/ws/app/src" "$real/ws/app/tests"
cp "$here/../../rust-toolchain.toml" "$real/ws/"
printf '[package]\nname = "dep"\nversion = "0.1.0"\nedition = "2024"\n' >"$real/dep/Cargo.toml"
echo 'pub fn d() -> u8 { 1 }' >"$real/dep/src/lib.rs"
printf '[workspace]\nmembers = ["app", "core"]\nresolver = "3"\n' >"$real/ws/Cargo.toml"
printf '[package]\nname = "demo-core"\nversion = "0.1.0"\nedition = "2024"\n[dependencies]\ndep = { path = "../../dep" }\n' \
  >"$real/ws/core/Cargo.toml"
echo 'pub fn c() -> u8 { dep::d() + 1 }' >"$real/ws/core/src/lib.rs"
printf '[package]\nname = "demo-app"\nversion = "0.1.0"\nedition = "2024"\n[dependencies]\ndemo-core = { path = "../core" }\n' \
  >"$real/ws/app/Cargo.toml"
echo 'fn main() { println!("{}", demo_core::c()); }' >"$real/ws/app/src/main.rs"
echo '#[test] fn t() { assert_eq!(demo_core::c(), 2); }' >"$real/ws/app/tests/e2e.rs"
cd "$real/ws"
echo /target >.gitignore
git init -q
git config user.email t@example.com
git config user.name t
cargo generate-lockfile --offline -q
git add -A
git commit -qm one
# build: what cargo compiled, one package name per line.
build() { CARGO_TERM_COLOR=never cargo test --offline --no-run 2>&1 | sed -n 's/^ *Compiling \([^ ]*\) .*/\1/p' | sort -u; }
fresh() { ws trim >/dev/null && git ls-files -z | xargs -0 touch; }
[[ "$(build)" == $'demo-app\ndemo-core\ndep' ]] || fail "real: first build"
ws pack "$tmp/real-entry" >/dev/null || fail "real: pack found nothing in cargo's layout: $(find target -maxdepth 4)"
list=$(tar -tf "$tmp/real-entry/ws.tar")
grep -qE '/build/demo-core/[0-9a-f]{16}/fingerprint/' <<<"$list" || fail "real: no demo-core unit packed"
grep -qE '/build/demo-app/[0-9a-f]{16}/out/' <<<"$list" || fail "real: no demo-app unit packed"
grep -q '/build/dep/' <<<"$list" && fail "real: packed the dependency"
fresh
compgen -G "target/debug/build/dep/*/fingerprint" >/dev/null || fail "real: trim took the dependency"
[[ ! -e target/debug/build/demo-core && ! -e target/debug/build/demo-app ]] || fail "real: trim left a member"
# Without the entry the members rebuild; with it, nothing does; after an edit, only what it feeds.
[[ "$(build)" == $'demo-app\ndemo-core' ]] || fail "real: rebuild without the entry"
fresh
ws unpack "$tmp/real-entry" >/dev/null || fail "real: unpack"
got=$(build)
[[ -z "$got" ]] || fail "real: unpack of an unchanged checkout rebuilt: $got"
fresh
echo '// edited' >>app/src/main.rs
ws unpack "$tmp/real-entry" >/dev/null || fail "real: unpack after an edit"
got=$(build)
[[ "$got" == demo-app ]] || fail "real: an edit in demo-app rebuilt: ${got:-nothing}"
git checkout -q -- app/src/main.rs
fresh
echo '// edited' >>core/src/lib.rs
ws unpack "$tmp/real-entry" >/dev/null || fail "real: unpack after an edit"
got=$(build)
[[ "$got" == $'demo-app\ndemo-core' ]] || fail "real: an edit in demo-core rebuilt: ${got:-nothing}"
echo "workspace-cache.test.sh: ok"
