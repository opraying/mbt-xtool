///|
/// Structured CLI logger for `mx` with NO_COLOR/CLICOLOR detection,
/// quiet/verbose levels, ANSI styling, and pure JSON output protection.

///|
priv struct CliLogger {
  color : Bool
  quiet : Bool
  verbose : Int32
  json : Bool
}

///|
fn detect_color_enabled(
  no_color_flag : Bool,
  json_mode : Bool,
  env_vars : Map[String, String],
  is_tty~ : Bool = true,
) -> Bool {
  if no_color_flag || json_mode {
    return false
  }
  if env_vars.get("CLICOLOR_FORCE") is Some(v) && !v.is_empty() && v != "0" {
    return true
  }
  if env_vars.get("NO_COLOR") is Some(v) && !v.is_empty() {
    return false
  }
  if env_vars.get("CLICOLOR") is Some("0") {
    return false
  }
  if env_vars.get("TERM") is Some("dumb") {
    return false
  }
  is_tty
}

///|
fn eprintln(line : String) -> Unit {
  @CoreFfi.write_stderr("\{line}\n")
}

///|
fn CliLogger::from_matches(
  m : @argparse.Matches,
  env_vars : Map[String, String],
) -> CliLogger {
  let json = m_flag(m, "json")
  let quiet = m_flag(m, "quiet")
  let no_color = m_flag(m, "no-color")
  let verbose = m_count(m, "verbose")
  let color = detect_color_enabled(
    no_color,
    json,
    env_vars,
    is_tty=@CoreFfi.stderr_is_tty(),
  )
  { color, quiet, verbose, json, }
}

///|
fn CliLogger::style(self : CliLogger, code : String, text : String) -> String {
  if self.color {
    "\u{001B}[\{code}m\{text}\u{001B}[0m"
  } else {
    text
  }
}

///|
fn CliLogger::bold(self : CliLogger, text : String) -> String {
  self.style("1", text)
}

///|
fn CliLogger::dim(self : CliLogger, text : String) -> String {
  self.style("2", text)
}

///|
fn CliLogger::green(self : CliLogger, text : String) -> String {
  self.style("32", text)
}

///|
fn CliLogger::yellow(self : CliLogger, text : String) -> String {
  self.style("33", text)
}

///|
fn CliLogger::red(self : CliLogger, text : String) -> String {
  self.style("31", text)
}

///|
fn CliLogger::cyan(self : CliLogger, text : String) -> String {
  self.style("36", text)
}

///|
fn CliLogger::ok(self : CliLogger, step : String, msg : String) -> Unit {
  if self.json || self.quiet {
    return
  }
  let mark = self.green("✓")
  let tag = self.bold(step)
  eprintln("\{mark} \{tag} \{msg}")
}

///|
fn CliLogger::info(self : CliLogger, step : String, msg : String) -> Unit {
  if self.json || self.quiet {
    return
  }
  let mark = self.cyan("•")
  let tag = self.bold(step)
  eprintln("\{mark} \{tag} \{msg}")
}

///|
fn CliLogger::debug(self : CliLogger, step : String, msg : String) -> Unit {
  if self.json || self.quiet || self.verbose <= 0 {
    return
  }
  eprintln(self.dim("· [\{step}] \{msg}"))
}

///|
fn CliLogger::warn(self : CliLogger, msg : String, hint~ : String = "") -> Unit {
  if self.json {
    return
  }
  let head = self.yellow("⚠ warning:")
  eprintln("\{head} \{msg}")
  if !hint.is_empty() {
    eprintln(self.dim("  hint: \{hint}"))
  }
}

///|
fn CliLogger::error(
  self : CliLogger,
  msg : String,
  hint~ : String = "",
) -> Unit {
  let head = self.red("✗ error:")
  eprintln("\{head} \{msg}")
  if !hint.is_empty() {
    eprintln(self.dim("  hint: \{hint}"))
  }
}

///|
fn[T] CliLogger::fail(
  self : CliLogger,
  msg : String,
  hint~ : String = "",
  code~ : Int32 = 1,
) -> T {
  if self.json {
    let obj : Map[String, Json] = {
      "ok": Json::boolean(false),
      "error": Json::string(msg),
      "exit_code": Json::number(code.to_double()),
    }
    if !hint.is_empty() {
      obj["hint"] = Json::string(hint)
    }
    println(Json::object(obj).stringify(indent=2))
  } else {
    self.error(msg, hint~)
  }
  c_exit(code)
  abort(msg)
}

///|
/// Colorizes structured report lines (`[ ok ]`, `[WARN]`, `[FAIL]`, `hint:`)
/// when terminal color is enabled; passes through verbatim otherwise.
fn CliLogger::print_report(self : CliLogger, text : String) -> Unit {
  let trimmed = text.trim_end().to_owned()
  if !self.color {
    println(trimmed)
    return
  }
  let out = StringBuilder()
  let mut first = true
  for line_view in trimmed.split("\n") {
    if !first {
      out.write_char('\n')
    }
    first = false
    let line = line_view.to_owned()
    if line.contains("[ ok ]") {
      out.write_string(line.replace_all(old="[ ok ]", new=self.green("[ ok ]")))
    } else if line.contains("[WARN]") {
      out.write_string(
        line.replace_all(old="[WARN]", new=self.yellow("[WARN]")),
      )
    } else if line.contains("[FAIL]") {
      out.write_string(line.replace_all(old="[FAIL]", new=self.red("[FAIL]")))
    } else if line.trim_start().has_prefix("hint:") {
      out.write_string(self.dim(line))
    } else if line.has_prefix("mx ") {
      out.write_string(self.bold(line))
    } else {
      out.write_string(line)
    }
  }
  println(out.to_string())
}
