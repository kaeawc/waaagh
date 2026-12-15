//! Which CI jobs a change to a path needs: the rules of `ci-verdict.toml`, which CI's jobs plan
//! from (`scripts/ci/changes.sh`, through `scripts/ci/verdict.sh`), read here with ci-verdict as a
//! library. One file holds them, so CI and this crate can't disagree.
//!
//! Kani is the exception: no CI job runs it (docs/verification.md), so the config has no check for
//! it, and a crate's Kani harnesses are found from its sources here.

use ci_verdict::Config;
use std::path::Path;
use std::sync::LazyLock;

/// The repository's `ci-verdict.toml`, as CI reads it.
pub const CONFIG: &str = include_str!("../ci-verdict.toml");

static RULES: LazyLock<Result<Config, String>> = LazyLock::new(|| Config::parse(CONFIG).map_err(|e| e.to_string()));

/// What CI plans for a change of `paths`, Kani aside. In doubt, as in ci-verdict, everything runs:
/// for a path no rule covers, for an empty change, and if the config can't be read.
pub fn plan(paths: &[String]) -> Outcome {
    let Ok(config) = &*RULES else { return Outcome::everything(Vec::new()) };
    let plan = config.plan(paths);
    let runs = |name: &str| plan.checks.get(name).is_none_or(|c| c.run);
    Outcome { rust: runs("rust"), scripts: runs("scripts"), tla: runs("tla"), loom: runs("loom"), kani: Vec::new() }
}

/// Whether a pattern of `ci-verdict.toml` covers `path`. CI runs every check for a change to a
/// file without one.
pub fn has_rule(path: &str) -> bool {
    RULES.as_ref().is_ok_and(|config| config.covers(path))
}

/// Whether a change to `path` can skip the Rust jobs. When unsure, a path is Rust. Every
/// Cargo.toml is: e2e's license test reads them all, a separate workspace's too.
pub fn not_rust(path: &str) -> bool {
    !plan(&[path.to_owned()]).rust
}

/// Whether a change to `path` runs the plugin's suites (test.yml's `scripts`).
pub fn scripts(path: &str) -> bool {
    plan(&[path.to_owned()]).scripts
}

/// A formal check a path change reruns (docs/verification.md).
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Formal {
    Tla,
    Loom,
    /// The Kani harnesses of this crate.
    Kani(String),
}

/// Whether `line` holds a `cfg(` whose rest names `word` as a whole word (grep `cfg\(.*\bword\b`).
fn cfg_names(line: &str, word: &str) -> bool {
    let Some(at) = line.find("cfg(") else { return false };
    let rest = &line[at + "cfg(".len()..];
    let is_word = |c: char| c.is_ascii_alphanumeric() || c == '_';
    rest.match_indices(word).any(|(i, _)| {
        let before = rest[..i].chars().next_back().is_none_or(|c| !is_word(c));
        let after = rest[i + word.len()..].chars().next().is_none_or(|c| !is_word(c));
        before && after
    })
}

fn file_has(path: &Path, word: &str) -> bool {
    std::fs::read(path).is_ok_and(|b| String::from_utf8_lossy(&b).lines().any(|l| cfg_names(l, word)))
}

/// Whether any file under `dir` (recursively) has a Kani `cfg`.
fn dir_has_kani(dir: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else { return false };
    entries.flatten().any(|e| {
        let path = e.path();
        if path.is_dir() { dir_has_kani(&path) } else { file_has(&path, "kani") }
    })
}

/// Every crate with Kani harnesses (`crates/*` then `apps/*`, sorted): what a change to the tool
/// or its runner must re-check.
pub fn kani_crates(root: &Path) -> Vec<String> {
    let mut out = Vec::new();
    for parent in ["crates", "apps"] {
        let Ok(entries) = std::fs::read_dir(root.join(parent)) else { continue };
        let mut names: Vec<String> = entries.flatten().filter_map(|e| e.file_name().into_string().ok()).collect();
        names.sort();
        for name in names {
            if dir_has_kani(&root.join(parent).join(&name).join("src")) {
                out.push(name);
            }
        }
    }
    out
}

