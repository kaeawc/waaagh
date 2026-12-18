// What mek (tinkworks/mek) checks on a pull request to tinkworks/waaagh, beside .github/workflows/ci.yml.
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
    "*.md",
    ".bazel*",
    ".editorconfig",
    ".github/**/*.md",
    ".github/dependabot.yml",
    ".simplecov",
    "LICENSE*",
    "_typos.toml",
    "bazel/**",
    "docs/**",
    "mek/**",
    "scripts/template/**",
  ],
  check: {
    rust: {
      paths: [
        "**/Cargo.toml",
        ".cargo/**",
        ".config/**",
        ".dockerignore",
        ".gitattributes",
        ".githooks/**",
        ".github/actions/**",
        ".github/workflows/*.yml",
        ".gitignore",
        ".template.toml",
        "AGENTS.md",
        "BUILD.bazel",
        "CONTRIBUTING.md",
        "Cargo.lock",
        "MODULE.bazel",
        "Makefile",
        "README.md",
        "apps/**",
        "bacon.toml",
        "ci/**",
        "clippy.toml",
        "crates/**",
        "deny.toml",
        "docker-compose.yml",
        "docs/hosting.md",
        "fly.toml",
        "repo-rules.toml",
        "rust-toolchain.toml",
        "rustfmt.toml",
        "scripts/*",
        "scripts/ci/**",
        "testdata/**",
      ],
    },
  },
});

await Promise.all([
  // Compiles nothing.
  repoRules(),
  lockRules({ when: rust }),
]);
