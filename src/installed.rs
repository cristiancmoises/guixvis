//! What the user's default Guix profile contains, matched against the index.
//!
//! Only the profile's `manifest` file is read; nothing here runs Guix or
//! changes a profile. A manifest records names, versions and outputs, not the
//! package object it came from, so a match can be ambiguous. A profile that
//! cannot be read is `Unknown`, never "not installed".

use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::index::{clean_text, Index, Package};

/// Real manifests are tens of kilobytes; this only bounds a wrong file.
const MANIFEST_LIMIT: u64 = 32 * 1024 * 1024;
/// Nesting comes from chains of propagated inputs, which stay shallow.
const DEPTH_LIMIT: usize = 256;

/// Why the profile's contents are not known.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProfileError {
    Missing,
    Unreadable,
    Malformed,
}

impl ProfileError {
    /// Stable identifier used by the API.
    pub fn code(self) -> &'static str {
        match self {
            ProfileError::Missing => "missing",
            ProfileError::Unreadable => "unreadable",
            ProfileError::Malformed => "malformed",
        }
    }

    /// Explanation for people. It never contains a path.
    pub fn message(self) -> &'static str {
        match self {
            ProfileError::Missing => "no default Guix profile found",
            ProfileError::Unreadable => "the default profile cannot be read",
            ProfileError::Malformed => "the default profile has an unrecognized format",
        }
    }
}

/// One installed version of a package and the outputs selected from it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstalledVersion {
    pub version: String,
    pub outputs: Vec<String>,
}

/// The entries of a profile, as `guix package --list-installed` shows them.
#[derive(Debug, Default)]
pub struct Installed {
    packages: HashMap<String, Vec<InstalledVersion>>,
    entries: usize,
}

impl Installed {
    pub fn parse(text: &str) -> Result<Self, ProfileError> {
        let manifest = read_sexp(text).ok_or(ProfileError::Malformed)?;
        Self::from_sexp(&manifest).ok_or(ProfileError::Malformed)
    }

    fn from_sexp(manifest: &Sexp) -> Option<Self> {
        let [tag, version, packages] = manifest.list()? else {
            return None;
        };
        let ([version_tag, format], [packages_tag, entries]) = (version.list()?, packages.list()?)
        else {
            return None;
        };
        // Format 4 is current; format 3 is still written by older Guix.
        if !tag.is("manifest")
            || !version_tag.is("version")
            || !(format.is("3") || format.is("4"))
            || !packages_tag.is("packages")
        {
            return None;
        }
        let mut installed = Installed::default();
        let mut seen = HashMap::new();
        for entry in entries.list()? {
            let (name, version, output) = read_entry(entry, &mut seen)?;
            let versions = installed
                .packages
                .entry(clean_text(name, false))
                .or_default();
            let (version, output) = (clean_text(version, false), clean_text(output, false));
            match versions.iter_mut().find(|v| v.version == version) {
                Some(known) if known.outputs.contains(&output) => {}
                Some(known) => known.outputs.push(output),
                None => versions.push(InstalledVersion {
                    version,
                    outputs: vec![output],
                }),
            }
            installed.entries += 1;
        }
        Some(installed)
    }

    pub fn versions(&self, name: &str) -> &[InstalledVersion] {
        self.packages.get(name).map_or(&[], Vec::as_slice)
    }

    /// Profile entries, counting each installed output.
    pub fn entry_count(&self) -> usize {
        self.entries
    }
}

type Seen<'a> = HashMap<(&'a str, &'a str, &'a str), &'a str>;

/// Return an entry's name, version and output. Propagated inputs are visited
/// only because a later `repeated` entry refers to one by store item.
fn read_entry<'a>(entry: &'a Sexp, seen: &mut Seen<'a>) -> Option<(&'a str, &'a str, &'a str)> {
    let fields = entry.list()?;
    if fields.first()?.is("repeated") {
        let [_, name, version, item] = fields else {
            return None;
        };
        let (name, version) = (name.string()?, version.string()?);
        let output = seen.get(&(name, version, item.string()?))?;
        return Some((name, version, output));
    }
    let [name, version, output, item, rest @ ..] = fields else {
        return None;
    };
    let (name, version, output) = (name.string()?, version.string()?, output.string()?);
    if name.is_empty() {
        return None;
    }
    for field in rest {
        if let [tag, inputs] = field.list()? {
            if tag.is("propagated-inputs") {
                for input in inputs.list()? {
                    read_entry(input, seen)?;
                }
            }
        }
    }
    seen.insert((name, version, item.string()?), output);
    Some((name, version, output))
}

/// The subset of Scheme data that Guix writes to a manifest.
#[derive(Debug)]
enum Sexp {
    Atom(String),
    Text(String),
    List(Vec<Sexp>),
}

impl Sexp {
    fn is(&self, atom: &str) -> bool {
        matches!(self, Sexp::Atom(a) if a == atom)
    }

    fn string(&self) -> Option<&str> {
        match self {
            Sexp::Text(text) => Some(text),
            _ => None,
        }
    }