/// The formal checks a change to `path` reruns: TLC and loom as `ci-verdict.toml` says, and the
/// Kani harnesses of its crate, read from the checkout at `root`.
pub fn formal(root: &Path, path: &str) -> Vec<Formal> {
    let planned = plan(&[path.to_owned()]);
    let mut out = Vec::new();
    if planned.tla {
        out.push(Formal::Tla);
    }
    if planned.loom {
        out.push(Formal::Loom);
    }
    if let Some(name) = source_crate(path)
        && let Some((dir, _)) = path.split_once("/src/")
        && dir_has_kani(&root.join(dir).join("src"))
    {
        out.push(Formal::Kani(name.to_owned()));
    }
    out
}

/// The crate name of a path under `crates/<name>/src/` or `apps/<name>/src/`.
fn source_crate(path: &str) -> Option<&str> {
    let rest = path.strip_prefix("crates/").or_else(|| path.strip_prefix("apps/"))?;
    let (name, after) = rest.split_once('/')?;
    (!name.is_empty() && after.starts_with("src/")).then_some(name)
}

/// What a set of changed paths needs.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Outcome {
    pub rust: bool,
    pub scripts: bool,
    pub tla: bool,
    pub loom: bool,
    /// Crates whose Kani harnesses to run, in first-seen order.
    pub kani: Vec<String>,
}

impl Outcome {
    /// Everything but Kani, which `kani` names.
    pub fn everything(kani: Vec<String>) -> Outcome {
        Outcome { rust: true, scripts: true, tla: true, loom: true, kani }
    }

    /// `rust=…`, `scripts=…`, `tla=…`, `loom=…`, `kani=…` lines, as `changes.sh` prints them.
    pub fn render(&self) -> String {
        format!("rust={}\nscripts={}\ntla={}\nloom={}\nkani={}\n", self.rust, self.scripts, self.tla, self.loom, self.kani.join(" "))
    }
}

