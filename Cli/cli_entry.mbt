///|
/// Public programmatic CLI dispatcher for `opraying/xtool/Cli`.
///
/// Allows both the standalone `mx` binary and superset native binaries (such as
/// Holt's `verx`) to invoke any `mx` subcommand or `argv[0]` compiler shim
/// directly in-process without spawning a subprocess.

///|
extern "C" fn c_exit(code : Int32) -> Unit = "exit"

///|
/// Returns all canonical and superset-alias `mx` subcommand names handled by `dispatch`.
pub fn known_subcommands() -> Array[String] {
  [
    "version", "doctor", "check", "inspect", "devices", "sdk", "new", "build", "pack",
    "inject", "dev", "sign", "notarize", "run", "symbolize", "cap-gen", "linux-stubs",
    "plist", "axml", "css", "holt",
  ]
}

///|
/// Returns true if `name` is a known `mx` subcommand or superset alias.
pub fn is_known_subcommand(name : String) -> Bool {
  for sub in known_subcommands() {
    if sub == name {
      return true
    }
  }
  false
}

///|
fn is_global_flag_token(tok : String) -> Bool {
  tok == "--json" ||
  tok == "-q" ||
  tok == "--quiet" ||
  tok == "--no-color" ||
  tok == "--verbose" ||
  tok == "-v" ||
  tok == "-vv" ||
  tok == "-vvv"
}

///|
/// Normalizes superset aliases (`notarize` -> `sign --notarize`, `plist`/`axml` -> `inspect`,
/// `holt` -> `inject`) while preserving leading global flags and trailing arguments.
fn normalize_superset_args(cli_args : Array[String]) -> Array[String] {
  let mut cmd_idx = -1
  for i in 0..<cli_args.length() {
    let a = cli_args[i]
    if a == "--" {
      break
    }
    if is_global_flag_token(a) {
      continue
    }
    if a.has_prefix("-") {
      break
    }
    cmd_idx = i
    break
  }
  if cmd_idx < 0 {
    return cli_args
  }
  let sub = cli_args[cmd_idx]
  if sub != "notarize" && sub != "plist" && sub != "axml" && sub != "holt" {
    return cli_args
  }
  let out : Array[String] = []
  for i in 0..<cmd_idx {
    out.push(cli_args[i])
  }
  if sub == "notarize" {
    out.push("sign")
    let mut has_flag = false
    for i in (cmd_idx + 1)..<cli_args.length() {
      if cli_args[i] == "--notarize" {
        has_flag = true
        break
      }
    }
    if !has_flag {
      out.push("--notarize")
    }
  } else if sub == "plist" || sub == "axml" {
    out.push("inspect")
  } else if sub == "holt" {
    out.push("inject")
  }
  for i in (cmd_idx + 1)..<cli_args.length() {
    out.push(cli_args[i])
  }
  out
}

///|
/// Dispatches `mx` CLI arguments (excluding `argv[0]`) directly in-process and returns
/// the process exit code (`0` on success) without calling `exit(2)`.
pub async fn dispatch(
  cli_args : Array[String],
  self_exe~ : String = "",
  env_vars? : Map[String, String],
  prog_name~ : String = "mx",
) -> Int32 {
  let effective_env = match env_vars {
    Some(e) => e
    None => @env.get_env_vars()
  }
  let effective_exe = if !self_exe.is_empty() {
    self_exe
  } else {
    let argv = @env.args()
    if argv.length() > 0 {
      resolve_self_exe(argv[0])
    } else {
      prog_name
    }
  }
  let norm_args = normalize_superset_args(cli_args)
  let cmd = build_cli_command(prog_name~)
  try {
    match cmd.parse_outcome(argv=norm_args[:], env=effective_env) {
      Help(text) => {
        println(text)
        0
      }
      Version(text) => {
        println(text)
        0
      }
      Failed(err) => {
        let json_req = has_cli_flag_before_sep(norm_args, "--json")
        let no_color = has_cli_flag_before_sep(norm_args, "--no-color")
        let fallback_log : CliLogger = {
          color: detect_color_enabled(
            no_color,
            json_req,
            effective_env,
            is_tty=@CoreFfi.stderr_is_tty(),
          ),
          stdout_color: detect_color_enabled(
            no_color,
            json_req,
            effective_env,
            is_tty=@CoreFfi.stdout_is_tty(),
          ),
          is_tty: @CoreFfi.stderr_is_tty(),
          quiet: false,
          verbose: 0,
          json: json_req,
        }
        if json_req {
          fallback_log.fail("\{err}", code=2)
        } else {
          fallback_log.error("\{err}")
          2
        }
      }
      Parsed(root_matches) => {
        let log = CliLogger::from_matches(root_matches, effective_env)
        match root_matches.subcommand {
          Some(("version", _)) =>
            if log.json {
              println(
                Json::object({
                  "version": Json::string(@Xtool.version()),
                  "core": Json::string(@CoreFfi.core_version()),
                }).stringify(indent=2),
              )
            } else if log.stdout_color {
              println(
                "\{log.ostyle("1;36", prog_name)} \{log.ostyle("1", @Xtool.version())} \{log.ostyle("2", "(core: \{@CoreFfi.core_version()})")}",
              )
            } else {
              println(
                "\{prog_name} \{@Xtool.version()} (core: \{@CoreFfi.core_version()})",
              )
            }
          Some(("doctor", sub)) => cmd_doctor(sub, log)
          Some(("check", sub)) => cmd_check(sub, effective_exe, log)
          Some(("inspect", sub)) => cmd_inspect(sub, log)
          Some(("devices", _)) => cmd_devices(log)
          Some(("sdk", sub)) => cmd_sdk(sub, log)
          Some(("new", sub)) => cmd_new(sub, log)
          Some(("build", sub)) => cmd_build(sub, effective_exe, log)
          Some(("pack", sub)) => {
            let _ = cmd_pack(sub, effective_exe, log)
          }
          Some(("inject", sub)) => cmd_inject(sub, log)
          Some(("dev", sub)) => cmd_dev(sub, effective_exe, log)
          Some(("sign", sub)) => cmd_sign(sub, log)
          Some(("run", sub)) => cmd_run(sub, effective_exe, log)
          Some(("symbolize", sub)) => cmd_symbolize(sub, log)
          Some(("cap-gen", sub)) => cmd_cap_gen(sub, log)
          Some(("linux-stubs", sub)) => cmd_linux_stubs(sub, log)
          Some(("css", sub)) => cmd_css(sub, log)
          _ => println(cmd.render_help().trim_end())
        }
        0
      }
    }
  } catch {
    CliExit(code) => code
    err => {
      eprintln("✗ error: \{err}")
      1
    }
  }
}

///|
/// Full `argv` entrypoint (including `argv[0]`), checking the zero-overhead compiler shim
/// (`cc`/`ar`/`ranlib`) before parsing and dispatching CLI subcommands.
pub async fn run_argv(
  argv : Array[String],
  prog_name~ : String = "mx",
) -> Int32 {
  if @Shim.run_shim_if_invoked(argv) is Some(code) {
    return code
  }
  let self_exe = if argv.length() > 0 {
    resolve_self_exe(argv[0])
  } else {
    prog_name
  }
  let cli_args : Array[String] = []
  for i in 1..<argv.length() {
    cli_args.push(argv[i])
  }
  dispatch(cli_args, self_exe~, prog_name~)
}

///|
/// Top-level standalone `mx` main runner that exits with the returned status code when non-zero.
pub async fn run_main() -> Unit {
  let code = run_argv(@env.args())
  if code != 0 {
    c_exit(code)
  }
}
