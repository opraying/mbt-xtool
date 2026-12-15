//! Shared virtual filesystem for disk-free (in-memory) and overlay bundling.
//!
//! Backs `rolldown_fs::FileSystem` and `oxc_resolver::FileSystem` over a single
//! thread-safe in-memory map, with an optional [`HostLoader`] fallback (e.g.
//! [`OsDiskLoader`] for disk-backed `node_modules` overlaid with in-memory editor
//! buffers, or `None` for 100% disk-free Playground / Wasm compilation).

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, RwLock, RwLockReadGuard, RwLockWriteGuard};

use oxc_resolver::FileMetadata;
use rolldown_fs::{FileStat, FileSystem as RolldownFs, OxcResolverFileSystem};

/// What a path names in [`SharedFs`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    File,
    Dir,
}

/// Optional backing loader for files not explicitly inserted into [`SharedFs`].
pub trait HostLoader: Send + Sync {
    fn stat(&self, path: &Path) -> Option<Kind>;
    fn read(&self, path: &Path) -> Option<Vec<u8>>;
    fn list(&self, path: &Path) -> Option<Vec<String>>;
    fn read_link(&self, _path: &Path) -> Option<PathBuf> {
        None
    }
}

/// Native OS filesystem loader (used for overlay builds where edited virtual files
/// shadow real disk files / `node_modules`).
#[derive(Default)]
pub struct OsDiskLoader;

impl HostLoader for OsDiskLoader {
    fn stat(&self, path: &Path) -> Option<Kind> {
        let meta = std::fs::metadata(path).ok()?;
        if meta.is_file() {
            Some(Kind::File)
        } else if meta.is_dir() {
            Some(Kind::Dir)
        } else {
            None
        }
    }

    fn read(&self, path: &Path) -> Option<Vec<u8>> {
        std::fs::read(path).ok()
    }

    fn list(&self, path: &Path) -> Option<Vec<String>> {
        let rd = std::fs::read_dir(path).ok()?;
        let mut names = Vec::new();
        for entry in rd.flatten() {
            if let Some(s) = entry.file_name().to_str() {
                names.push(s.to_owned());
            }
        }
        Some(names)
    }

    fn read_link(&self, path: &Path) -> Option<PathBuf> {
        let meta = std::fs::symlink_metadata(path).ok()?;
        if meta.file_type().is_symlink() {
            std::fs::read_link(path).ok()
        } else {
            None
        }
    }
}

const MAX_LINKS: usize = 40;

/// Thread-safe in-memory + optional loader virtual filesystem.
#[derive(Clone, Default)]
pub struct SharedFs {
    state: Arc<RwLock<State>>,
    loader: Option<Arc<dyn HostLoader>>,
}

#[derive(Default)]
struct State {
    files: BTreeMap<PathBuf, String>,
    blobs: BTreeMap<PathBuf, Vec<u8>>,
    unread: BTreeSet<PathBuf>,
    dirs: BTreeMap<PathBuf, BTreeSet<PathBuf>>,
    listed: BTreeSet<PathBuf>,
    missing: BTreeSet<PathBuf>,
    links: BTreeMap<PathBuf, Option<PathBuf>>,
}

impl State {
    fn kind(&self, path: &Path) -> Option<Option<Kind>> {
        if self.files.contains_key(path)
            || self.blobs.contains_key(path)
            || self.unread.contains(path)
        {
            Some(Some(Kind::File))
        } else if self.dirs.contains_key(path) {
            Some(Some(Kind::Dir))
        } else if self.missing.contains(path) {
            Some(None)
        } else {
            None
        }
    }

    fn link(&mut self, path: &Path) {
        let mut child = path.to_path_buf();
        while let Some(parent) = child.parent() {
            self.missing.remove(parent);
            let known = self.dirs.contains_key(parent);
            self.dirs
                .entry(parent.to_path_buf())
                .or_default()
                .insert(child.clone());
            if known {
                break;
            }
            child = parent.to_path_buf();
        }
    }

    fn unlink(&mut self, path: &Path) {
        if let Some(parent) = path.parent() {
            if let Some(children) = self.dirs.get_mut(parent) {
                children.remove(path);
            }
        }
    }
}

impl SharedFs {
    /// Creates a pure in-memory store seeded with `(path, text)` entries (zero disk IO).
    #[allow(dead_code)]
    pub fn new(entries: impl IntoIterator<Item = (String, String)>) -> Self {
        let fs = Self::default();
        for (path, text) in entries {
            fs.insert_text(&path, text);
        }
        fs
    }

