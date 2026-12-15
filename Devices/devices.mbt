///|
/// Connected, emulated, and local execution device discovery for `mbt-xtool`.

///|
#derive(Eq, Debug)
pub(all) struct DeviceInfo {
  id : String
  name : String
  platform : String
  kind : String
  state : String
  arch : String
}

///|
fn join_path(a : String, b : String) -> String {
  if a.length() == 0 {
    return b
  }
  if b.length() == 0 {
    return a
  }
  if b.has_prefix("/") {
    return b
  }
  let left = if a.has_suffix("/") {
    a.clamped_view(start=0, end=a.length() - 1).to_owned()
  } else {
    a
  }
  "\{left}/\{b}"
}

///|
fn non_empty_env(name : String) -> String? {
  match @env.get_env_var(name) {
    Some(v) => {
      let t = v.trim().to_owned()
      if t.length() > 0 {
        Some(t)
      } else {
        None
      }
    }
    None => None
  }
}

///|
fn home_dir() -> String {
  match non_empty_env("HOME") {
    Some(h) => h
    None => non_empty_env("USERPROFILE").unwrap_or("")
  }
}

///|
fn first_line(s : String) -> String {
  for raw in s.split("\n") {
    let t = raw.trim().to_owned()
    if t.length() > 0 {
      return t
    }
  }
  ""
}

///|
async fn is_executable_file(path : String) -> Bool {
  if path.length() == 0 {
    return false
  }
  let kind_opt : @fs.FileKind? = Some(@fs.kind(path, follow_symlink=true)) catch {
    _ => None
  }
  match kind_opt {
    Some(Regular) =>
      match @async.platform {
        Windows => true
        _ => @fs.can_execute(path) catch { _ => false }
      }
    _ => false
  }
}

///|
async fn find_in_path(name : String) -> String? {
  let sep = match @async.platform {
    Windows => ";"
    _ => ":"
  }
  match non_empty_env("PATH") {
    Some(path_env) =>
      for raw in path_env.split(sep) {
        let dir = raw.trim().to_owned()
        if dir.length() == 0 {
          continue
        }
        let cand = join_path(dir, name)
        if is_executable_file(cand) {
          return Some(cand)
        }
        if @async.platform is Windows && !name.has_suffix(".exe") {
          let exe = join_path(dir, "\{name}.exe")
          if is_executable_file(exe) {
            return Some(exe)
          }
        }
      }
    None => ()
  }
  None
}

///|
async fn run_cmd(cmd : String, args : Array[String]) -> (Int32, String) {
  let res = @process.run(
    cmd,
    args,
    stdin=Empty,
    stdout=Collect,
    stderr=Discard,
    accepted_exit_code=_ => true,
  ) catch {
    _ => return (127, "")
  }
  (res.exit_code, @utf8.decode_lossy(res.stdout_binary()))
}

///|
fn detect_host_os() -> String {
  if @async.platform is MacOS {
    "macos"
  } else if @async.platform is Linux {
    "linux"
  } else if @async.platform is Windows {
    "windows"
  } else {
    "unknown"
  }
}

///|
fn host_os_label(os : String) -> String {
  match os {
    "macos" => "macOS"
    "linux" => "Linux"
    "windows" => "Windows"
    _ => "Host"
  }
}

///|
async fn detect_host_arch() -> String {
  if @async.platform is Windows {
    for env_key in ["PROCESSOR_ARCHITEW6432", "PROCESSOR_ARCHITECTURE"] {
      if non_empty_env(env_key) is Some(arch) {
        let low = arch.to_lower()
        if low.contains("arm64") || low.contains("aarch64") {
          return "arm64"
        }
        if low == "amd64" || low == "x86_64" || low == "x64" {
          return "x86_64"
        }
        return low
      }
    }
    return "unknown"
  }
  let (code, out) = run_cmd("uname", ["-m"])
  if code == 0 {
    let arch = first_line(out)
    if arch == "aarch64" {
      return "arm64"
    }
    if arch.length() > 0 {
      return arch
    }
  }
  "unknown"
}

///|
fn split_whitespace_tokens(line : String) -> Array[String] {
  let out : Array[String] = []
  let buf = StringBuilder()
  for ch in line {
    if ch == ' ' || ch == '\t' || ch == '\r' {
      let s = buf.to_string()
      if s.length() > 0 {
        out.push(s)
        buf.reset()
      }
    } else {
      buf.write_char(ch)
    }
  }
  let tail = buf.to_string()
  if tail.length() > 0 {
    out.push(tail)
  }
  out
}

