//! Reading the default Guix profile and matching it against the index.

mod common;

use std::path::PathBuf;

use common::load_fixture;
use guixvis::index::Index;
use guixvis::installed::{Installed, InstalledState, ProfileError, ProfileReader, ProfileView};

/// A private directory removed when the test ends.
struct TempProfile(PathBuf);

impl TempProfile {
    fn new(name: &str) -> Self {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("guixvis-{name}-{}-{nonce}", std::process::id()));
        std::fs::create_dir(&dir).unwrap();
        TempProfile(dir)
    }

    fn write(&self, manifest: &str) {
        std::fs::write(self.0.join("manifest"), manifest).unwrap();
    }
}

impl Drop for TempProfile {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn v4(entries: &str) -> String {
    format!(";; generated\n(manifest (version 4) (packages ({entries})))")
}

fn entry(name: &str, version: &str, output: &str) -> String {
    format!("(\"{name}\" \"{version}\" \"{output}\" \"/gnu/store/x-{name}-{version}\")")
}

fn view(index: &Index, entries: &str) -> ProfileView {
    ProfileView::new(index, Installed::parse(&v4(entries)).map(Into::into))
}

fn named<'a>(index: &'a Index, name: &str) -> &'a guixvis::index::Package {
    &index.packages[index.names[name] as usize]
}

/// The fixture plus a second object with the same name and version as zlib.
fn index_with_twin() -> Index {
    let mut doc: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/small.json")).unwrap();
    let mut twin = doc["packages"][4].clone();
    assert_eq!(twin["name"], "zlib");
    twin["id"] = 10.into();
    twin["catalog"] = false.into();
    doc["packages"].as_array_mut().unwrap().push(twin);
    doc["header"]["package_count"] = 11.into();
    Index::from_doc(serde_json::from_value(doc).unwrap(), 0).unwrap()
}

#[test]
fn reads_top_level_entries_and_groups_outputs() {
    let installed = Installed::parse(&v4(&format!(
        "{} {} {}",
        entry("git", "2.50", "out"),
        entry("git", "2.50", "send-email"),
        entry("zlib", "1.3", "out"),
    )))
    .unwrap();
    assert_eq!(installed.entry_count(), 3);
    let git = installed.versions("git");
    assert_eq!(git.len(), 1);
    assert_eq!(git[0].version, "2.50");
    assert_eq!(git[0].outputs, ["out", "send-email"]);
    assert!(installed.versions("absent").is_empty());
}

#[test]
fn propagated_inputs_are_not_reported_as_installed() {
    // `guix package -I` lists only what the user asked for.
    let installed = Installed::parse(&v4(
        "(\"a\" \"1\" \"out\" \"/gnu/store/a\" (propagated-inputs ((\"dep\" \"2\" \"lib\" \"/gnu/store/dep\"))) (properties ((provenance (repository (name guix))))))",
    ))
    .unwrap();
    assert_eq!(installed.entry_count(), 1);
    assert!(installed.versions("dep").is_empty());
}

#[test]
fn a_repeated_top_level_entry_takes_its_output_from_the_first_occurrence() {
    let text = v4("(\"a\" \"1\" \"out\" \"/gnu/store/a\" (propagated-inputs ((\"dep\" \"2\" \"lib\" \"/gnu/store/dep\")))) (repeated \"dep\" \"2\" \"/gnu/store/dep\")");
    let installed = Installed::parse(&text).unwrap();
    assert_eq!(installed.versions("dep")[0].outputs, ["lib"]);
    // Guix itself rejects a repeated entry that was never defined.
    assert_eq!(
        Installed::parse(&v4("(repeated \"dep\" \"2\" \"/gnu/store/dep\")")).unwrap_err(),
        ProfileError::Malformed
    );
}

#[test]
fn format_three_and_empty_profiles_are_accepted() {
    let v3 = "(manifest (version 3) (packages ((\"a\" \"1\" \"out\" \"/gnu/store/a\" (propagated-inputs ()) (search-paths ()) (properties)))))";
    assert_eq!(Installed::parse(v3).unwrap().entry_count(), 1);
    assert_eq!(Installed::parse(&v4("")).unwrap().entry_count(), 0);
}