    /// Creates a store backed by `loader` (explicit inserts shadow the loader).
    pub fn with_loader(loader: Arc<dyn HostLoader>) -> Self {
        Self {
            state: Arc::default(),
            loader: Some(loader),
        }
    }

    pub fn insert_text(&self, path: &str, text: String) {
        let path = normalize(Path::new(path));
        let mut state = self.write();
        state.link(&path);
        state.missing.remove(&path);
        state.unread.remove(&path);
        state.blobs.remove(&path);
        state.files.insert(path, text);
    }

    pub fn insert_bytes(&self, path: &str, bytes: Vec<u8>) {
        let path = normalize(Path::new(path));
        let mut state = self.write();
        state.link(&path);
        state.missing.remove(&path);
        state.unread.remove(&path);
        state.files.remove(&path);
        state.blobs.insert(path, bytes);
    }

    pub fn delete(&self, path: &str) {
        let path = normalize(Path::new(path));
        let mut state = self.write();
        state.files.retain(|file, _| !file.starts_with(&path));
        state.blobs.retain(|file, _| !file.starts_with(&path));
        state.unread.retain(|file| !file.starts_with(&path));
        state.dirs.retain(|dir, _| !dir.starts_with(&path));
        state.listed.retain(|dir| !dir.starts_with(&path));
        state.links.retain(|link, _| !link.starts_with(&path));
        state.unlink(&path);
        if self.loader.is_some() {
            state.missing.insert(path);
        }
    }

    pub fn kind(&self, path: &Path) -> Option<Kind> {
        let path = normalize(path);
        if let Some(known) = self.read().kind(&path) {
            return known;
        }
        let loader = self.loader.as_ref()?;
        let found = loader.stat(&path);
        let mut state = self.write();
        if let Some(known) = state.kind(&path) {
            return known;
        }
        match found {
            Some(Kind::File) => {
                state.link(&path);
                state.unread.insert(path);
            }
            Some(Kind::Dir) => {
                state.link(&path);
                state.dirs.entry(path).or_default();
            }
            None => {
                state.missing.insert(path);
            }
        }
        found
    }

    fn fill(&self, path: &Path) {
        if !self.read().unread.contains(path) {
            return;
        }
        let Some(loader) = &self.loader else {
            return;
        };
        let bytes = loader.read(path);
        let mut state = self.write();
        if !state.unread.remove(path) {
            return;
        }
        match bytes {
            Some(bytes) => match String::from_utf8(bytes) {
                Ok(text) => {
                    state.files.insert(path.to_path_buf(), text);
                }
                Err(error) => {
                    state.blobs.insert(path.to_path_buf(), error.into_bytes());
                }
            },
            None => {
                state.unlink(path);
                state.missing.insert(path.to_path_buf());
            }
        }
    }

    #[allow(dead_code)]
    pub fn text(&self, path: &str) -> Option<String> {
        let path = normalize(Path::new(path));
        if self.kind(&path) != Some(Kind::File) {
            return None;
        }
        self.fill(&path);
        self.read().files.get(&path).cloned()
    }

    pub fn bytes(&self, path: &Path) -> Option<Vec<u8>> {
        let path = normalize(path);
        if self.kind(&path) != Some(Kind::File) {
            return None;
        }
        self.fill(&path);
        let state = self.read();
        state
            .files
            .get(&path)
            .map(|text| text.as_bytes().to_vec())
            .or_else(|| state.blobs.get(&path).cloned())
    }

    pub fn children(&self, path: &Path) -> Option<Vec<PathBuf>> {
        let path = normalize(path);
        if self.kind(&path) != Some(Kind::Dir) {
            return None;
        }
        if let Some(loader) = &self.loader {
            if !self.read().listed.contains(&path) {
                let names = loader.list(&path).unwrap_or_default();
                let mut state = self.write();
                if state.listed.insert(path.clone()) {
                    for name in names {
                        if name.is_empty() || name.contains('/') || name == "." || name == ".." {
                            continue;
                        }
                        let child = path.join(&name);
                        if !state.missing.contains(&child) {
                            state.dirs.entry(path.clone()).or_default().insert(child);
                        }
                    }
                }
            }
        }
        Some(
            self.read()
                .dirs
                .get(&path)
                .map(|children| children.iter().cloned().collect())
                .unwrap_or_default(),
        )
    }

    pub fn link_target(&self, path: &Path) -> Option<PathBuf> {
        let path = normalize(path);
        let loader = self.loader.as_ref()?;
        {
            let state = self.read();
            if state.files.contains_key(&path) || state.blobs.contains_key(&path) {
                return None;
            }
            if let Some(known) = state.links.get(&path) {
                return known.clone();
            }
        }
        let target = loader.read_link(&path).map(|target| {
            let parent = path.parent().unwrap_or(Path::new("/"));
            normalize(&parent.join(target))
        });
        self.write().links.insert(path, target.clone());
        target
    }

