///|
priv suberror CliExit {
  CliExit(Int32)
}

///|
/// Structured CLI logger, progress renderer, table/report colorizer, and
/// unified nested child-process formatter for `mx`.
///
/// Design guarantees:
/// - All progress/status/diagnostics write to `stderr` so `stdout` stays clean.
/// - `--json` mode disables color and suppresses progress output completely.
/// - Respects `NO_COLOR`, `CLICOLOR`, `CLICOLOR_FORCE`, `TERM=dumb`, and TTY state.

///|
priv struct CliLogger {
  color : Bool
  stdout_color : Bool
  is_tty : Bool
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
fn eprint(text : String) -> Unit {
  @CoreFfi.write_stderr(text)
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
  let is_tty = @CoreFfi.stderr_is_tty()
  let color = detect_color_enabled(no_color, json, env_vars, is_tty~)
  let stdout_color = detect_color_enabled(
    no_color,
    json,
    env_vars,
    is_tty=@CoreFfi.stdout_is_tty(),
  )
  { color, stdout_color, is_tty, quiet, verbose, json, }
}

///|
fn ansi_wrap(enabled : Bool, code : String, text : String) -> String {
  if enabled {
    "\u{001B}[\{code}m\{text}\u{001B}[0m"
  } else {
    text
  }
}

///|
fn CliLogger::style(self : CliLogger, code : String, text : String) -> String {
  ansi_wrap(self.color, code, text)
}

///|
fn CliLogger::ostyle(self : CliLogger, code : String, text : String) -> String {
  ansi_wrap(self.stdout_color, code, text)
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
fn CliLogger::bold_green(self : CliLogger, text : String) -> String {
  self.style("1;32", text)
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
fn CliLogger::bold_red(self : CliLogger, text : String) -> String {
  self.style("1;31", text)
}

///|
fn CliLogger::cyan(self : CliLogger, text : String) -> String {
  self.style("36", text)
}

///|
fn CliLogger::bold_cyan(self : CliLogger, text : String) -> String {
  self.style("1;36", text)
}

///|
fn pad_right(s : String, width : Int32) -> String {
  if s.length() >= width {
    return s
  }
  let sb = StringBuilder()
  sb.write_string(s)
  for _ in 0..<(width - s.length()) {
    sb.write_char(' ')
  }
  sb.to_string()
}

///|
fn format_duration_ms(ms : Int64) -> String {
  if ms < 0L {
    return "0ms"
  }
  if ms < 1000L {
    return "\{ms}ms"
  }
  if ms < 60_000L {
    let whole = ms / 1000L
    let hundredths = ms % 1000L / 10L
    let frac = if hundredths < 10L { "0\{hundredths}" } else { "\{hundredths}" }
    return "\{whole}.\{frac}s"
  }
  let total_sec = ms / 1000L
  let mins = total_sec / 60L
  let secs = total_sec % 60L
  "\{mins}m \{secs}s"
}

///|
fn format_bytes(bytes : Int64) -> String {
  if bytes < 0L {
    return ""
  }
  if bytes < 1024L {
    return "\{bytes} B"
  }
  if bytes < 1024L * 1024L {
    let tenths = bytes * 10L / 1024L
    return "\{tenths / 10L}.\{tenths % 10L} KB"
  }
  let tenths = bytes * 10L / (1024L * 1024L)
  "\{tenths / 10L}.\{tenths % 10L} MB"
}

///|
fn dir_size_bytes(path : String, depth : Int32) -> Int64 {
  if depth > 6 {
    return 0L
  }
  let direct = @CoreFfi.file_size(path)
  if direct >= 0L {
    return direct
  }
  if !(@CoreFfi.fs_is_dir(path) catch { _ => false }) {
    return -1L
  }
  let items = @CoreFfi.fs_list_dir(path) catch { _ => return 0L }
  let mut total = 0L
  for item in items {
    let child = join_path(path, item)
    let sz = @CoreFfi.file_size(child)
    if sz >= 0L {
      total += sz
    } else if (@CoreFfi.fs_is_dir(child) catch { _ => false }) {
      let sub = dir_size_bytes(child, depth + 1)
      if sub > 0L {
        total += sub
      }
    }
  }
  total
}

///|
fn CliLogger::banner(
  self : CliLogger,
  cmd : String,
  subject : String,
  meta~ : String = "",
) -> Unit {
  if self.json || self.quiet {
    return
  }
  let badge = self.bold_cyan("mx \{cmd}")
  let subj = if subject.is_empty() { "" } else { "  \{self.bold(subject)}" }
  let tail = if meta.is_empty() { "" } else { "  \{self.dim(meta)}" }
  eprintln("\{badge}\{subj}\{tail}")
}

///|
fn CliLogger::clear_live_line(self : CliLogger) -> Unit {
  if self.is_tty && !self.json && !self.quiet {
    eprint("\r\u{001B}[2K")
  }
}

///|
fn CliLogger::step_live(
  self : CliLogger,
  step_idx : Int32,
  total : Int32,
  verb : String,
  detail : String,
) -> Unit {
  if self.json || self.quiet {
    return
  }
  let prefix = self.dim("[\{step_idx}/\{total}]")
  let arrow = self.cyan("▸")
  let line = "  \{arrow} \{prefix} \{self.bold(verb)} \{detail}"
  if self.is_tty {
    eprint("\r\u{001B}[2K\{line}")
  } else {
    eprintln(line)
  }
}

///|
fn CliLogger::step_done(
  self : CliLogger,
  step_idx : Int32,
  total : Int32,
  verb : String,
  detail : String,
  elapsed_ms : Int64,
) -> Unit {
  if self.json || self.quiet {
    return
  }
  self.clear_live_line()
  let prefix = self.dim("[\{step_idx}/\{total}]")
  let check = self.bold_green("✓")
  let dur = self.dim("(\{format_duration_ms(elapsed_ms)})")
  eprintln("  \{check} \{prefix} \{self.bold(verb)} \{detail} \{dur}")
}

///|
fn CliLogger::ok(self : CliLogger, step : String, msg : String) -> Unit {
  if self.json || self.quiet {
    return
  }
  self.clear_live_line()
  let mark = self.bold_green("✓")
  let tag = self.bold(step)
  eprintln("\{mark} \{tag} \{msg}")
}

///|
fn CliLogger::info(self : CliLogger, step : String, msg : String) -> Unit {
  if self.json || self.quiet {
    return
  }
  self.clear_live_line()
  let mark = self.cyan("▸")
  let tag = self.bold(step)
  eprintln("\{mark} \{tag} \{msg}")
}

///|
fn CliLogger::kv(self : CliLogger, label : String, value : String) -> Unit {
  if self.json || self.quiet {
    return
  }
  eprintln("    \{self.dim(pad_right(label, 10))} \{value}")
}

///|
fn CliLogger::debug(self : CliLogger, step : String, msg : String) -> Unit {
  if self.json || self.quiet || self.verbose <= 0 {
    return
  }
  self.clear_live_line()
  eprintln(self.dim("  · [\{step}] \{msg}"))
}

///|
fn CliLogger::warn(self : CliLogger, msg : String, hint~ : String = "") -> Unit {
  if self.json {
    return
  }
  self.clear_live_line()
  let head = self.yellow("⚠ warning:")
  eprintln("\{head} \{msg}")
  if !hint.is_empty() {
    eprintln(self.dim("  hint: \{hint}"))
  }
}

///|
fn count_compiler_warnings(text : String) -> Int32 {
  let mut n : Int32 = 0
  for lv in text.split("\n") {
    let line = lv.trim().to_owned()
    if line.contains("warning:") || line.contains("Warning:") {
      n += 1
    }
  }
  n
}

///|
fn CliLogger::print_gutter(
  self : CliLogger,
  raw : String,
  max_lines~ : Int32 = 24,
) -> Unit {
  if self.json {
    return
  }
  let lines : Array[String] = []
  for lv in raw.split("\n") {
    let clean = lv.to_owned().replace_all(old="\r", new="")
    if !clean.trim().is_empty() {
      lines.push(clean)
    }
  }
  if lines.is_empty() {
    return
  }
  let limit = if self.verbose > 0 { lines.length() } else { max_lines }
  let bar = self.dim("│")
  let start_idx = if lines.length() > limit {
    eprintln(
      "    \{bar} \{self.dim("… (\{lines.length() - limit} earlier lines hidden; pass -v to view all)")}",
    )
    lines.length() - limit
  } else {
    0
  }
  for i in start_idx..<lines.length() {
    let line = lines[i]
    let styled = if line.contains("error:") || line.contains("Error:") {
      self.red(line)
    } else if line.contains("warning:") || line.contains("Warning:") {
      self.yellow(line)
    } else {
      self.dim(line)
    }
    eprintln("    \{bar} \{styled}")
  }
}

///|
fn CliLogger::emit_build_diagnostics(
  self : CliLogger,
  stdout : String,
  stderr : String,
  log_path~ : String = "",
) -> Unit {
  if self.json || self.quiet {
    return
  }
  let combined = (stderr + "\n" + stdout).trim().to_owned()
  if combined.is_empty() {
    return
  }
  let warns = count_compiler_warnings(combined)
  if !log_path.is_empty() {
    let warn_note = if warns > 0 {
      let plural = if warns == 1 { "warning" } else { "warnings" }
      "  \{self.yellow("(\{warns} \{plural})")}"
    } else {
      ""
    }
    self.kv("log", "\{log_path}\{warn_note}")
  } else if warns > 0 && self.verbose <= 0 {
    let plural = if warns == 1 { "warning" } else { "warnings" }
    eprintln(
      "    \{self.yellow("⚠")} \{self.dim("\{warns} compiler \{plural} (pass -v to view inline)")}",
    )
  }
  if self.verbose > 0 {
    self.print_gutter(combined, max_lines=200)
  }
}

///|
fn unwrap_error_envelope(msg : String) -> String {
  let s = msg.trim().to_owned()
  for
    prefix in [
      "XtoolError(", "ManifestError(", "PackError(", "SignError(", "SdkError(", "CoreError(",
    ] {
    if s.has_prefix(prefix) && s.has_suffix(")") && s.length() > prefix.length() {
      return s[prefix.length():s.length() - 1].to_owned().trim().to_owned()
    }
  }
  s
}

///|
fn CliLogger::error(
  self : CliLogger,
  msg : String,
  hint~ : String = "",
) -> Unit {
  self.clear_live_line()
  let clean = unwrap_error_envelope(msg)
  match clean.find("\n") {
    Some(nl) => {
      let headline = clean[:nl].to_owned().trim().to_owned()
      let rest = clean[nl + 1:].to_owned()
      let head = self.bold_red("✗ error:")
      eprintln("\{head} \{headline}")
      self.print_gutter(rest, max_lines=25)
    }
    None => {
      let head = self.bold_red("✗ error:")
      eprintln("\{head} \{clean}")
    }
  }
  if !hint.is_empty() {
    eprintln("  \{self.cyan("hint:")} \{self.dim(hint)}")
  }
}

///|
fn[T] CliLogger::fail(
  self : CliLogger,
  msg : String,
  hint~ : String = "",
  code~ : Int32 = 1,
) -> T raise CliExit {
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
  raise CliExit(code)
}

///|
/// Executes an external child tool (`xcrun`, `adb`, etc.) with unified
/// step progress, timing, stderr/stdout capture, and formatted error panels.
async fn CliLogger::run_child_step(
  self : CliLogger,
  step_idx : Int32,
  total : Int32,
  verb : String,
  done_verb : String,
  detail : String,
  program : String,
  args : Array[String],
  hint~ : String = "",
) -> Unit {
  self.step_live(step_idx, total, verb, detail)
  let t0 = @CoreFfi.monotonic_ms()
  let res = @process.run(
    program,
    args[:],
    stdin=Inherit,
    stdout=@process.Collect,
    stderr=@process.Collect,
    accepted_exit_code=_ => true,
  ) catch {
    err =>
      self.fail(
        "\{verb} failed to launch '\{program}': \{err}",
        hint~,
        code=127,
      )
  }
  let elapsed = @CoreFfi.monotonic_ms() - t0
  let out_txt = res.stdout_text() catch { _ => "" }
  let err_txt = res.stderr_text() catch { _ => "" }
  let combined = (err_txt + "\n" + out_txt).trim().to_owned()
  if res.exit_code != 0 {
    let msg = if combined.is_empty() {
      "\{program} \{args.join(" ")} exited with code \{res.exit_code}"
    } else {
      "\{program} exited with code \{res.exit_code}\n\{combined}"
    }
    self.fail(msg, hint~, code=res.exit_code)
  }
  self.step_done(step_idx, total, done_verb, detail, elapsed)
  if self.verbose > 0 && !combined.is_empty() {
    self.print_gutter(combined, max_lines=100)
  }
}

///|
fn CliLogger::print_pack_summary(
  self : CliLogger,
  s : @Xtool.PackSummary,
  total_ms : Int64,
) -> Unit {
  if self.json || self.quiet {
    return
  }
  self.clear_live_line()
  let check = self.bold_green("✓")
  let dur = self.dim("in \{format_duration_ms(total_ms)}")
  eprintln(
    "\{check} \{self.bold("Packed")} \{self.bold_cyan(s.target)} \{self.dim("(\{s.format})")} \{dur}",
  )
  let sz = dir_size_bytes(s.artifact_path, 0)
  let size_tag = if sz >= 0L {
    "  \{self.dim("(\{format_bytes(sz)})")}"
  } else {
    ""
  }
  self.kv("artifact", "\{s.artifact_path}\{size_tag}")
  if !s.sha256.is_empty() {
    self.kv("sha256", s.sha256)
  }
  if !s.stage_timings.is_empty() {
    let parts : Array[String] = []
    for st in s.stage_timings {
      parts.push("\{st.0} \{format_duration_ms(st.1)}")
    }
    self.kv("stages", self.dim(parts.join(" · ")))
  } else if s.build_ms > 0L || s.pack_ms > 0L {
    self.kv(
      "timing",
      self.dim(
        "build \{format_duration_ms(s.build_ms)} · pack \{format_duration_ms(s.pack_ms)}",
      ),
    )
  }
  self.emit_build_diagnostics(
    s.build_stdout,
    s.build_stderr,
    log_path=s.build_log_path,
  )
}

///|
/// Colorizes structured text reports (`doctor`, `check`, `inspect`, `sdk`, `devices`, `symbolize`)
/// on stdout while leaving non-TTY / `--no-color` output clean plain text.
fn CliLogger::print_report(self : CliLogger, text : String) -> Unit {
  let trimmed = text.trim_end().to_owned()
  if !self.stdout_color {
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
    let t = line.trim_start().to_owned()
    if line.has_prefix("mx ") {
      out.write_string(self.ostyle("1;36", line))
    } else if line.has_prefix("Target Support Matrix") ||
      line.has_prefix("TARGET ") ||
      line.has_prefix("---") {
      out.write_string(self.ostyle("1", line))
    } else if line.contains("[ ok ]") {
      out.write_string(
        line.replace_all(old="[ ok ]", new=self.ostyle("1;32", "[ ok ]")),
      )
    } else if line.contains("[WARN]") {
      out.write_string(
        line.replace_all(old="[WARN]", new=self.ostyle("1;33", "[WARN]")),
      )
    } else if line.contains("[FAIL]") {
      out.write_string(
        line.replace_all(old="[FAIL]", new=self.ostyle("1;31", "[FAIL]")),
      )
    } else if line.contains("[installed]") {
      out.write_string(
        line.replace_all(
          old="[installed]",
          new=self.ostyle("1;32", "[installed]"),
        ),
      )
    } else if line.contains("[missing  ]") {
      out.write_string(
        line.replace_all(
          old="[missing  ]",
          new=self.ostyle("33", "[missing  ]"),
        ),
      )
    } else if t.has_prefix("hint:") || t.has_prefix("Fix:") {
      out.write_string(self.ostyle("2;36", line))
    } else if line.contains("✓") ||
      line.contains("✗") ||
      line.contains("–") {
      let s1 = line.replace_all(old="✓", new=self.ostyle("1;32", "✓"))
      let s2 = s1.replace_all(old="✗", new=self.ostyle("1;31", "✗"))
      let s3 = s2.replace_all(old="–", new=self.ostyle("2", "–"))
      out.write_string(s3)
    } else if line.contains("<unresolved>") {
      out.write_string(
        line.replace_all(
          old="<unresolved>",
          new=self.ostyle("33", "<unresolved>"),
        ),
      )
    } else {
      out.write_string(line)
    }
  }
  println(out.to_string())
}

///|
fn CliLogger::print_devices_table(
  self : CliLogger,
  devs : Array[@Devices.DeviceInfo],
) -> Unit {
  if devs.is_empty() {
    println(self.ostyle("33", "No devices or targets discovered."))
    println(
      self.ostyle(
        "2", "  hint: Connect a device, start an iOS Simulator/Android AVD, or run `mx doctor`",
      ),
    )
    return
  }
  let header = "mx devices (\{devs.length()} found)"
  println(self.ostyle("1;36", header))
  let col_hdr = "  \{pad_right("PLATFORM", 10)} \{pad_right("KIND", 11)} \{pad_right("STATE", 10)} \{pad_right("ARCH", 9)} \{pad_right("ID", 22)} NAME"
  println(self.ostyle("2", col_hdr))
  for d in devs {
    let state_pad = pad_right(d.state, 10)
    let state_styled = if d.state == "ready" || d.state == "booted" {
      self.ostyle("1;32", state_pad)
    } else {
      self.ostyle("33", state_pad)
    }
    let plat = self.ostyle("1", pad_right(d.platform, 10))
    let kind = self.ostyle("2", pad_right(d.kind, 11))
    let arch = self.ostyle("2", pad_right(d.arch, 9))
    let id_col = self.ostyle("36", pad_right(d.id, 22))
    println("  \{plat} \{kind} \{state_styled} \{arch} \{id_col} \{d.name}")
  }
}

///|
fn CliLogger::print_inspect_card(
  self : CliLogger,
  rep : @Xtool.InspectReport,
) -> Unit {
  let badge = self.ostyle("1;36", "[\{rep.kind}]")
  let status = if rep.ok {
    self.ostyle("1;32", "ok")
  } else {
    self.ostyle("1;31", "error")
  }
  println("\{self.ostyle("1", "mx inspect")} \{badge} (\{status})")
  println("  \{self.ostyle("2", pad_right("path", 20))} \{rep.path}")
  let mut max_k : Int32 = 12
  for pair in rep.fields {
    if pair.0.length() > max_k && pair.0.length() <= 24 {
      max_k = pair.0.length()
    }
  }
  for pair in rep.fields {
    let key = self.ostyle("2", pad_right(pair.0, max_k + 2))
    println("  \{key} \{pair.1}")
  }
  for w in rep.warnings {
    println("  \{self.ostyle("1;33", "⚠")} \{self.ostyle("33", w)}")
  }
}

///|
fn CliLogger::print_check_card(
  self : CliLogger,
  rep : @Xtool.CheckReport,
  project_dir : String,
) -> Unit {
  let errs = rep.error_count()
  let warns = rep.warn_count()
  let oks = rep.ok_count()
  println(
    "\{self.ostyle("1;36", "mx check")}  \{self.ostyle("1", project_dir)}",
  )
  for f in rep.findings {
    let mark = match f.severity {
      "error" => self.ostyle("1;31", "✗ FAIL")
      "warn" => self.ostyle("1;33", "⚠ WARN")
      _ => self.ostyle("1;32", "✓ OK  ")
    }
    let cat = self.ostyle("2", pad_right("[\{f.category}]", 11))
    println("  \{mark} \{cat} \{f.message}")
    if !f.hint.is_empty() {
      println("         \{self.ostyle("2;36", "hint: \{f.hint}")}")
    }
  }
  let summary_pill = if errs > 0 {
    self.ostyle("1;31", "✗ \{errs} errors")
  } else {
    self.ostyle("1;32", "✓ 0 errors")
  }
  let warn_pill = if warns > 0 {
    self.ostyle("1;33", "\{warns} warnings")
  } else {
    self.ostyle("2", "0 warnings")
  }
  println(
    "  \{summary_pill} · \{warn_pill} · \{self.ostyle("2", "\{oks} passed")}",
  )
}
