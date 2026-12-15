///|
/// Supported cross-compilation target triples for `mbt-xtool`.
#derive(Eq, Debug)
pub(all) enum TargetTriple {
  MacosArm64
  MacosX86_64
  IosArm64
  IosSimArm64
  AndroidArm64
  AndroidX86_64
  LinuxX86_64
  LinuxArm64
  WindowsX86_64
  WindowsArm64
  Web
  Workerd
  Node
  Bun
  Hermes
  Tsn
}

///|
pub impl Show for TargetTriple with fn output(self, logger) {
  logger.write_string(target_id(self))
}

///|
/// Parses a target identifier or common alias into a `TargetTriple`.
pub fn parse_target(s : String) -> TargetTriple? {
  let norm = s.trim().to_owned().to_lower()
  match norm {
    "macos-arm64" | "macos_arm64" | "darwin-arm64" => Some(MacosArm64)
    "macos-x86_64" | "macos_x86_64" | "macos-x64" | "darwin-x86_64" =>
      Some(MacosX86_64)
    "ios-arm64" | "ios_arm64" | "ios" => Some(IosArm64)
    "ios-sim-arm64" | "ios_sim_arm64" | "ios-sim" | "iphonesimulator-arm64" =>
      Some(IosSimArm64)
    "android-arm64" | "android_arm64" | "android-arm64-v8a" | "android" =>
      Some(AndroidArm64)
    "android-x86_64" | "android_x86_64" | "android-x64" => Some(AndroidX86_64)
    "linux-x86_64" | "linux_x86_64" | "linux-x64" | "linux" => Some(LinuxX86_64)
    "linux-arm64" | "linux_arm64" | "linux-aarch64" => Some(LinuxArm64)
    "windows-x86_64"
    | "windows_x86_64"
    | "win32-x86_64"
    | "windows-x64"
    | "windows" => Some(WindowsX86_64)
    "windows-arm64" | "windows_arm64" | "win32-arm64" | "windows-aarch64" =>
      Some(WindowsArm64)
    "web" | "browser" | "wasm" => Some(Web)
    "workerd" | "cloudflare" | "cf-worker" | "worker" => Some(Workerd)
    "node" | "nodejs" => Some(Node)
    "bun" => Some(Bun)
    "hermes" | "hbc" => Some(Hermes)
    "tsn" => Some(Tsn)
    "js" => Some(Web)
    _ => None
  }
}

///|
/// Returns the canonical hyphenated identifier for a target triple.
pub fn target_id(t : TargetTriple) -> String {
  match t {
    MacosArm64 => "macos-arm64"
    MacosX86_64 => "macos-x86_64"
    IosArm64 => "ios-arm64"
    IosSimArm64 => "ios-sim-arm64"
    AndroidArm64 => "android-arm64"
    AndroidX86_64 => "android-x86_64"
    LinuxX86_64 => "linux-x86_64"
    LinuxArm64 => "linux-arm64"
    WindowsX86_64 => "windows-x86_64"
    WindowsArm64 => "windows-arm64"
    Web => "web"
    Workerd => "workerd"
    Node => "node"
    Bun => "bun"
    Hermes => "hermes"
    Tsn => "tsn"
  }
}

///|
/// Returns true if the target executes on a JavaScript / Web runtime.
pub fn is_js_target(t : TargetTriple) -> Bool {
  match t {
    Web | Workerd | Node | Bun | Hermes | Tsn => true
    _ => false
  }
}

///|
/// Returns the platform family (`"macos"`, `"ios"`, `"android"`, `"linux"`,
/// `"windows"`, `"web"`, `"workerd"`, `"node"`, `"bun"`, `"hermes"`, or `"tsn"`).
pub fn target_family(t : TargetTriple) -> String {
  match t {
    MacosArm64 | MacosX86_64 => "macos"
    IosArm64 | IosSimArm64 => "ios"
    AndroidArm64 | AndroidX86_64 => "android"
    LinuxX86_64 | LinuxArm64 => "linux"
    WindowsX86_64 | WindowsArm64 => "windows"
    Web => "web"
    Workerd => "workerd"
    Node => "node"
    Bun => "bun"
    Hermes => "hermes"
    Tsn => "tsn"
  }
}

///|
/// Returns the default `-dumpmachine` triple reported to `moon` for this target.
pub fn target_dumpmachine(t : TargetTriple) -> String {
  match t {
    MacosArm64 => "arm64-apple-macos14.0"
    MacosX86_64 => "x86_64-apple-macos14.0"
    IosArm64 => "arm64-apple-ios17.0"
    IosSimArm64 => "arm64-apple-ios17.0-simulator"
    AndroidArm64 => "aarch64-unknown-linux-android26"
    AndroidX86_64 => "x86_64-unknown-linux-android26"
    LinuxX86_64 => "x86_64-unknown-linux-gnu"
    LinuxArm64 => "aarch64-unknown-linux-gnu"
    WindowsX86_64 => "x86_64-pc-windows-msvc"
    WindowsArm64 => "aarch64-pc-windows-msvc"
    Web => "wasm32-unknown-unknown"
    Workerd | Node | Bun | Hermes | Tsn => "js-unknown-unknown"
  }
}

///|
/// Returns the normalized architecture name (`"arm64"`, `"x86_64"`, `"wasm32"`, or `"js"`).
pub fn target_arch(t : TargetTriple) -> String {
  match t {
    MacosArm64
    | IosArm64
    | IosSimArm64
    | AndroidArm64
    | LinuxArm64
    | WindowsArm64 => "arm64"
    MacosX86_64 | AndroidX86_64 | LinuxX86_64 | WindowsX86_64 => "x86_64"
    Web => "wasm32"
    Workerd | Node | Bun | Hermes | Tsn => "js"
  }
}