/// Classifies changed `paths` against the checkout at `root`: what each path needs, together. Empty
/// paths are ignored, and no path needs nothing (CI runs everything for an empty change: [`plan`]).
pub fn classify<'a>(root: &Path, paths: impl IntoIterator<Item = &'a str>) -> Outcome {
    let mut out = Outcome::default();
    for path in paths.into_iter().filter(|p| !p.is_empty()) {
        out.rust |= !not_rust(path);
        out.scripts |= scripts(path);
        for f in formal(root, path) {
            match f {
                Formal::Tla => out.tla = true,
                Formal::Loom => out.loom = true,
                Formal::Kani(name) => {
                    if !out.kani.contains(&name) {
                        out.kani.push(name);
                    }
                }
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root() -> std::path::PathBuf {
        // Run time, not `env!`: see docs/development.md, "Baked paths".
        let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
        Path::new(&dir).join("../..")
    }

    /// One row: the expected `key=value` line, then the changed paths. The rows are
    /// changes.test.sh's, whose rules ci-verdict.toml took over unchanged.
    fn check(want: &str, paths: &[&str]) {
        let got = classify(&root(), paths.iter().copied()).render();
        let key = want.split_once('=').expect("key=value").0;
        let line = got.lines().find(|l| l.starts_with(&format!("{key}="))).expect("a line per key");
        assert_eq!(line, want, "{paths:?}");
    }

    #[test]
    fn the_rows_of_ci_verdict_toml() {
        check("rust=false", &["docs/ci.md"]);
        check("scripts=false", &["docs/ci.md", "NOTES.md", "LICENSE"]);
        check("rust=false", &["NOTES.md", "LICENSE-FSL.md"]);
        check("rust=true", &["CONTRIBUTING.md"]);
        check("rust=true", &["fly.toml"]);
        check("rust=true", &[".github/workflows/deploy.yml"]);
        check("scripts=true", &[".github/workflows/deploy.yml"]);
        check("rust=false", &["skills/orchestrate/SKILL.md", "hooks/hooks.json", "models/README.md", ".mcp.json"]);
        check("rust=true", &["docs/example/Cargo.toml"]);
        check("rust=false", &["_typos.toml", ".editorconfig"]);
        check("rust=false", &[".bazelrc", "bazel/crate.bzl", "docs/bazel.md"]);
        // apps/waaagh/tests/e2e.rs reads it (#765).
        check("rust=true", &[".github/workflows/bazel.yml"]);
        check("rust=false", &["scripts/template/init.py", "scripts/template/update.sh"]);
        check("rust=false", &["dev/test.sh", "actions/app-broker/action.yml", ".claude-plugin/plugin.json"]);
        check("rust=true", &["ci/tools.txt"]);
        check("rust=true", &["docs/hosting.md"]);
        check("rust=true", &["README.md"]);
        check("rust=true", &["AGENTS.md"]);
        check("rust=true", &["crates/waaagh-core/README.md"]);
        check("scripts=false", &["crates/waaagh-core/src/lib.rs", "Cargo.lock"]);
        check("rust=true", &["Cargo.lock"]);
        check("rust=true", &["rust-toolchain.toml"]);
        check("rust=true", &[".cargo/config.toml"]);
        check("rust=true", &[".github/workflows/ci.yml"]);
        check("rust=true", &["scripts/ci/changes.sh"]);
        check("rust=true", &["docs/ci.md", "crates/waaagh-core/src/lib.rs"]);
        check("rust=false", &[]);
        check("scripts=true", &["skills/orchestrate/scripts/gh-read.sh"]);
        check("scripts=true", &["README.md"]);
        check("scripts=true", &["docs/formal-verification.md"]);
        check("scripts=true", &[".claude/settings.json"]);
        check("scripts=true", &[".mcp.json"]);
        check("scripts=true", &[".github/workflows/test.yml"]);
        check("scripts=true", &["testdata/lane-safety/ast-cases.tsv"]);
        check("tla=true", &["docs/verification/JobLease.cfg"]);
        check("tla=true", &["scripts/verify.sh"]);
        check("tla=false", &["docs/ci.md", "crates/waaagh-jobs/src/mem.rs"]);
        check("loom=true", &["crates/waaagh-core/src/quota.rs"]);
        check("loom=true", &["Cargo.lock"]);
        check("loom=false", &["crates/waaagh-core/src/retry.rs", "docs/verification/JobLease.tla"]);
        check("loom=true", &["crates/waaagh-core/Cargo.toml"]);
        check("kani=", &[]);
    }

    /// In doubt everything runs: for a path no rule covers, a change to the rules, or no change.
    #[test]
    fn in_doubt_everything_runs() {
        assert!(RULES.is_ok(), "ci-verdict.toml: {RULES:?}");
        for paths in [&["new/thing.bin"][..], &["ci-verdict.toml"], &["docs/ci.md", "new/thing.bin"], &[]] {
            let paths: Vec<String> = paths.iter().map(|&p| p.to_owned()).collect();
            assert_eq!(plan(&paths), Outcome::everything(Vec::new()), "{paths:?}");
        }
        assert!(!not_rust("new/thing.bin"), "a path without a rule is Rust");
    }

    #[test]
    fn cfg_names_matches_whole_words_after_cfg() {
        const CFG: &str = concat!("cf", "g(");
        assert!(cfg_names(&format!("#[{CFG}kani)]"), "kani"));
        assert!(cfg_names(&format!("#[{CFG}all(test, not(loom)))]"), "loom"));
        assert!(!cfg_names(&format!("#[{CFG}kanine)]"), "kani"));
        assert!(!cfg_names("kani::any(); // no cfg", "kani"));
        assert!(!cfg_names("loom cfg(test)", "loom"));
    }

    /// Whether `line` is an attribute (`#[…]`, `#![…]`) whose `cfg(` or `cfg_attr(` names loom.
    fn loom_attribute(line: &str) -> bool {
        let line = line.trim_start();
        (line.starts_with("#[") || line.starts_with("#!["))
            && (cfg_names(line, "loom") || cfg_names(&line.replace("cfg_attr(", "cfg("), "loom"))
    }

    /// Whether `line` uses loom's API: a `loom::` path or `use loom` in code, not in a comment or a string.
    fn loom_use(line: &str) -> bool {
        let line = line.replace("\\\"", "");
        let code = line.split("//").next().unwrap_or("");
        let mut outside = String::new();
        for (i, part) in code.split('"').enumerate() {
            if i % 2 == 0 {
                outside.push_str(part);
                outside.push(' ');
            }
        }
        outside.contains("loom::")
            || outside.split_whitespace().collect::<Vec<_>>().windows(2).any(|w| w == ["use", "loom"] || w == ["use", "loom;"])
    }

    /// Whether a manifest line opens a `[target.'cfg(loom)'…]` section.
    fn loom_section(line: &str) -> bool {
        let line = line.trim_start();
        line.starts_with("[target.") && cfg_names(line, "loom")
    }

    #[test]
    fn loom_attributes_and_sections_are_told_from_mentions() {
        assert!(loom_attribute("#[cfg(loom)]"));
        assert!(loom_attribute("    #![cfg(all(test, loom))]"));
        assert!(loom_attribute("#[cfg_attr(loom, ignore)]"));
        assert!(!loom_attribute("#[cfg(not_loom)]"));
        assert!(!loom_attribute("// #[cfg(loom)] in a comment"));
        assert!(!loom_attribute("assert!(cfg_names(\"#[cfg(loom)]\", \"loom\"));"));
        assert!(!loom_attribute("let loom = 1; // cfg(test)"));
        assert!(loom_use("    let x = loom::sync::Arc::new(1);"));
        assert!(loom_use("use loom::thread;"));
        assert!(!loom_use("// loom::model(|| {})"));
        assert!(!loom_use("let s = \"loom::model\";"));
        assert!(!loom_use("let bloom = 1;"));
        assert!(loom_section("[target.'cfg(loom)'.dev-dependencies]"));
        assert!(!loom_section("loom = { version = \"0.7\" } # cfg(loom)"));
        assert!(!loom_section("[dev-dependencies]"));
    }

    /// A pull request that adds `cfg(loom)` tests to a new file, or a loom dev-dependency to
    /// another crate, must plan `loom=true`: the list in ci-verdict.toml is kept by hand, and
    /// changes.sh used to find these files from their contents.
    #[test]
    fn every_loom_file_is_covered_by_the_loom_check() {
        let root = root();
        let tracked = crate::git::tracked(&root).expect("git ls-files");
        let found: Vec<&String> = tracked
            .iter()
            .filter(|path| {
                let Ok(bytes) = std::fs::read(root.join(path)) else { return false };
                let text = String::from_utf8_lossy(&bytes);
                if Path::new(path).extension().is_some_and(|e| e == "rs") {
                    text.lines().any(|line| loom_attribute(line) || loom_use(line))
                } else if path.ends_with("Cargo.toml") {
                    text.lines().any(loom_section)
                } else {
                    false
                }
            })
            .collect();
        for expected in ["crates/waaagh-core/src/quota.rs", "crates/waaagh-core/Cargo.toml"] {
            assert!(found.iter().any(|path| path.as_str() == expected), "the detector no longer finds {expected}: {found:?}");
        }
        let uncovered: Vec<&String> = found.into_iter().filter(|path| !plan(&[(*path).clone()]).loom).collect();
        assert!(
            uncovered.is_empty(),
            "these files have loom tests or a loom dependency but a change to them does not plan loom; \
             add each to `[check.loom]` in ci-verdict.toml: {uncovered:?}"
        );
    }

    #[test]
    fn source_crate_is_the_crate_of_a_source_file() {
        assert_eq!(source_crate("crates/waaagh-core/src/lib.rs"), Some("waaagh-core"));
        assert_eq!(source_crate("apps/waaagh/src/cmd/x.rs"), Some("waaagh"));
        assert_eq!(source_crate("crates/waaagh-core/tests/x.rs"), None);
        assert_eq!(source_crate("tools/x/src/main.rs"), None);
    }

    mod props {
        use super::super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// A set of changes needs the Rust jobs exactly when one of its paths does, in any order:
        /// the per-job input sets (`inputs`) rely on it.
        #[test]
        fn rust_of_a_set_is_any_of_its_paths() {
            let part = gens::constant_from(vec![
                "docs/",
                ".github/",
                "crates/x/",
                "",
                "README",
                ".md",
                "LICENSE",
                "a/",
                "bazel/",
                "scripts/template/",
            ]);
            let path = gens::vec(part, 0..=4).map(|parts: Vec<&str>| parts.concat());
            property(gens::vec(path, 0..=5), |_cx, paths: Vec<String>| {
                let root = Path::new("/nonexistent");
                let all = classify(root, paths.iter().map(String::as_str));
                let any = paths.iter().any(|p| !p.is_empty() && !not_rust(p));
                prop_assert_eq!(all.rust, any);
                let reversed = classify(root, paths.iter().rev().map(String::as_str));
                prop_assert_eq!(reversed.rust, all.rust);
                // What each path needs, together, is what CI plans for the whole change.
                let named: Vec<String> = paths.iter().filter(|p| !p.is_empty()).cloned().collect();
                if !named.is_empty() {
                    let whole = plan(&named);
                    prop_assert_eq!((all.rust, all.scripts, all.tla, all.loom), (whole.rust, whole.scripts, whole.tla, whole.loom));
                }
            })
            .check();
        }
    }
}
