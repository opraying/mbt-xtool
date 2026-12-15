///|
test "argparse CLI help, version, and nested subcommand help" {
  let cmd = build_cli_command()
  guard cmd.parse_outcome(argv=["--help"]) is Help(root_help) else {
    fail("expected root help")
  }
  assert_true(root_help.contains("inspect"))
  assert_true(root_help.contains("check"))

  guard cmd.parse_outcome(argv=["help", "pack"]) is Help(pack_help) else {
    fail("expected pack help")
  }
  assert_true(pack_help.contains("--no-strip"))

  guard cmd.parse_outcome(argv=["sdk", "install", "winappsdk", "--help"])
    is Help(sdk_help) else {
    fail("expected nested winappsdk help")
  }
  assert_true(sdk_help.contains("--accept-ms-license"))

  guard cmd.parse_outcome(argv=["--version"]) is Version(ver) else {
    fail("expected version")
  }
  assert_true(ver.has_prefix("mx "))
}

///|
test "argparse CLI parses --opt=value, global -vv, repeatable --addon, and conflicts" {
  let cmd = build_cli_command()
  guard cmd.parse_outcome(argv=[
      "-v", "build", "-t=macos-arm64,linux-arm64", "--release", "--size", "-v", "--json",
    ])
    is Parsed(m) else {
    fail("expected parsed build")
  }
  assert_eq(m_count(m, "verbose"), 2)
  assert_eq(m_flag(m, "json"), true)
  guard m.subcommand is Some(("build", sub)) else { fail("expected build sub") }
  assert_eq(m_opt(sub, "target"), "macos-arm64,linux-arm64")
  assert_eq(m_flag(sub, "release"), true)
  assert_eq(m_flag(sub, "size"), true)

  // Conflict rejection: --to-xml vs --to-binary
  assert_true(
    cmd.parse_outcome(argv=[
      "inspect", "Info.plist", "--to-xml", "a", "--to-binary", "b",
    ])
    is Failed(_),
  )

  // Conflict rejection: --strip vs --no-strip
  assert_true(
    cmd.parse_outcome(argv=["pack", "--strip", "--no-strip"]) is Failed(_),
  )

  // Repeatable --addon and app --version option on inject
  guard cmd.parse_outcome(argv=[
      "inject", "--shell", "s", "-t", "macos", "--name", "App", "--id", "com.a.b",
      "--version", "2.0.0", "--boot", "b.json", "--addon", "a.dylib:a", "--addon",
      "b.dylib:b",
    ])
    is Parsed(inj) else {
    fail("expected parsed inject")
  }
  guard inj.subcommand is Some(("inject", isub)) else {
    fail("expected inject")
  }
  assert_eq(m_opt(isub, "version"), "2.0.0")
  assert_eq(m_opts(isub, "addon"), ["a.dylib:a", "b.dylib:b"])
}

///|
test "argparse CLI supports run `--` pass-through, sdk default subcommand, and typo suggestions" {
  let cmd = build_cli_command()
  guard cmd.parse_outcome(argv=[
      "run", "-t", "macos-arm64", "--release", "--", "--smoke-test", "--quit-after",
      "3000",
    ])
    is Parsed(rm) else {
    fail("expected parsed run")
  }
  guard rm.subcommand is Some(("run", rsub)) else { fail("expected run sub") }
  assert_eq(m_opt(rsub, "target"), "macos-arm64")
  assert_eq(m_opts(rsub, "app-args"), ["--smoke-test", "--quit-after", "3000"])

  // `mx sdk` defaults to `list`
  guard cmd.parse_outcome(argv=["sdk", "--json"]) is Parsed(sm) else {
    fail("expected parsed sdk")
  }
  assert_eq(m_flag(sm, "json"), true)
  guard sm.subcommand is Some(("sdk", ssub)) else { fail("expected sdk sub") }
  assert_true(ssub.subcommand is Some(("list", _)))

  // Typo suggestion: `mx chek` -> suggests `check`
  guard cmd.parse_outcome(argv=["chek"]) is Failed(err) else {
    fail("expected typo failure")
  }
  assert_true("\{err}".contains("check"))
}

///|
test "CliLogger respects NO_COLOR, --no-color, CLICOLOR_FORCE, and --json" {
  assert_eq(detect_color_enabled(false, false, Map([])), true)
  assert_eq(detect_color_enabled(true, false, Map([])), false)
  assert_eq(detect_color_enabled(false, true, Map([])), false)
  assert_eq(detect_color_enabled(false, false, { "NO_COLOR": "1" }), false)
  assert_eq(detect_color_enabled(false, false, { "CLICOLOR": "0" }), false)
  assert_eq(detect_color_enabled(false, false, { "TERM": "dumb" }), false)
  assert_eq(
    detect_color_enabled(false, false, {
      "NO_COLOR": "1",
      "CLICOLOR_FORCE": "1",
    }),
    true,
  )
}