    fn list(&self) -> Option<&[Sexp]> {
        match self {
            Sexp::List(items) => Some(items),
            _ => None,
        }
    }
}

/// Read exactly one datum. The open lists live on the heap, so nesting is
/// limited by `DEPTH_LIMIT` rather than by the thread's stack.
fn read_sexp(text: &str) -> Option<Sexp> {
    let mut chars = text.chars().peekable();
    let mut open: Vec<Vec<Sexp>> = Vec::new();
    let mut result = None;
    while let Some(c) = chars.next() {
        if c.is_whitespace() {
            continue;
        }
        if c == ';' {
            while chars.next_if(|c| *c != '\n').is_some() {}
            continue;
        }
        if result.is_some() {
            return None;
        }
        let datum = match c {
            '(' => {
                if open.len() == DEPTH_LIMIT {
                    return None;
                }
                open.push(Vec::new());
                continue;
            }
            ')' => Sexp::List(open.pop()?),
            '"' => Sexp::Text(read_string(&mut chars)?),
            _ => {
                let mut atom = String::from(c);
                while let Some(c) =
                    chars.next_if(|c| !c.is_whitespace() && !matches!(c, '(' | ')' | '"' | ';'))
                {
                    atom.push(c);
                }
                Sexp::Atom(atom)
            }
        };
        match open.last_mut() {
            Some(list) => list.push(datum),
            None => result = Some(datum),
        }
    }
    if open.is_empty() {
        result
    } else {
        None
    }
}

/// Read a string body as Guile's `write` prints it.
fn read_string(chars: &mut impl Iterator<Item = char>) -> Option<String> {
    let mut text = String::new();
    loop {
        match chars.next()? {
            '"' => return Some(text),
            '\\' => text.push(match chars.next()? {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'a' => '\u{7}',
                'b' => '\u{8}',
                'v' => '\u{b}',
                'f' => '\u{c}',
                '0' => '\0',
                'x' => hex_escape(chars, 2)?,
                'u' => hex_escape(chars, 4)?,
                'U' => hex_escape(chars, 6)?,
                c @ ('"' | '\\') => c,
                _ => return None,
            }),
            c => text.push(c),
        }
    }
}

fn hex_escape(chars: &mut impl Iterator<Item = char>, digits: usize) -> Option<char> {
    let mut code = 0;
    for _ in 0..digits {
        code = code * 16 + chars.next()?.to_digit(16)?;
    }
    char::from_u32(code)
}

/// How one indexed package relates to the profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstalledState {
    /// The profile could not be read.
    Unknown,
    NotInstalled,
    /// This name and version is installed, and the index has one such object.
    Installed,
    /// This name is installed, but only at a different version.
    OtherVersion,
    /// This name and version is installed, but several objects share it.
    Ambiguous,
}

impl InstalledState {
    /// Stable identifier used by the API.
    pub fn code(self) -> &'static str {
        match self {
            InstalledState::Unknown => "unknown",
            InstalledState::NotInstalled => "not-installed",
            InstalledState::Installed => "installed",
            InstalledState::OtherVersion => "other-version",
            InstalledState::Ambiguous => "ambiguous",
        }
    }
}

/// A profile matched against one index snapshot.
#[derive(Debug)]
pub struct ProfileView {
    profile: Result<Arc<Installed>, ProfileError>,
    ids: Arc<HashSet<u32>>,
    ambiguous: HashSet<u32>,
    unindexed: usize,
}

impl ProfileView {
    pub fn new(index: &Index, profile: Result<Arc<Installed>, ProfileError>) -> Self {
        let mut ids = HashSet::new();
        let mut ambiguous = HashSet::new();
        let mut unindexed = 0;
        if let Ok(installed) = &profile {
            let mut candidates: HashMap<&str, Vec<&Package>> = HashMap::new();
            for p in &index.packages {
                if installed.packages.contains_key(p.name.as_ref()) {
                    candidates.entry(&p.name).or_default().push(p);
                }
            }
            for (name, versions) in &installed.packages {
                let Some(same_name) = candidates.get(name.as_str()) else {
                    unindexed += 1;
                    continue;
                };
                for installed in versions {
                    let exact: Vec<&Package> = same_name
                        .iter()
                        .copied()
                        .filter(|p| *p.version == *installed.version)
                        .collect();
                    if exact.len() > 1 {
                        ambiguous.extend(exact.iter().map(|p| p.id));
                    }
                    // Keep an outdated package visible at its indexed versions.
                    let shown = if exact.is_empty() { same_name } else { &exact };
                    // Private build variants would only repeat a catalog entry.
                    let catalog = shown.iter().any(|p| p.catalog);
                    ids.extend(shown.iter().filter(|p| p.catalog || !catalog).map(|p| p.id));
                }
            }
        }
        ProfileView {
            profile,
            ids: Arc::new(ids),
            ambiguous,
            unindexed,
        }
    }

    pub fn error(&self) -> Option<ProfileError> {
        self.profile.as_ref().err().copied()
    }

    /// Entries in the profile, or `None` when it is unknown.
    pub fn entry_count(&self) -> Option<usize> {
        self.profile.as_ref().ok().map(|i| i.entry_count())
    }

