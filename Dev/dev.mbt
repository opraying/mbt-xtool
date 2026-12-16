///|
/// Incremental filesystem watch snapshot, change classification, and dev loop for `mbt-xtool`.

///|
/// Classification of a batch of modified paths during incremental `dev` watching.
#derive(Eq, Debug)
pub(all) enum DevChangeKind {
  NoChange
  ManifestChanged
  GuestOnly
  NativeRebuild
}

///|
pub impl Show for DevChangeKind with fn output(self, logger) {
  match self {
    NoChange => logger.write_string("NoChange")
    ManifestChanged => logger.write_string("ManifestChanged")
    GuestOnly => logger.write_string("GuestOnly")
    NativeRebuild => logger.write_string("NativeRebuild")
  }
}

///|
/// Snapshot mapping normalized relative file paths under a watched root to their SHA-256 digests.
#derive(Eq, Debug)
pub(all) struct WatchSnapshot {
  files : Map[String, String]
}

///|
/// Serializes a `WatchSnapshot` as indented JSON.
pub fn WatchSnapshot::to_json(self : WatchSnapshot) -> String {
  let obj : Map[String, Json] = Map([])
  for k, v in self.files {
    obj[k] = Json::string(v)
  }
  Json::object({ "files": Json::object(obj) }).stringify(indent=2)
}

///|
/// Parses a `WatchSnapshot` from JSON emitted by `WatchSnapshot::to_json`.
pub fn WatchSnapshot::from_json(raw : String) -> WatchSnapshot? {
  let parsed = @json.parse(raw) catch { _ => return None }
  guard parsed is Object(root) else { return None }
  guard root.get("files") is Some(Object(entries)) else { return None }
  let files : Map[String, String] = Map([])
  for k, v in entries {
    if v is String(hash) {
      files[k] = hash
    }
  }
  Some({ files, })
}

///|
fn should_ignore_entry(name : String) -> Bool {
  if name.has_suffix(".swp") || name.has_suffix("~") {
    return true
  }
  match name {
    "."
    | ".."
    | "_build"
    | ".git"
    | ".hg"
    | ".svn"
    | "dist"
    | "node_modules"
    | "scratchpad"
    | "target"
    | ".mooncakes"
    | ".build"
    | ".cache"
    | ".direnv"
    | ".idea"
    | ".vscode"
    | ".zig-cache"
    | ".DS_Store"
    | "DerivedData"
    | "Pods" => true
    _ => false
  }
}

///|
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    return b
  }
  if b.is_empty() {
    return a
  }
  if a.has_suffix("/") {
    "\{a}\{b}"
  } else {
    "\{a}/\{b}"
  }
}

///|
fn walk_snapshot(
  abs_dir : String,
  rel_prefix : String,
  files : Map[String, String],
) -> Unit {
  let entries = @CoreFfi.fs_list_dir(abs_dir) catch { _ => return }
  for entry in entries {
    if should_ignore_entry(entry) {
      continue
    }
    let rel = if rel_prefix.is_empty() {
      entry
    } else {
      "\{rel_prefix}/\{entry}"
    }
    let full = join_path(abs_dir, entry)
    let is_sym = @CoreFfi.fs_is_symlink(full) catch { _ => false }
    if is_sym {
      continue
    }
    let is_dir = @CoreFfi.fs_is_dir(full) catch { _ => false }
    if is_dir {
      walk_snapshot(full, rel, files)
    } else {
      let is_file = @CoreFfi.fs_is_file(full) catch { _ => false }
      if !is_file {
        continue
      }
      let hash = @CoreFfi.sha256_file(full) catch { _ => continue }
      files[rel] = hash
    }
  }
}

///|
/// Recursively scans `root` and records SHA-256 digests of all non-ignored files.
pub fn scan_watch_snapshot(root : String) -> WatchSnapshot {
  let files : Map[String, String] = Map([])
  let is_dir = @CoreFfi.fs_is_dir(root) catch { _ => false }
  if !is_dir {
    return { files, }
  }
  walk_snapshot(root, "", files)
  { files, }
}