///|
fn replace_underscores_with_spaces(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    if ch == '_' {
      buf.write_char(' ')
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
fn normalize_android_abi(raw : String) -> String {
  match raw.trim().to_owned().to_lower() {
    "arm64-v8a" | "aarch64" | "arm64" => "arm64"
    "x86_64" | "x64" | "amd64" => "x86_64"
    "armeabi-v7a" | "armeabi" => "arm"
    "x86" => "x86"
    other => other
  }
}

///|
/// Parses `adb devices -l` output into `DeviceInfo` entries.
pub fn parse_adb_devices_output(raw : String) -> Array[DeviceInfo] {
  let devices : Array[DeviceInfo] = []
  for raw_line in raw.split("\n") {
    let line = raw_line.trim().to_owned()
    if line.length() == 0 || line.has_prefix("*") {
      continue
    }
    if line.to_lower().has_prefix("list of devices") {
      continue
    }
    let tokens = split_whitespace_tokens(line)
    if tokens.length() < 2 {
      continue
    }
    let id = tokens[0]
    let raw_state = tokens[1].to_lower()
    let state = if raw_state == "device" { "ready" } else { raw_state }
    let kind = if id.has_prefix("emulator-") { "emulator" } else { "device" }
    let mut model = ""
    let mut device_code = ""
    let mut product = ""
    for i in 2..<tokens.length() {
      let tok = tokens[i]
      if tok.has_prefix("model:") && tok.length() > 6 {
        model = replace_underscores_with_spaces(
          tok.clamped_view(start=6, end=tok.length()).to_owned(),
        )
      } else if tok.has_prefix("device:") && tok.length() > 7 {
        device_code = tok.clamped_view(start=7, end=tok.length()).to_owned()
      } else if tok.has_prefix("product:") && tok.length() > 8 {
        product = tok.clamped_view(start=8, end=tok.length()).to_owned()
      }
    }
    let name = if model.length() > 0 {
      model
    } else if device_code.length() > 0 {
      device_code
    } else {
      id
    }
    let hint = (product + " " + device_code).to_lower()
    let arch = if hint.contains("arm64") || hint.contains("aarch64") {
      "arm64"
    } else if hint.contains("x86_64") || hint.contains("x64") {
      "x86_64"
    } else {
      ""
    }
    devices.push({ id, name, platform: "android", kind, state, arch, })
  }
  devices
}

///|
fn json_str_or_empty(obj : Map[String, Json], key : String) -> String {
  match obj.get(key) {
    Some(String(s)) => s
    _ => ""
  }
}

///|
fn simctl_runtime_platform(runtime : String) -> String {
  let low = runtime.to_lower()
  if low.contains("watchos") {
    "watchos"
  } else if low.contains("tvos") {
    "tvos"
  } else if low.contains("xros") || low.contains("visionos") {
    "visionos"
  } else {
    "ios"
  }
}

///|
/// Parses `xcrun simctl list devices [booted] -j` JSON output into `DeviceInfo` entries.
pub fn parse_simctl_devices_json(raw : String) -> Array[DeviceInfo] {
  let parsed = @json.parse(raw) catch { _ => return [] }
  guard parsed is Object(root) else { return [] }
  guard root.get("devices") is Some(Object(runtimes)) else { return [] }
  let devices : Array[DeviceInfo] = []
  for runtime, entries in runtimes {
    guard entries is Array(items) else { continue }
    let platform = simctl_runtime_platform(runtime)
    for item in items {
      guard item is Object(dev) else { continue }
      if dev.get("isAvailable") is Some(False) {
        continue
      }
      let udid = json_str_or_empty(dev, "udid")
      if udid.length() == 0 {
        continue
      }
      let raw_name = json_str_or_empty(dev, "name")
      let name = if raw_name.length() > 0 { raw_name } else { udid }
      let raw_state = json_str_or_empty(dev, "state").to_lower()
      let state = if raw_state.length() > 0 { raw_state } else { "unknown" }
      devices.push({
        id: udid,
        name,
        platform,
        kind: "simulator",
        state,
        arch: "",
      })
    }
  }
  devices
}

///|
fn split_multi_spaces(line : String) -> Array[String] {
  let cols : Array[String] = []
  let buf = StringBuilder()
  let mut space_run = 0
  for ch in line {
    if ch == ' ' {
      space_run += 1
    } else {
      if space_run == 1 && buf.to_string().length() > 0 {
        buf.write_char(' ')
      } else if space_run >= 2 {
        let cur = buf.to_string().trim().to_owned()
        if cur.length() > 0 {
          cols.push(cur)
        }
        buf.reset()
      }
      space_run = 0
      buf.write_char(ch)
    }
  }
  let tail = buf.to_string().trim().to_owned()
  if tail.length() > 0 {
    cols.push(tail)
  }
  cols
}

///|
fn strip_devicectl_id_tag(raw : String) -> (String, Bool) {
  for tag in [" (UDID)", " (ECID)", " (CoreDevice ID)"] {
    if raw.has_suffix(tag) && raw.length() > tag.length() {
      let id = raw
        .clamped_view(start=0, end=raw.length() - tag.length())
        .to_owned()
        .trim()
        .to_owned()
      return (id, true)
    }
  }
  (raw, false)
}

///|
fn is_dash_separator_line(line : String) -> Bool {
  let mut saw_dash = false
  for ch in line {
    if ch == '-' {
      saw_dash = true
    } else if ch != ' ' && ch != '\t' && ch != '\r' {
      return false
    }
  }
  saw_dash
}

///|
fn devicectl_model_platform(model : String) -> String {
  let low = model.to_lower()
  if low.contains("watch") {
    "watchos"
  } else if low.contains("appletv") || low.contains("apple tv") {
    "tvos"
  } else if low.contains("vision") || low.contains("realitydevice") {
    "visionos"
  } else {
    "ios"
  }
}

///|
/// Parses `xcrun devicectl list devices` text output for connected/paired physical Apple devices.
pub fn parse_devicectl_output(raw : String) -> Array[DeviceInfo] {
  let devices : Array[DeviceInfo] = []
  for raw_line in raw.split("\n") {
    let line = raw_line.trim_end(chars="\r\n ").to_owned()
    if line.length() == 0 || is_dash_separator_line(line) {
      continue
    }
    if line.has_prefix("Name ") && line.contains("Identifier") {
      continue
    }
    let cols = split_multi_spaces(line)
    if cols.length() < 3 {
      continue
    }
    let mut id_idx = -1
    let mut device_id = ""
    for i in 1..<cols.length() {
      let (stripped, matched) = strip_devicectl_id_tag(cols[i])
      if matched {
        id_idx = i
        device_id = stripped
        break
      }
    }
    if id_idx < 1 || device_id.length() == 0 {
      continue
    }
    let name = cols[0]
    let raw_state = if id_idx + 1 < cols.length() {
      cols[id_idx + 1].to_lower()
    } else {
      ""
    }
    let model = if id_idx + 2 < cols.length() { cols[id_idx + 2] } else { "" }
    let reality = if id_idx + 3 < cols.length() {
      cols[id_idx + 3].to_lower()
    } else {
      ""
    }
    if reality == "simulated" {
      continue
    }
    if raw_state == "unavailable" || raw_state == "shutdown" {
      continue
    }
    let state = if raw_state == "connected" {
      "ready"
    } else if raw_state.contains("available") {
      "paired"
    } else {
      raw_state
    }
    let platform = devicectl_model_platform(model)
    devices.push({
      id: device_id,
      name: if name.length() > 0 {
        name
      } else {
        device_id
      },
      platform,
      kind: "device",
      state,
      arch: "arm64",
    })
  }
  devices
}

///|
async fn discover_adb_bin(home : String) -> String? {
  if find_in_path("adb") is Some(p) {
    return Some(p)
  }
  let sdk_roots : Array[String] = []
  if non_empty_env("ANDROID_HOME") is Some(v) {
    sdk_roots.push(v)
  }
  if non_empty_env("ANDROID_SDK_ROOT") is Some(v) {
    sdk_roots.push(v)
  }
  sdk_roots.push("/opt/homebrew/share/android-commandlinetools")
  if home.length() > 0 {
    sdk_roots.push(join_path(home, "Library/Android/sdk"))
    sdk_roots.push(join_path(home, "Android/Sdk"))
  }
  for root in sdk_roots {
    let cand = join_path(root, "platform-tools/adb")
    if is_executable_file(cand) {
      return Some(cand)
    }
    if @async.platform is Windows {
      let win_cand = join_path(root, "platform-tools/adb.exe")
      if is_executable_file(win_cand) {
        return Some(win_cand)
      }
    }
  }
  None
}

///|
/// Probes local desktop, web, Android (`adb`), iOS simulators (`simctl`), and Apple physical devices.
pub async fn list_devices() -> Array[DeviceInfo] {
  let out : Array[DeviceInfo] = []
  let host_os = detect_host_os()
  let host_arch = detect_host_arch()
  let home = home_dir()

  out.push({
    id: "\{host_os}-\{host_arch}",
    name: "Local \{host_os_label(host_os)} (\{host_arch})",
    platform: host_os,
    kind: "desktop",
    state: "ready",
    arch: host_arch,
  })

  out.push({
    id: "web",
    name: "Web Browser (WASM/JS)",
    platform: "web",
    kind: "web",
    state: "ready",
    arch: "wasm32",
  })

  let mut android_out : Array[DeviceInfo] = []
  let mut sim_out_list : Array[DeviceInfo] = []
  let mut apple_phys_out : Array[DeviceInfo] = []

  @async.with_task_group(group => {
    group.spawn_bg(() => {
      if discover_adb_bin(home) is Some(adb) {
        let (code, stdout) = run_cmd(adb, ["devices", "-l"])
        if code == 0 {
          let android_devs = parse_adb_devices_output(stdout)
          let resolved : Array[DeviceInfo] = []
          for d in android_devs {
            let arch = if d.arch.length() == 0 && d.state == "ready" {
              let (pcode, pout) = run_cmd(adb, [
                "-s",
                d.id,
                "shell",
                "getprop",
                "ro.product.cpu.abi",
              ])
              if pcode == 0 {
                normalize_android_abi(first_line(pout))
              } else {
                ""
              }
            } else {
              d.arch
            }
            resolved.push({ ..d, arch, })
          }
          android_out = resolved
        }
      }
    })
    if @async.platform is MacOS {
      group.spawn_bg(() => {
        let (sim_code, sim_out) = run_cmd("xcrun", [
          "simctl", "list", "devices", "booted", "-j",
        ])
        if sim_code == 0 {
          let list : Array[DeviceInfo] = []
          for d in parse_simctl_devices_json(sim_out) {
            let arch = if d.arch.length() > 0 { d.arch } else { host_arch }
            list.push({ ..d, arch, })
          }
          sim_out_list = list
        }
      })
      group.spawn_bg(() => {
        let (dev_code, dev_out) = run_cmd("xcrun", [
          "devicectl", "list", "devices", "--timeout", "2",
        ])
        let mut apple_phys : Array[DeviceInfo] = []
        if dev_code == 0 {
          apple_phys = parse_devicectl_output(dev_out)
        }
        if apple_phys.is_empty() {
          if find_in_path("idevice_id") is Some(idevice_bin) {
            let (id_code, id_out) = run_cmd(idevice_bin, ["-l"])
            if id_code == 0 {
              for raw_line in id_out.split("\n") {
                let udid = raw_line.trim().to_owned()
                if udid.length() > 0 {
                  apple_phys.push({
                    id: udid,
                    name: "iOS Device (\{udid})",
                    platform: "ios",
                    kind: "device",
                    state: "ready",
                    arch: "arm64",
                  })
                }
              }
            }
          }
        }
        apple_phys_out = apple_phys
      })
    }
  })

  for batch in [android_out, sim_out_list, apple_phys_out] {
    for d in batch {
      out.push(d)
    }
  }

  out
}

///|
/// Formats discovered devices for human-readable CLI output.
pub fn format_devices_text(devices : Array[DeviceInfo]) -> String {
  if devices.is_empty() {
    return "No devices found.\n"
  }
  let sb = StringBuilder()
  sb.write_string("mx devices (\{devices.length()})\n")
  for d in devices {
    let arch_part = if d.arch.length() > 0 {
      "\{d.platform}/\{d.arch}"
    } else {
      d.platform
    }
    sb.write_string(
      "  [\{d.state}] \{d.id} (\{d.kind}, \{arch_part}) — \{d.name}\n",
    )
  }
  sb.to_string()
}

///|
/// Formats discovered devices as a JSON string.
pub fn format_devices_json(devices : Array[DeviceInfo]) -> String {
  let items : Array[Json] = []
  for d in devices {
    items.push(
      Json::object({
        "id": Json::string(d.id),
        "name": Json::string(d.name),
        "platform": Json::string(d.platform),
        "kind": Json::string(d.kind),
        "state": Json::string(d.state),
        "arch": Json::string(d.arch),
      }),
    )
  }
  Json::object({
    "count": Json::number(devices.length().to_double()),
    "devices": Json::array(items),
  }).stringify(indent=2)
}
