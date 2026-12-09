//! `qa-env` lets HAVEN_QA_SEED_* replace the identity. It exists for the test harness and must not
//! be enabled for the dependency of a shipped agent build: only under [dev-dependencies].

#[test]
fn qa_env_is_enabled_only_for_tests() {
    let manifest = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml")).unwrap();
    let mut section = "";
    for line in manifest.lines() {
        let t = line.trim();
        if t.starts_with('[') {
            section = t;
        }
        if t.starts_with("haven-client") && t.contains("qa-env") {
            assert_eq!(section, "[dev-dependencies]", "qa-env on a shipped dependency: {t}");
        }
    }
    assert!(manifest.contains("[dev-dependencies]"));
}