///|
test "argparse CLI parses --variant, --notarize, and --win Authenticode options" {
  let cmd = build_cli_command()
  guard cmd.parse_outcome(argv=[
      "pack", "-t", "macos-arm64", "-f", "dmg", "--variant", "beta", "--release",
    ])
    is Parsed(pm) else {
    fail("expected parsed pack dmg + variant")
  }
  guard pm.subcommand is Some(("pack", psub)) else { fail("expected pack sub") }
  assert_eq(m_opt(psub, "format"), "dmg")
  assert_eq(m_opt(psub, "variant"), "beta")

  guard cmd.parse_outcome(argv=[
      "sign", "App.dmg", "--notarize", "--keychain-profile", "notary-ci", "--no-staple",
    ])
    is Parsed(nm) else {
    fail("expected parsed sign --notarize")
  }
  guard nm.subcommand is Some(("sign", nsub)) else { fail("expected sign sub") }
  assert_eq(m_flag(nsub, "notarize"), true)
  assert_eq(m_flag(nsub, "no-staple"), true)
  assert_eq(m_opt(nsub, "keychain-profile"), "notary-ci")

  guard cmd.parse_outcome(argv=[
      "sign", "app.exe", "--win", "--p12", "cert.pfx", "--cert-sha1", "AABBCCDD",
      "--tsa", "http://tsa1", "--tsa", "http://tsa2",
    ])
    is Parsed(wm) else {
    fail("expected parsed sign --win")
  }
  guard wm.subcommand is Some(("sign", wsub)) else { fail("expected sign sub") }
  assert_eq(m_flag(wsub, "win"), true)
  assert_eq(m_opt(wsub, "cert-sha1"), "AABBCCDD")
  assert_eq(m_opts(wsub, "tsa"), ["http://tsa1", "http://tsa2"])
}

///|
test "CLI formatter helpers and new sdk/sign subcommands work cleanly" {
  assert_eq(format_duration_ms(84L), "84ms")
  assert_eq(format_duration_ms(1420L), "1.42s")
  assert_eq(format_duration_ms(78_000L), "1m 18s")
  assert_eq(format_bytes(512L), "512 B")
  assert_eq(format_bytes(2048L), "2.0 KB")
  assert_eq(format_bytes(3L * 1024L * 1024L), "3.0 MB")
  assert_eq(
    unwrap_error_envelope("XtoolError(Build failed\nline 2)"),
    "Build failed\nline 2",
  )
  assert_eq(
    count_compiler_warnings(
      "foo.c:1: warning: unused\nbar.c:2: Warning: cast\n2 warnings generated.\n",
    ),
    2,
  )

  let cmd = build_cli_command()
  guard cmd.parse_outcome(argv=[
      "sdk", "install", "appimage-runtime", "--arch", "aarch64",
    ])
    is Parsed(am) else {
    fail("expected parsed sdk install appimage-runtime")
  }
  guard am.subcommand is Some(("sdk", ssub)) else { fail("expected sdk") }
  guard ssub.subcommand is Some(("install", isub)) else {
    fail("expected install")
  }
  guard isub.subcommand is Some(("appimage-runtime", rsub)) else {
    fail("expected appimage-runtime")
  }
  assert_eq(m_opt(rsub, "arch"), "aarch64")

  guard cmd.parse_outcome(argv=[
      "sign", "pkg.deb", "--gpg", "--gpg-key", "DEADBEEF", "--detached",
    ])
    is Parsed(gm) else {
    fail("expected parsed sign --gpg")
  }
  guard gm.subcommand is Some(("sign", gsub)) else { fail("expected sign") }
  assert_eq(m_flag(gsub, "gpg"), true)
  assert_eq(m_flag(gsub, "detached"), true)
  assert_eq(m_opt(gsub, "gpg-key"), "DEADBEEF")

  // Ensure `--json` after `--` pass-through separator is ignored
  assert_eq(has_cli_flag_before_sep(["--json", "build"], "--json"), true)
  assert_eq(
    has_cli_flag_before_sep(["run", "--", "--json", "--no-color"], "--json"),
    false,
  )
  assert_eq(
    has_cli_flag_before_sep(["run", "--no-color", "--", "--json"], "--no-color"),
    true,
  )

  // Verify trailing separator stripping for `mx sign --notarize MyApp.app/`
  assert_eq(strip_trailing_path_seps("dist/MyApp.app///"), "dist/MyApp.app")
  assert_eq(strip_trailing_path_seps("/"), "/")

  // Verify `mx dev --variant beta --no-run -d emulator-5554` parses cleanly
  guard cmd.parse_outcome(argv=[
      "dev", "--variant", "beta", "--once", "--no-run", "-d", "emulator-5554",
    ])
    is Parsed(dm) else {
    fail("expected parsed dev --variant --no-run -d")
  }
  guard dm.subcommand is Some(("dev", dsub)) else { fail("expected dev sub") }
  assert_eq(m_opt(dsub, "variant"), "beta")
  assert_eq(m_flag(dsub, "once"), true)
  assert_eq(m_flag(dsub, "no-run"), true)
  assert_eq(m_opt(dsub, "device"), "emulator-5554")
}

///|
test "superset CLI alias normalization and known_subcommands introspection" {
  assert_true(is_known_subcommand("build"))
  assert_true(is_known_subcommand("notarize"))
  assert_true(is_known_subcommand("plist"))
  assert_true(is_known_subcommand("axml"))
  assert_true(is_known_subcommand("holt"))
  assert_false(is_known_subcommand("nonexistent-cmd"))

  assert_eq(
    normalize_superset_args(["notarize", "App.dmg", "--keychain-profile", "ci"]),
    ["sign", "--notarize", "App.dmg", "--keychain-profile", "ci"],
  )
  assert_eq(normalize_superset_args(["--json", "plist", "Info.plist"]), [
    "--json", "inspect", "Info.plist",
  ])
  assert_eq(normalize_superset_args(["axml", "AndroidManifest.xml"]), [
    "inspect", "AndroidManifest.xml",
  ])
  assert_eq(normalize_superset_args(["holt", "--shell", "App.app"]), [
    "inject", "--shell", "App.app",
  ])
}

///|
async test "Cli.dispatch runs in-process without exiting the process" {
  let code_ok = dispatch(["version", "--json"], prog_name="verx")
  assert_eq(code_ok, 0)
  let code_bad = dispatch(["chek", "--json"], prog_name="verx")
  assert_eq(code_bad, 2)
}