#[test]
fn malformed_manifests_are_errors_rather_than_empty_profiles() {
    let deep = format!(
        "(manifest (version 4) (packages ({}{})))",
        "(".repeat(100_000),
        ")".repeat(100_000)
    );
    for text in [
        "",
        "()",
        "(manifest)",
        "(manifest (version 4))",
        "(manifest (version 4) (packages))",
        "(manifest (version 2) (packages ()))",
        "(manifest (version 5) (packages ()))",
        "(manifest (version 4) (packages (",
        "(manifest (version 4) (packages ((\"a\" \"1\"))))",
        "(manifest (version 4) (packages ((a \"1\" \"out\" \"/x\"))))",
        "(manifest (version 4) (packages ((\"\" \"1\" \"out\" \"/x\"))))",
        "(manifest (version 4) (packages ((\"a\" \"1\" \"out\" \"/x))))",
        "(manifest (version 4) (packages ())) trailing",
        deep.as_str(),
    ] {
        assert_eq!(
            Installed::parse(text).unwrap_err(),
            ProfileError::Malformed,
            "accepted {:.60}",
            text
        );
    }
}

#[test]
fn text_from_the_manifest_is_safe_for_a_terminal() {
    let installed = Installed::parse(&v4(
        "(\"a\" \"1\\n\u{1b}[31m\" \"o\\\"ut\" \"/gnu/store/a\")",
    ))
    .unwrap();
    let a = &installed.versions("a")[0];
    assert!(!a.version.chars().any(char::is_control), "{:?}", a.version);
    assert_eq!(a.outputs, ["o\"ut"]);
}

#[test]
fn states_distinguish_exact_other_version_and_absent() {
    let index = load_fixture();
    let v = view(
        &index,
        &format!(
            "{} {}",
            entry("emacs", "30.2", "out"),
            entry("zlib", "1.2", "out")
        ),
    );
    assert_eq!(v.state(named(&index, "emacs")), InstalledState::Installed);
    assert_eq!(v.state(named(&index, "zlib")), InstalledState::OtherVersion);
    assert_eq!(v.versions(named(&index, "zlib"))[0].version, "1.2");
    assert_eq!(v.state(named(&index, "gtk+")), InstalledState::NotInstalled);
}

#[test]
fn same_name_and_version_objects_are_ambiguous() {
    let index = index_with_twin();
    let v = view(&index, &entry("zlib", "1.3", "out"));
    for id in [4, 10] {
        assert_eq!(
            v.state(&index.packages[id]),
            InstalledState::Ambiguous,
            "object {id}"
        );
    }
}

#[test]
fn installed_only_lists_private_variants_only_when_nothing_else_matches() {
    let index = index_with_twin();
    // Object 10 is a private build variant of the catalog's zlib.
    for version in ["1.3", "1.1"] {
        let v = view(&index, &entry("zlib", version, "out"));
        assert_eq!(
            v.installed_ids().unwrap().iter().collect::<Vec<_>>(),
            [&4],
            "zlib {version}"
        );
    }
    let mut doc: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/small.json")).unwrap();
    doc["packages"][4]["catalog"] = false.into();
    let index = Index::from_doc(serde_json::from_value(doc).unwrap(), 0).unwrap();
    let v = view(&index, &entry("zlib", "1.3", "out"));
    assert_eq!(v.state(&index.packages[4]), InstalledState::Installed);
    assert!(v.installed_ids().unwrap().contains(&4));
}

#[test]
fn installed_only_keeps_outdated_packages_but_not_sibling_versions() {
    let mut doc: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/small.json")).unwrap();
    let mut newer = doc["packages"][4].clone();
    newer["id"] = 10.into();
    newer["version"] = "1.4".into();
    doc["packages"].as_array_mut().unwrap().push(newer);
    doc["header"]["package_count"] = 11.into();
    let index = Index::from_doc(serde_json::from_value(doc).unwrap(), 0).unwrap();

    // An exact match exists, so the 1.4 sibling is not what is installed.
    let exact = view(&index, &entry("zlib", "1.3", "out"));
    assert_eq!(
        exact.installed_ids().unwrap().iter().collect::<Vec<_>>(),
        [&4]
    );
    // No indexed version matches: keep both so the package stays visible.
    let outdated = view(&index, &entry("zlib", "1.1", "out"));
    assert_eq!(outdated.installed_ids().unwrap().len(), 2);
}