    pub fn real_path(&self, path: &Path) -> Option<PathBuf> {
        let mut pending: Vec<std::ffi::OsString> = normalize(path)
            .components()
            .filter_map(|c| match c {
                Component::Normal(name) => Some(name.to_os_string()),
                _ => None,
            })
            .rev()
            .collect();
        let mut out = PathBuf::from("/");
        let mut followed = 0;
        while let Some(name) = pending.pop() {
            let next = out.join(&name);
            match self.link_target(&next) {
                Some(target) => {
                    followed += 1;
                    if followed > MAX_LINKS {
                        return None;
                    }
                    for component in target.components().rev() {
                        if let Component::Normal(name) = component {
                            pending.push(name.to_os_string());
                        }
                    }
                    out = PathBuf::from("/");
                }
                None => out = next,
            }
        }
        self.kind(&out).map(|_| out)
    }

    fn read(&self) -> RwLockReadGuard<'_, State> {
        self.state
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn write(&self) -> RwLockWriteGuard<'_, State> {
        self.state
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

pub(crate) fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::from("/");
    for component in path.components() {
        match component {
            Component::Prefix(_) | Component::RootDir | Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            Component::Normal(name) => out.push(name),
        }
    }
    out
}

fn not_found(path: &Path) -> io::Error {
    io::Error::new(
        io::ErrorKind::NotFound,
        format!("file not found: {}", path.display()),
    )
}

impl OxcResolverFileSystem for SharedFs {
    fn new(_yarn_pnp: bool) -> Self {
        Self::default()
    }

    fn read(&self, path: &Path) -> io::Result<Vec<u8>> {
        self.bytes(path).ok_or_else(|| not_found(path))
    }

    fn read_to_string(&self, path: &Path) -> io::Result<String> {
        let bytes = OxcResolverFileSystem::read(self, path)?;
        String::from_utf8(bytes).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    fn metadata(&self, path: &Path) -> io::Result<FileMetadata> {
        match self.kind(path) {
            Some(Kind::File) => Ok(FileMetadata::new(true, false, false)),
            Some(Kind::Dir) => Ok(FileMetadata::new(false, true, false)),
            None => Err(not_found(path)),
        }
    }

    fn symlink_metadata(&self, path: &Path) -> io::Result<FileMetadata> {
        if self.link_target(path).is_some() {
            return Ok(FileMetadata::new(false, false, true));
        }
        self.metadata(path)
    }

    fn read_link(&self, path: &Path) -> Result<PathBuf, oxc_resolver::ResolveError> {
        self.link_target(path)
            .ok_or_else(|| oxc_resolver::ResolveError::Ignored(path.to_path_buf()))
    }

    fn canonicalize(&self, path: &Path) -> io::Result<PathBuf> {
        self.real_path(path).ok_or_else(|| not_found(path))
    }
}

impl RolldownFs for SharedFs {
    fn remove_dir_all(&self, path: &Path) -> io::Result<()> {
        self.delete(&path.display().to_string());
        Ok(())
    }

    fn create_dir_all(&self, path: &Path) -> io::Result<()> {
        let path = normalize(path);
        let mut state = self.write();
        state.missing.remove(&path);
        state.link(&path);
        state.dirs.entry(path).or_default();
        Ok(())
    }

    fn write(&self, path: &Path, content: &[u8]) -> io::Result<()> {
        let path = path.display().to_string();
        match std::str::from_utf8(content) {
            Ok(text) => self.insert_text(&path, text.to_owned()),
            Err(_) => self.insert_bytes(&path, content.to_vec()),
        }
        Ok(())
    }

    fn exists(&self, path: &Path) -> bool {
        self.kind(path).is_some()
    }

    fn read_dir(&self, path: &Path) -> io::Result<Vec<PathBuf>> {
        self.children(path).ok_or_else(|| not_found(path))
    }

    fn remove_file(&self, path: &Path) -> io::Result<()> {
        self.delete(&path.display().to_string());
        Ok(())
    }

    fn stat(&self, path: &Path) -> io::Result<Option<FileStat>> {
        match self.kind(path) {
            Some(Kind::File) => {
                let len = self.bytes(path).map(|b| b.len() as u64).unwrap_or(0);
                Ok(Some(FileStat {
                    modified: None,
                    changed: None,
                    len,
                    inode: None,
                }))
            }
            Some(Kind::Dir) => Ok(Some(FileStat {
                modified: None,
                changed: None,
                len: 0,
                inode: None,
            })),
            None => Ok(None),
        }
    }
}
