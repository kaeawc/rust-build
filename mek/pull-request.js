// What mek (tinkworks/mek) checks on a pull request to tinkworks/rust-build, beside .github/workflows/ci.yml.
// Shadow only: mek posts these checks and nothing requires them; ci.yml's checks stay the required
// ones until mek can run the jobs that need a machine (tinkworks/mek#49, #50).
//
// mek runs this file as it is on the default branch, on the files as they would be after the merge.
// Only the functions that need no machine are here. They read the repository through GitHub's API:
// nothing builds and no script runs.
//
// `plan`'s config is ci-verdict.toml's `nothing` and `[check.rust]` `paths`, copied; keep them equal.
const { rust } = await plan({
  nothing: [
    ".bazel*", // strip:bazel
    ".claude/**",
    ".editorconfig",
    ".github/*.md",
    ".github/CODEOWNERS",
    ".github/ISSUE_TEMPLATE/**",
    ".github/dependabot.yml",
    ".github/home-repository",
    ".github/labels.tsv",
    ".github/workflows/**",
    ".shellcheckrc",
    "CHANGELOG.md",
    "CLAUDE.md",
    "LICENSE*",
    "Makefile",
    "SECURITY.md",
    "_typos.toml",
    "bacon.toml",
    "bazel/**", // strip:bazel
    "changelog.d/**",
    "ci/Dockerfile",
    "ci/vm/**",
    "docs/**",
    "fuzz/**", // strip:fuzz
    "mek/**",
    "scripts/**",
    "web/**", // strip:web
  ],
  check: {
    rust: {
      paths: [
        "**/Cargo.toml",
        "*.rs",
        ".cargo/**",
        ".config/nextest.toml",
        ".devcontainer/**",
        ".dockerignore",
        ".gitattributes",
        ".github/actions/**",
        ".github/workflows/ci.yml",
        ".github/workflows/release.yml",
        ".gitignore",
        "AGENTS.md",
        "BUILD.bazel", // strip:bazel
        "CONTRIBUTING.md",
        "Cargo.lock",
        "Cargo.toml",
        "MODULE.bazel", // strip:bazel
        "README.md",
        "apps/**",
        "ci-verdict.toml",
        "ci/attest-signers.txt",
        "ci/paths.txt",
        "ci/runtime-reads.txt",
        "ci/tools.sha256",
        "ci/tools.txt",
        "clippy.toml",
        "crates/**",
        "deny.toml",
        "desktop/**", // strip:desktop
        "docker-compose.yml",
        "docs/benchmarks.md",
        "rust-toolchain.toml",
        "rustfmt.toml",
        "scripts/ci/actionlint.sh",
        "scripts/ci/ci-setup.sh",
        "scripts/ci/flaky.sh",
        "scripts/ci/pinned-binary.sh",
        "scripts/ci/release-filter.sh",
        "scripts/ci/stale-base.py",
        "scripts/ci/tools.sh",
        "scripts/ci/verdict.sh",
        "scripts/ci/vm-tools.sh",
        "scripts/cloud-env-setup.sh",
        "scripts/cross-clippy.sh",
        "scripts/leak-check.sh",
        "scripts/release/**",
        "scripts/stub-cc.sh",
        "scripts/verify.sh",
        "sql/**",
        "tools/**",
      ],
    },
  },
});

await Promise.all([
  // Compiles nothing.
  repoRules(),
  lockRules({ when: rust }),
]);