#[test]
fn packages_missing_from_the_index_are_counted() {
    let index = load_fixture();
    let v = view(
        &index,
        &format!(
            "{} {}",
            entry("emacs", "30.2", "out"),
            entry("gone", "1", "out")
        ),
    );
    assert_eq!(v.unindexed(), 1);
}

#[test]
fn an_unknown_profile_never_claims_a_package_is_absent() {
    let index = load_fixture();
    for error in [
        ProfileError::Missing,
        ProfileError::Unreadable,
        ProfileError::Malformed,
    ] {
        let v = ProfileView::new(&index, Err(error));
        assert_eq!(v.state(named(&index, "emacs")), InstalledState::Unknown);
        assert_eq!(v.error(), Some(error));
        assert!(v.installed_ids().is_none());
        assert!(v.versions(named(&index, "emacs")).is_empty());
    }
}

#[test]
fn reader_follows_profile_changes_and_failures() {
    let index = load_fixture();
    let dir = TempProfile::new("reader");
    let reader = ProfileReader::at(dir.0.clone());
    assert_eq!(reader.view(&index).error(), Some(ProfileError::Missing));

    dir.write(&v4(&entry("emacs", "30.2", "out")));
    let first = reader.view(&index);
    assert_eq!(
        first.state(named(&index, "emacs")),
        InstalledState::Installed
    );
    assert!(
        std::sync::Arc::ptr_eq(&first, &reader.view(&index)),
        "an unchanged profile is not parsed again"
    );

    dir.write(&v4(&format!(
        "{} {}",
        entry("zlib", "1.3", "out"),
        entry("gtk+", "4.14.0", "out")
    )));
    let second = reader.view(&index);
    assert_eq!(
        second.state(named(&index, "emacs")),
        InstalledState::NotInstalled
    );
    assert_eq!(
        second.state(named(&index, "zlib")),
        InstalledState::Installed
    );

    dir.write("(manifest");
    assert_eq!(reader.view(&index).error(), Some(ProfileError::Malformed));

    std::fs::remove_file(dir.0.join("manifest")).unwrap();
    std::fs::create_dir(dir.0.join("manifest")).unwrap();
    assert_eq!(reader.view(&index).error(), Some(ProfileError::Unreadable));
}

#[cfg(unix)]
#[test]
fn reader_follows_the_generation_symlink() {
    let index = load_fixture();
    let dir = TempProfile::new("generation");
    for (n, package) in [(1, "emacs"), (2, "zlib")] {
        let version = named(&index, package).version.to_string();
        std::fs::create_dir(dir.0.join(format!("gen{n}"))).unwrap();
        std::fs::write(
            dir.0.join(format!("gen{n}/manifest")),
            v4(&entry(package, &version, "out")),
        )
        .unwrap();
    }
    let link = dir.0.join("profile");
    std::os::unix::fs::symlink("gen1", &link).unwrap();
    let reader = ProfileReader::at(link.clone());
    assert_eq!(
        reader.view(&index).state(named(&index, "emacs")),
        InstalledState::Installed
    );
    std::fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink("gen2", &link).unwrap();
    assert_eq!(
        reader.view(&index).state(named(&index, "emacs")),
        InstalledState::NotInstalled
    );
}

#[test]
fn a_new_index_is_matched_again() {
    let dir = TempProfile::new("snapshot");
    dir.write(&v4(&entry("zlib", "1.3", "out")));
    let reader = ProfileReader::at(dir.0.clone());
    let (one, two) = (load_fixture(), index_with_twin());
    assert_eq!(
        reader.view(&one).state(named(&one, "zlib")),
        InstalledState::Installed
    );
    assert_eq!(
        reader.view(&two).state(named(&two, "zlib")),
        InstalledState::Ambiguous
    );
}