    /// Installed package names that the index does not contain.
    pub fn unindexed(&self) -> usize {
        self.unindexed
    }

    /// Objects shown by an "installed only" filter; `None` when unknown.
    pub fn installed_ids(&self) -> Option<&Arc<HashSet<u32>>> {
        self.profile.is_ok().then_some(&self.ids)
    }

    /// Installed versions that share the package's name.
    pub fn versions(&self, package: &Package) -> &[InstalledVersion] {
        self.profile
            .as_ref()
            .map_or(&[], |i| i.versions(&package.name))
    }

    pub fn state(&self, package: &Package) -> InstalledState {
        if self.profile.is_err() {
            return InstalledState::Unknown;
        }
        let versions = self.versions(package);
        if versions.is_empty() {
            InstalledState::NotInstalled
        } else if self.ambiguous.contains(&package.id) {
            InstalledState::Ambiguous
        } else if versions.iter().any(|v| *v.version == *package.version) {
            InstalledState::Installed
        } else {
            InstalledState::OtherVersion
        }
    }
}

/// Identifies the manifest behind the profile symlink. Store files share one
/// timestamp, so the inode is what changes between generations.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Stamp(u64, u64, u64, Option<std::time::SystemTime>);

impl Stamp {
    fn of(meta: &std::fs::Metadata) -> Self {
        #[cfg(unix)]
        let (dev, ino) = {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino())
        };
        #[cfg(not(unix))]
        let (dev, ino) = (0, 0);
        Stamp(dev, ino, meta.len(), meta.modified().ok())
    }
}

/// Reads one profile and re-reads it only when it, or the index, changes.
pub struct ProfileReader {
    manifest: Option<PathBuf>,
    cache: Mutex<Option<Cached>>,
}

/// Which manifest and which index snapshot a view was made from.
type CacheKey = (Result<Stamp, ProfileError>, String);
type Cached = (CacheKey, Arc<ProfileView>);

impl ProfileReader {
    /// The profile that `guix install` changes by default.
    pub fn default_profile() -> Self {
        Self::new(dirs::home_dir().map(|home| home.join(".guix-profile")))
    }

    pub fn at(profile: PathBuf) -> Self {
        Self::new(Some(profile))
    }

    /// Never knows what is installed.
    pub fn none() -> Self {
        Self::new(None)
    }

    fn new(profile: Option<PathBuf>) -> Self {
        ProfileReader {
            manifest: profile.map(|p| p.join("manifest")),
            cache: Mutex::new(None),
        }
    }

    /// The current contents matched against `index`. Cheap when unchanged.
    pub fn view(&self, index: &Index) -> Arc<ProfileView> {
        let mut cache = self.cache.lock().unwrap_or_else(|e| e.into_inner());
        let stamp = self.stamp();
        if let Some(((known, snapshot), view)) = cache.as_ref() {
            if *known == stamp && snapshot == index.snapshot_id() {
                return Arc::clone(view);
            }
        }
        let (stamp, profile) = match stamp.and_then(|_| self.read()) {
            Ok((stamp, installed)) => (Ok(stamp), installed.map(Arc::new)),
            Err(e) => (Err(e), Err(e)),
        };
        let view = Arc::new(ProfileView::new(index, profile));
        *cache = Some(((stamp, index.snapshot_id().to_string()), Arc::clone(&view)));
        view
    }

    fn stamp(&self) -> Result<Stamp, ProfileError> {
        let path = self.manifest.as_deref().ok_or(ProfileError::Missing)?;
        let meta = std::fs::metadata(path).map_err(io_error)?;
        if !meta.is_file() {
            return Err(ProfileError::Unreadable);
        }
        Ok(Stamp::of(&meta))
    }

    /// Parse the manifest together with the stamp of the file actually read.
    #[allow(clippy::type_complexity)]
    fn read(&self) -> Result<(Stamp, Result<Installed, ProfileError>), ProfileError> {
        let path = self.manifest.as_deref().ok_or(ProfileError::Missing)?;
        let file = open(path).map_err(io_error)?;
        let meta = file.metadata().map_err(io_error)?;
        if !meta.is_file() || meta.len() > MANIFEST_LIMIT {
            return Err(ProfileError::Unreadable);
        }
        let mut bytes = Vec::with_capacity(meta.len() as usize);
        file.take(MANIFEST_LIMIT + 1)
            .read_to_end(&mut bytes)
            .map_err(io_error)?;
        if bytes.len() as u64 > MANIFEST_LIMIT {
            return Err(ProfileError::Unreadable);
        }
        let installed = std::str::from_utf8(&bytes)
            .map_err(|_| ProfileError::Malformed)
            .and_then(Installed::parse);
        Ok((Stamp::of(&meta), installed))
    }
}

/// Open without blocking if the path was replaced by a FIFO.
fn open(path: &Path) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(nix::libc::O_NONBLOCK);
    }
    options.open(path)
}

fn io_error(error: std::io::Error) -> ProfileError {
    if error.kind() == std::io::ErrorKind::NotFound {
        ProfileError::Missing
    } else {
        ProfileError::Unreadable
    }
}
