///|
/// Declarative CLI specification for `mx` built on MoonBit's official
/// `moonbitlang/core/argparse` library.

///|
fn m_flag(m : @argparse.Matches, name : String) -> Bool {
  m.flags.get(name).unwrap_or(false)
}

///|
fn m_count(m : @argparse.Matches, name : String) -> Int32 {
  m.flag_counts.get(name).unwrap_or(0)
}

///|
fn m_opt(m : @argparse.Matches, name : String) -> String {
  match m.values.get(name) {
    Some(arr) if arr.length() > 0 => arr[arr.length() - 1]
    _ => ""
  }
}

///|
fn m_opt_some(m : @argparse.Matches, name : String) -> String? {
  let v = m_opt(m, name)
  if v.is_empty() {
    None
  } else {
    Some(v)
  }
}

///|
fn m_opts(m : @argparse.Matches, name : String) -> Array[String] {
  match m.values.get(name) {
    Some(arr) => arr
    None => []
  }
}

///|
pub fn build_cli_command(prog_name~ : String = "mx") -> @argparse.Command {
  let ver_str = "\{prog_name} \{@Xtool.version()} (core: \{@CoreFfi.core_version()})"
  @argparse.Command(
    prog_name,
    about="Cross-platform MoonBit native build, check, inspect & packaging CLI",
    version=ver_str,
    arg_required_else_help=true,
    subcommand_required=true,
    flags=[
      @argparse.FlagArg(
        "json",
        about="Emit machine-readable JSON output",
        global=true,
      ),
      @argparse.FlagArg(
        "quiet",
        short='q',
        about="Suppress non-essential progress output",
        global=true,
      ),
      @argparse.FlagArg(
        "verbose",
        short='v',
        action=Count,
        about="Increase diagnostic verbosity (-v, -vv)",
        global=true,
      ),
      @argparse.FlagArg(
        "no-color",
        about="Disable ANSI color output (also respects NO_COLOR)",
        global=true,
      ),
    ],
    subcommands=[
      @argparse.Command(
        "doctor",
        about="Inspect host toolchains, MOON_WORK & SDK readiness",
        options=[
          @argparse.OptionArg(
            "target",
            short='t',
            about="Filter diagnostics for a target triple (e.g. ios-arm64, linux-x86_64)",
          ),
        ],
      ),
      @argparse.Command(
        "check",
        about="Pre-flight manifest, lifecycle (iOS SceneDelegate, TCC, ELF, WinUI3) & bundle audit",
        flags=[
          @argparse.FlagArg(
            "strict",
            about="Treat warnings as errors (non-zero exit code)",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "target",
            short='t',
            about="Filter checks to a platform/target (macos, ios, android, linux, windows)",
          ),
          @argparse.OptionArg(
            "project",
            short='C',
            about="Project directory containing mx.jsonc",
          ),
          @argparse.OptionArg(
            "manifest",
            short='m',
            about="Explicit path to mx.jsonc",
          ),
          @argparse.OptionArg(
            "out",
            short='o',
            about="Packaged artifact directory to audit (default: dist)",
          ),
          @argparse.OptionArg(
            "variant",
            about="Apply named [variant.<name>] overlay from mx.jsonc",
          ),
        ],
      ),
      @argparse.Command(
        "inspect",
        about="Inspect .app/.apk/.aab/.ipa/.zip/.msix/.deb/.rpm/.AppImage/.dmg/.pkg/.tar.gz/.mobileprovision/.plist/.desktop/.xml/AXML/ELF/Mach-O/PE or convert XML <-> bplist00",
        options=[
          @argparse.OptionArg(
            "to-xml",
            about="Convert input property list to XML plist at <path>",
            conflicts_with=["to-binary"],
          ),
          @argparse.OptionArg(
            "to-binary",
            about="Convert input property list to Apple binary bplist00 at <path>",
            conflicts_with=["to-xml"],
          ),
        ],
        positionals=[
          @argparse.PositionArg(
            "path",
            about="File or .app bundle path to inspect",
            num_args=@argparse.ValueRange::single(),
          ),
        ],
      ),
      @argparse.Command(
        "devices",
        about="List connected/ready targets (host, Android ADB, iOS Sim/usbmuxd, Web)",
      ),
      @argparse.Command(
        "sdk",
        about="Inspect or install cross-platform SDKs/sysroots",
        default_subcommand="list",
        subcommands=[
          @argparse.Command(
            "list",
            about="List installed and cached cross-platform SDKs/sysroots",
          ),
          @argparse.Command(
            "extract-xcode",
            about="Extract Darwin .tbd sysroot locally from Xcode.xip",
            flags=[
              @argparse.FlagArg(
                "slim",
                about="Extract slim sysroot (default)",
                conflicts_with=["full"],
              ),
              @argparse.FlagArg("full", about="Extract full Xcode SDK tree", conflicts_with=[
                "slim",
              ]),
            ],
            options=[
              @argparse.OptionArg(
                "out",
                short='o',
                about="Output directory for extracted SDK",
              ),
            ],
            positionals=[
              @argparse.PositionArg(
                "xip",
                about="Path to Xcode.xip archive",
                num_args=@argparse.ValueRange::single(),
              ),
            ],
          ),
          @argparse.Command(
            "install",
            about="Install Linux ELF stubs, AppImage runtime, Windows MSVC SDK (xwin), or Windows App SDK",
            arg_required_else_help=true,
            subcommand_required=true,
            subcommands=[
              @argparse.Command(
                "linux-stubs",
                about="Generate <500KB Linux ELF .so micro-stubs via llvm-ifs",
                options=[
                  @argparse.OptionArg(
                    "mbt-linux",
                    about="Path to mbt-linux repository containing headers/ABI defs",
                    required=true,
                  ),
                  @argparse.OptionArg(
                    "arch",
                    about="Target architecture (x86_64 or aarch64)",
                    default_values=["x86_64"],
                  ),
                  @argparse.OptionArg(
                    "out",
                    short='o',
                    about="Destination directory for generated stubs",
                  ),
                ],
              ),
              @argparse.Command(
                "windows",
                about="Download and splat Windows MSVC CRT/SDK sysroot via xwin",
                flags=[
                  @argparse.FlagArg(
                    "accept-ms-license",
                    about="Accept Microsoft Visual Studio / Windows SDK license terms",
                  ),
                ],
                options=[
                  @argparse.OptionArg(
                    "arch",
                    about="Target architecture (x86_64 or arm64)",
                    default_values=["x86_64"],
                  ),
                  @argparse.OptionArg(
                    "out",
                    short='o',
                    about="Destination directory for xwin splat",
                  ),
                ],
              ),
              @argparse.Command(
                "winappsdk",
                about="Download single-arch Windows App SDK (WinUI 3) runtime from NuGet",
                disable_version_flag=true,
                flags=[
                  @argparse.FlagArg(
                    "accept-ms-license",
                    about="Accept Microsoft Windows App SDK license terms",
                  ),
                ],
                options=[
                  @argparse.OptionArg(
                    "version",
                    about="Windows App SDK version line",
                    default_values=["1.8"],
                  ),
                  @argparse.OptionArg(
                    "arch",
                    about="Target architecture (x64 or arm64)",
                    default_values=["x64"],
                  ),
                  @argparse.OptionArg(
                    "out",
                    short='o',
                    about="Destination cache directory",
                  ),
                  @argparse.OptionArg(
                    "source",
                    about="Custom NuGet/MSIX source URL override",
                  ),
                ],
              ),
              @argparse.Command(
                "appimage-runtime",
                about="Download official AppImage ELF type2-runtime for self-executing Linux AppImages",
                options=[
                  @argparse.OptionArg(
                    "arch",
                    about="Target architecture (x86_64 or aarch64)",
                    default_values=["x86_64"],
                  ),
                  @argparse.OptionArg(
                    "out",
                    short='o',
                    about="Destination cache directory",
                  ),
                  @argparse.OptionArg(
                    "url",
                    about="Custom runtime binary download URL override",
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
      @argparse.Command(
        "new",
        about="Scaffold a new cross-platform MoonBit app with mx.jsonc",
        options=[
          @argparse.OptionArg("name", about="Display name of the application"),
          @argparse.OptionArg("slug", about="URL/binary-safe executable slug"),
          @argparse.OptionArg("id", about="Reverse-DNS bundle/application ID"),
        ],
        positionals=[
          @argparse.PositionArg(
            "dir",
            about="Target directory to create",
            num_args=@argparse.ValueRange::single(),
          ),
        ],
      ),
      @argparse.Command(
        "build",
        about="Cross-compile targets into isolated _build/xtool/<triple>",
        flags=[
          @argparse.FlagArg("release", about="Build in release mode"),
          @argparse.FlagArg(
            "size",
            about="Optimize for minimum binary size (-Os, implies --release)",
          ),
          @argparse.FlagArg(
            "no-ccache",
            about="Disable inner ccache wrapper during C compilation",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "target",
            short='t',
            about="Comma-separated target triples (default: host target)",
          ),
          @argparse.OptionArg(
            "project",
            short='C',
            about="Project directory containing mx.jsonc",
          ),
          @argparse.OptionArg(
            "manifest",
            short='m',
            about="Explicit path to mx.jsonc",
          ),
          @argparse.OptionArg(
            "variant",
            about="Apply named [variant.<name>] overlay from mx.jsonc",
          ),
          @argparse.OptionArg(
            "stub-lib",
            action=Append,
            about="Override Linux ELF stub library directory (repeatable)",
          ),
        ],
      ),
      @argparse.Command(
        "pack",
        about="Build & pack (.app/.ipa, .apk, .deb/.rpm/.AppImage, .zip/.msix, web)",
        flags=[
          @argparse.FlagArg("release", about="Build and pack in release mode"),
          @argparse.FlagArg(
            "size",
            about="Optimize for minimum binary size (-Os, implies --release)",
          ),
          @argparse.FlagArg(
            "skip-codesign",
            about="Skip Apple code signing step",
          ),
          @argparse.FlagArg(
            "no-strip",
            about="Keep debug symbols inside the packaged binary",
            conflicts_with=["strip"],
          ),
          @argparse.FlagArg(
            "keep-symbols",
            about="Alias for --no-strip",
            conflicts_with=["strip"],
            hidden=true,
          ),
          @argparse.FlagArg(
            "strip",
            about="Force symbol stripping (with sidecar symbols) even in debug mode",
            conflicts_with=["no-strip", "keep-symbols"],
          ),
          @argparse.FlagArg(
            "no-ccache",
            about="Disable inner ccache wrapper during C compilation",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "target",
            short='t',
            about="Comma-separated target triples, macos-universal, or android-universal (default: host target)",
          ),
          @argparse.OptionArg(
            "format",
            short='f',
            about="Output package format (app, dmg, pkg, ipa, apk, aab, deb, rpm, appimage, tar.gz, zip, msix, web)",
          ),
          @argparse.OptionArg(
            "project",
            short='C',
            about="Project directory containing mx.jsonc",
          ),
          @argparse.OptionArg(
            "manifest",
            short='m',
            about="Explicit path to mx.jsonc",
          ),
          @argparse.OptionArg(
            "out",
            short='o',
            about="Output directory for packed artifacts (default: dist)",
          ),
          @argparse.OptionArg(
            "variant",
            about="Apply named [variant.<name>] overlay from mx.jsonc",
          ),
          @argparse.OptionArg(
            "stub-lib",
            action=Append,
            about="Override Linux ELF stub library directory (repeatable)",
          ),
        ],
      ),
      @argparse.Command(
        "inject",
        about="Assemble Holt Model-B shell + boot.json/.jsbundle/addons",
        disable_version_flag=true,
        flags=[
          @argparse.FlagArg(
            "embed-trailer",
            about="Embed HOLTHBC1 16 KiB binary trailer into the shell executable",
          ),
          @argparse.FlagArg("skip-codesign", about="Skip Apple code signing"),
        ],
        options=[
          @argparse.OptionArg(
            "shell",
            about="Path to prebuilt native shell binary",
            required=true,
          ),
          @argparse.OptionArg(
            "target",
            short='t',
            about="Target OS or triple (macos, ios, linux, windows, android)",
            required=true,
          ),
          @argparse.OptionArg(
            "name",
            about="Application display name",
            required=true,
          ),
          @argparse.OptionArg("slug", about="Executable/archive slug"),
          @argparse.OptionArg(
            "id",
            about="Bundle/application identifier",
            required=true,
          ),
          @argparse.OptionArg("version", about="Application version", default_values=[
            "0.1.0",
          ]),
          @argparse.OptionArg(
            "boot",
            about="Path to boot.json manifest",
            required=true,
          ),
          @argparse.OptionArg("jsbundle", about="Path to Hermes/JS bundle file"),
          @argparse.OptionArg("hbc-map", about="Path to HBC source map file"),
          @argparse.OptionArg(
            "addon",
            action=Append,
            about="Native addon pair <src_path:name> (repeatable)",
          ),
          @argparse.OptionArg("out", short='o', about="Output directory", default_values=[
            "dist/holt",
          ]),
          @argparse.OptionArg("icon", about="Path to 1024x1024 PNG app icon"),
          @argparse.OptionArg(
            "format",
            short='f',
            about="Package format override",
          ),
          @argparse.OptionArg(
            "winappsdk-dir",
            about="Explicit Windows App SDK runtime directory",
          ),
          @argparse.OptionArg(
            "winappsdk-mode",
            about="WinUI 3 runtime mode (self-contained, framework, framework-bootstrap)",
            default_values=["self-contained"],
          ),
          @argparse.OptionArg(
            "winappsdk-profile",
            about="WinUI 3 file profile (ui or full)",
            default_values=["ui"],
          ),
        ],
      ),
      @argparse.Command(
        "dev",
        about="Watch sources and rebuild/repack incrementally",
        flags=[
          @argparse.FlagArg(
            "once",
            about="Perform a single build/pack pass and exit",
          ),
          @argparse.FlagArg(
            "no-run",
            about="Rebuild and repack on change without launching/restarting the app",
          ),
          @argparse.FlagArg("release", about="Run dev loop in release mode"),
        ],
        options=[
          @argparse.OptionArg(
            "target",
            short='t',
            about="Target triple to watch (default: host target)",
          ),
          @argparse.OptionArg(
            "device",
            short='d',
            about="Target simulator/emulator/device ID for live restart",
          ),
          @argparse.OptionArg(
            "project",
            short='C',
            about="Project directory containing mx.jsonc",
          ),
          @argparse.OptionArg(
            "manifest",
            short='m',
            about="Explicit path to mx.jsonc",
          ),
          @argparse.OptionArg(
            "variant",
            about="Apply a [variant.<name>] overlay from mx.jsonc",
          ),
          @argparse.OptionArg(
            "poll-ms",
            about="Filesystem poll interval in milliseconds",
            default_values=["500"],
          ),
        ],
      ),
      @argparse.Command(
        "sign",
        about="Cross-platform Apple signing/notarization, Windows Authenticode & Linux GPG signing",
        flags=[
          @argparse.FlagArg(
            "verify",
            about="Verify Apple signature and LC_BUILD_VERSION without re-signing",
          ),
          @argparse.FlagArg(
            "hardened",
            about="Enable macOS hardened runtime flag",
          ),
          @argparse.FlagArg(
            "notarize",
            about="Submit Apple artifact to xcrun notarytool and staple ticket",
          ),
          @argparse.FlagArg(
            "no-staple",
            about="Skip xcrun stapler staple after notarization",
          ),
          @argparse.FlagArg(
            "win",
            about="Sign a Windows .exe/.dll/.msix using Authenticode (signtool/osslsigncode/HSM)",
          ),
          @argparse.FlagArg(
            "gpg",
            about="Sign a Linux .deb/.rpm/.tar.gz/.AppImage package with GPG",
          ),
          @argparse.FlagArg(
            "detached",
            about="Always produce a detached ASCII-armored .asc GPG signature",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "p12",
            about="PKCS#12 (.p12 / .pfx) signing identity file (or MX_APPLE_P12 / MX_WINDOWS_CERT_PATH)",
          ),
          @argparse.OptionArg(
            "password",
            about="Password for .p12 / .pfx archive (prefer MX_APPLE_P12_PASSWORD / MX_WINDOWS_CERT_PASSWORD env vars)",
          ),
          @argparse.OptionArg(
            "cert-sha1",
            about="Windows Certificate Store SHA-1 thumbprint for signtool /sha1 (or MX_WINDOWS_CERT_SHA1)",
          ),
          @argparse.OptionArg(
            "cert-pem",
            about="PEM certificate path (or MX_APPLE_CERT_PEM)",
          ),
          @argparse.OptionArg(
            "key-pem",
            about="PEM private key path (or MX_APPLE_KEY_PEM)",
          ),
          @argparse.OptionArg("entitlements", about="Entitlements plist path"),
          @argparse.OptionArg(
            "identifier",
            about="Code signing identifier override",
            allow_hyphen_values=true,
          ),
          @argparse.OptionArg(
            "keychain-profile",
            about="Apple notarytool Keychain profile name (or MX_NOTARY_PROFILE)",
          ),
          @argparse.OptionArg(
            "notary-key",
            about="App Store Connect API .p8 key path (or MX_NOTARY_KEY)",
          ),
          @argparse.OptionArg(
            "notary-key-id",
            about="App Store Connect API key ID (or MX_NOTARY_KEY_ID)",
          ),
          @argparse.OptionArg(
            "notary-issuer",
            about="App Store Connect API issuer UUID (or MX_NOTARY_ISSUER)",
          ),
          @argparse.OptionArg(
            "sign-command",
            about="Custom Windows HSM signing command template with %1 placeholder (or MX_WINDOWS_SIGN_COMMAND)",
          ),
          @argparse.OptionArg(
            "tsa",
            action=Append,
            about="RFC 3161 timestamp authority URL (repeatable; defaults to DigiCert/Sectigo/GlobalSign failover)",
          ),
          @argparse.OptionArg(
            "gpg-key",
            about="GPG key ID / fingerprint for Linux package signing (or MX_GPG_KEY)",
          ),
        ],
        positionals=[
          @argparse.PositionArg(
            "artifact",
            about="Apple .app/.dmg/.pkg, Windows .exe/.dll/.msix, or Linux .deb/.rpm/.AppImage",
            num_args=@argparse.ValueRange::single(),
          ),
        ],
      ),
      @argparse.Command(
        "run",
        about="Build, pack, and launch on desktop / iOS Simulator & Device / Android",
        flags=[
          @argparse.FlagArg("release", about="Build and run in release mode"),
          @argparse.FlagArg(
            "size",
            about="Optimize for minimum binary size (-Os, implies --release)",
          ),
          @argparse.FlagArg("skip-codesign", about="Skip Apple code signing"),
          @argparse.FlagArg(
            "no-strip",
            about="Keep debug symbols inside the packaged binary",
            conflicts_with=["strip"],
          ),
          @argparse.FlagArg(
            "keep-symbols",
            about="Alias for --no-strip",
            conflicts_with=["strip"],
            hidden=true,
          ),
          @argparse.FlagArg(
            "strip",
            about="Force symbol stripping even in debug mode",
            conflicts_with=["no-strip", "keep-symbols"],
          ),
          @argparse.FlagArg("no-ccache", about="Disable inner ccache wrapper"),
        ],
        options=[
          @argparse.OptionArg(
            "target",
            short='t',
            about="Target triple (default: host target)",
          ),
          @argparse.OptionArg(
            "device",
            short='d',
            about="Target device ID / Simulator UDID / ADB serial",
          ),
          @argparse.OptionArg(
            "format",
            short='f',
            about="Package format override",
          ),
          @argparse.OptionArg(
            "project",
            short='C',
            about="Project directory containing mx.jsonc",
          ),
          @argparse.OptionArg(
            "manifest",
            short='m',
            about="Explicit path to mx.jsonc",
          ),
          @argparse.OptionArg(
            "out",
            short='o',
            about="Output directory for packed artifacts",
          ),
          @argparse.OptionArg(
            "variant",
            about="Apply named [variant.<name>] overlay from mx.jsonc",
          ),
          @argparse.OptionArg(
            "stub-lib",
            action=Append,
            about="Linux ELF stub library directory (repeatable)",
          ),
        ],
        positionals=[
          @argparse.PositionArg(
            "app-args",
            about="Arguments forwarded to the launched app (after `--`)",
            num_args=@argparse.ValueRange(lower=0),
            allow_hyphen_values=true,
          ),
        ],
      ),
      @argparse.Command(
        "symbolize",
        about="Symbolize Android/Linux/Apple crash backtraces",
        options=[
          @argparse.OptionArg(
            "binary",
            short='b',
            about="Unstripped binary or .dSYM path for address resolution",
            required=true,
          ),
          @argparse.OptionArg(
            "symbolizer",
            about="Explicit llvm-symbolizer or atos binary path",
          ),
        ],
        positionals=[
          @argparse.PositionArg(
            "crash-log",
            about="Crash log file path",
            num_args=@argparse.ValueRange::single(),
          ),
        ],
      ),
      @argparse.Command(
        "cap-gen",
        about="Generate opraying/caps SessionScope MoonBit allowlist from mx.jsonc",
        options=[
          @argparse.OptionArg(
            "manifest",
            short='m',
            about="Path to mx.jsonc (default: ./mx.jsonc)",
          ),
          @argparse.OptionArg(
            "out",
            short='o',
            about="Output .mbt file path (prints to stdout if omitted)",
          ),
        ],
      ),
      @argparse.Command(
        "linux-stubs",
        about="Generate <500KB ELF .so micro-stubs via llvm-ifs",
        options=[
          @argparse.OptionArg(
            "mbt-linux",
            about="Path to mbt-linux repository",
            required=true,
          ),
          @argparse.OptionArg(
            "out",
            short='o',
            about="Output directory for ELF stubs",
            required=true,
          ),
          @argparse.OptionArg(
            "arch",
            about="Target architecture (x86_64 or aarch64)",
            default_values=["x86_64"],
          ),
        ],
      ),
      @argparse.Command(
        "css",
        about="Bundle (@import), lower, and minify CSS with embedded Lightning CSS",
        flags=[
          @argparse.FlagArg(
            "minify",
            about="Minify CSS output (default)",
            conflicts_with=["no-minify"],
          ),
          @argparse.FlagArg(
            "no-minify",
            about="Preserve whitespace and skip minification",
            conflicts_with=["minify"],
          ),
          @argparse.FlagArg(
            "bundle",
            about="Resolve and inline @import stylesheets (default)",
            conflicts_with=["no-bundle"],
          ),
          @argparse.FlagArg(
            "no-bundle",
            about="Disable @import bundling",
            conflicts_with=["bundle"],
          ),
          @argparse.FlagArg(
            "sourcemap",
            about="Write .css.map alongside -o/--out (or return inline in --json)",
          ),
        ],
        options=[
          @argparse.OptionArg(
            "out",
            short='o',
            about="Output CSS file path (prints to stdout if omitted)",
          ),
          @argparse.OptionArg(
            "targets",
            action=Append,
            about="Browserslist target query (repeatable or comma-separated, e.g. 'chrome >= 100, safari >= 15')",
          ),
        ],
        positionals=[
          @argparse.PositionArg(
            "input",
            about="Input CSS file path",
            num_args=@argparse.ValueRange::single(),
          ),
        ],
      ),
      @argparse.Command("version", about="Show mx and libxtool_core versions"),
    ],
  )
}