///|
fn lex_compare(a : String, b : String) -> Int32 {
  let na = a.length()
  let nb = b.length()
  let n = if na < nb { na } else { nb }
  for i in 0..<n {
    let ca = a[i].to_int()
    let cb = b[i].to_int()
    if ca != cb {
      return ca - cb
    }
  }
  na - nb
}

///|
/// Returns the sorted list of relative paths added, removed, or modified between `prev` and `next`.
pub fn diff_snapshots(
  prev : WatchSnapshot,
  next : WatchSnapshot,
) -> Array[String] {
  let changed : Array[String] = []
  for path, prev_hash in prev.files {
    match next.files.get(path) {
      Some(next_hash) => if prev_hash != next_hash { changed.push(path) }
      None => changed.push(path)
    }
  }
  for path, _ in next.files {
    if prev.files.get(path) is None {
      changed.push(path)
    }
  }
  changed.sort_by(lex_compare)
  changed
}

///|
fn path_basename(path : String) -> String {
  let normalized = path.replace_all(old="\\", new="/")
  match normalized.rev_find("/") {
    Some(i) => normalized[i + 1:].to_owned()
    None => normalized
  }
}

///|
fn is_manifest_path(path : String) -> Bool {
  let base = path_basename(path)
  base == "mx.jsonc" ||
  base == "mx.toml" ||
  base == "moon.mod" ||
  base == "moon.mod.json" ||
  base == "moon.pkg" ||
  base == "moon.pkg.json"
}

///|
fn is_guest_asset_path(path : String) -> Bool {
  let low = path.to_lower()
  low.has_suffix(".ts") ||
  low.has_suffix(".tsx") ||
  low.has_suffix(".js") ||
  low.has_suffix(".jsx") ||
  low.has_suffix(".css") ||
  low.has_suffix(".html") ||
  low.has_suffix(".json") ||
  low.has_suffix(".hbc") ||
  low.has_suffix(".jsbundle")
}

///|
/// Classifies a batch of changed relative paths into `NoChange`, `ManifestChanged`, `GuestOnly`, or `NativeRebuild`.
pub fn classify_change(changed_paths : Array[String]) -> DevChangeKind {
  if changed_paths.is_empty() {
    return NoChange
  }
  for p in changed_paths {
    if is_manifest_path(p) {
      return ManifestChanged
    }
  }
  for p in changed_paths {
    if !is_guest_asset_path(p) {
      return NativeRebuild
    }
  }
  GuestOnly
}

///|
/// Formats a dev change event as indented JSON.
pub fn format_dev_change_json(
  changed_paths : Array[String],
  kind : DevChangeKind,
) -> String {
  let kind_str = match kind {
    NoChange => "no_change"
    ManifestChanged => "manifest_changed"
    GuestOnly => "guest_only"
    NativeRebuild => "native_rebuild"
  }
  Json::object({
    "kind": Json::string(kind_str),
    "count": Json::number(changed_paths.length().to_double()),
    "paths": Json::array(changed_paths.map(fn(p) { Json::string(p) })),
  }).stringify(indent=2)
}

///|
/// Polls `root` every `poll_ms` milliseconds and invokes `on_change` when files are added, removed, or edited.
/// When `max_cycles > 0`, stops after at most `max_cycles` poll intervals.
pub async fn run_dev_loop(
  root : String,
  poll_ms~ : Int32 = 500,
  max_cycles~ : Int32 = 0,
  on_change : async (Array[String], DevChangeKind) -> Unit,
) -> Unit {
  let mut prev = scan_watch_snapshot(root)
  let interval = if poll_ms > 0 { poll_ms } else { 1 }
  let mut cycles : Int32 = 0
  for ;; {
    if max_cycles > 0 && cycles >= max_cycles {
      break
    }
    if @async.is_being_cancelled() {
      break
    }
    @async.sleep(interval)
    cycles += 1
    let next = scan_watch_snapshot(root)
    let changed = diff_snapshots(prev, next)
    if !changed.is_empty() {
      let kind = classify_change(changed)
      on_change(changed, kind)
      prev = scan_watch_snapshot(root)
    } else {
      prev = next
    }
  }
}
