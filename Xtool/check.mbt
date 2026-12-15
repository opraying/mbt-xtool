///|
/// Pre-flight manifest, lifecycle, and packaged-artifact validator (`mx check`).

///|
#derive(Eq, Debug)
pub(all) struct CheckFinding {
  severity : String
  category : String
  message : String
  hint : String
}

///|
#derive(Eq, Debug)
pub(all) struct CheckReport {
  findings : Array[CheckFinding]
}

///|
pub fn CheckReport::error_count(self : CheckReport) -> Int32 {
  let mut n : Int32 = 0
  for f in self.findings {
    if f.severity == "error" {
      n += 1
    }
  }
  n
}

///|
pub fn CheckReport::warn_count(self : CheckReport) -> Int32 {
  let mut n : Int32 = 0
  for f in self.findings {
    if f.severity == "warn" {
      n += 1
    }
  }
  n
}

///|
pub fn CheckReport::ok_count(self : CheckReport) -> Int32 {
  let mut n : Int32 = 0
  for f in self.findings {
    if f.severity == "ok" {
      n += 1
    }
  }
  n
}

///|
pub fn CheckReport::to_text(self : CheckReport) -> String {
  let buf = StringBuilder()
  buf.write_string("mx check\n")
  for f in self.findings {
    let tag = match f.severity {
      "error" => "[FAIL]"
      "warn" => "[WARN]"
      _ => "[ ok ]"
    }
    buf.write_string("  \{tag} [\{f.category}] \{f.message}\n")
    if !f.hint.is_empty() {
      buf.write_string("         hint: \{f.hint}\n")
    }
  }
  buf.write_string(
    "\nSummary: \{self.ok_count()} ok, \{self.warn_count()} warnings, \{self.error_count()} errors",
  )
  buf.to_string()
}

///|
pub fn CheckReport::to_json(self : CheckReport) -> String {
  let items : Array[Json] = []
  for f in self.findings {
    items.push(
      Json::object({
        "severity": Json::string(f.severity),
        "category": Json::string(f.category),
        "message": Json::string(f.message),
        "hint": Json::string(f.hint),
      }),
    )
  }
  Json::object({
    "ok": Json::boolean(self.error_count() == 0),
    "errors": Json::number(self.error_count().to_double()),
    "warnings": Json::number(self.warn_count().to_double()),
    "passed": Json::number(self.ok_count().to_double()),
    "findings": Json::array(items),
  }).stringify(indent=2)
}

///|
/// Scans MoonBit source text for `@Objc2Runtime.ClassDecl::new("<Name>")` classes
/// that conform to `UISceneDelegate` or `UIWindowSceneDelegate`.
pub fn detect_ios_scene_delegates_in_source(src : String) -> Array[String] {
  let out : Array[String] = []
  let marker = "ClassDecl::new(\""
  let mlen = marker.length()
  let mut search_from = 0
  while search_from < src.length() {
    let slice = src.clamped_view(start=search_from, end=src.length()).to_owned()
    match slice.find(marker) {
      None => break
      Some(rel_idx) => {
        let name_start = search_from + rel_idx + mlen
        let rest = src
          .clamped_view(start=name_start, end=src.length())
          .to_owned()
        match rest.find("\"") {
          None => break
          Some(name_len) => {
            let cls_name = rest.clamped_view(start=0, end=name_len).to_owned()
            let window_end = if name_start + name_len + 260 < src.length() {
              name_start + name_len + 260
            } else {
              src.length()
            }
            let ctx = src
              .clamped_view(start=name_start, end=window_end)
              .to_owned()
            if (
                ctx.contains("UISceneDelegate") ||
                ctx.contains("UIWindowSceneDelegate")
              ) &&
              !cls_name.is_empty() &&
              !out.contains(cls_name) {
              out.push(cls_name)
            }
            search_from = name_start + name_len + 1
          }
        }
      }
    }
  }
  out
}

///|
fn scan_ios_entry_scene_delegates(
  project_dir : String,
  entry_pkg : String,
) -> Array[String] {
  let dir = join_path(project_dir, entry_pkg)
  let files = @CoreFfi.fs_list_dir(dir) catch { _ => return [] }
  let out : Array[String] = []
  for f in files {
    if !f.has_suffix(".mbt") || f.has_suffix("_test.mbt") {
      continue
    }
    let raw = @CoreFfi.fs_read_text(join_path(dir, f)) catch { _ => continue }
    for cls in detect_ios_scene_delegates_in_source(raw) {
      if !out.contains(cls) {
        out.push(cls)
      }
    }
  }
  out
}

///|
fn matches_target_filter(filter : String?, category : String) -> Bool {
  match filter {
    None => true
    Some(raw) => {
      let f = raw.trim().to_lower()
      if f.is_empty() || f == "all" {
        return true
      }
      f.has_prefix(category) || category.has_prefix(f)
    }
  }
}

///|
fn check_apple_bundle_artifact(
  findings : Array[CheckFinding],
  category : String,
  app_bundle_dir : String,
  is_macos : Bool,
  expected_platform : String,
) -> Unit {
  let plist_path = if is_macos {
    join_path(app_bundle_dir, "Contents/Info.plist")
  } else {
    join_path(app_bundle_dir, "Info.plist")
  }
  if !(@CoreFfi.fs_is_file(plist_path) catch { _ => false }) {
    return
  }
  let raw_plist = @CoreFfi.fs_read_bytes(plist_path) catch {
    err => {
      findings.push({
        severity: "error",
        category,
        message: "Failed to read packaged Info.plist at '\{plist_path}': \{err}",
        hint: "Re-run `mx pack`",
      })
      return
    }
  }
  let fmt_label = match @Plist.detect_plist_format(raw_plist) {
    Binary => "bplist00"
    Xml => "XML"
  }
  let parsed = @Plist.parse_plist_dict_bytes(raw_plist) catch {
    err => {
      findings.push({
        severity: "error",
        category,
        message: "Invalid \{fmt_label} plist at '\{plist_path}': \{err}",
        hint: "Inspect Info.plist and any info_plist_merge file",
      })
      return
    }
  }
  let exec_name = match parsed.get("CFBundleExecutable") {
    Some(PString(s)) if !s.is_empty() => s
    _ => {
      findings.push({
        severity: "error",
        category,
        message: "Packaged Info.plist at '\{plist_path}' is missing CFBundleExecutable",
        hint: "Check [app].slug in mbt-app.toml",
      })
      return
    }
  }
  let bin_path = if is_macos {
    join_path(join_path(app_bundle_dir, "Contents/MacOS"), exec_name)
  } else {
    join_path(app_bundle_dir, exec_name)
  }
  if !(@CoreFfi.fs_is_file(bin_path) catch { _ => false }) {
    findings.push({
      severity: "error",
      category,
      message: "Bundle executable '\{bin_path}' declared by CFBundleExecutable does not exist",
      hint: "Re-run `mx pack`",
    })
    return
  }
  findings.push({
    severity: "ok",
    category,
    message: "Packaged bundle '\{app_bundle_dir}' Info.plist (\{fmt_label}) valid (CFBundleExecutable=\{exec_name})",
    hint: "",
  })
  let inspect = @Sign.verify_apple(bin_path) catch { _ => return }
  let plat = inspect.platform.to_lower()
  let expected_plat_match = if expected_platform == "macos-universal" {
    "macos"
  } else {
    expected_platform
  }
  if !plat.is_empty() && !plat.contains(expected_plat_match) {
    findings.push({
      severity: "error",
      category,
      message: "Mach-O LC_BUILD_VERSION mismatch in '\{bin_path}': got '\{inspect.platform}', expected '\{expected_plat_match}'",
      hint: "Rebuild with the matching `mx pack -t ...` target (never mix simulator and device slices)",
    })
  } else if !plat.is_empty() {
    findings.push({
      severity: "ok",
      category,
      message: "Mach-O LC_BUILD_VERSION verified ('\{inspect.platform}', min_os=\{inspect.minos}, signed=\{inspect.signed})",
      hint: "",
    })
  }
  if expected_platform == "macos-universal" {
    let raw_v = @CoreFfi.apple_verify_info(bin_path) catch { _ => "" }
    let arches : Array[String] = []
    if !raw_v.is_empty() {
      let parsed_opt : Json? = Some(@json.parse(raw_v)) catch { _ => None }
      if parsed_opt is Some(Object(obj)) &&
        obj.get("arches") is Some(Array(arr)) {
        for item in arr {
          if item is String(s) {
            arches.push(s)
          }
        }
      }
    }
    if !(arches.contains("arm64") && arches.contains("x86_64")) {
      let found_arches = arches.join(", ")
      findings.push({
        severity: "error",
        category,
        message: "Universal bundle '\{app_bundle_dir}' binary '\{bin_path}' does not contain both arm64 and x86_64 slices (found: \{found_arches})",
        hint: "Re-run `mx pack -t macos-universal`",
      })
    } else {
      findings.push({
        severity: "ok",
        category,
        message: "Universal Mach-O slices verified (arm64 + x86_64) in '\{bin_path}'",
        hint: "",
      })
    }
  }
}

///|
/// Runs pre-flight manifest, lifecycle, capability, and packaged-artifact checks.
pub fn XtoolContext::check(
  self : XtoolContext,
  target_filter~ : String? = None,
) -> CheckReport {
  let findings : Array[CheckFinding] = []
  findings.push({
    severity: "ok",
    category: "manifest",
    message: "Loaded '\{self.manifest_path}' (app=\{self.manifest.app.name}, id=\{self.manifest.app.id}, model=\{self.manifest.entry.model}, channel=\{self.manifest.app.channel})",
    hint: "",
  })

  if self.manifest.app.channel == "store" {
    if self.manifest.app.id.has_prefix("com.example.") {
      findings.push({
        severity: "error",
        category: "store",
        message: "Placeholder bundle id '\{self.manifest.app.id}' is not valid for store distribution",
        hint: "Set a real reverse-DNS [app].id before publishing to app stores",
      })
    }
    if @Manifest.resolve_entry_pkg(self.manifest, "macos") is Some(_) &&
      !self.manifest.apple.macos.hardened_runtime {
      findings.push({
        severity: "error",
        category: "store",
        message: "macOS store builds require [apple.macos].hardened_runtime = true",
        hint: "Enable hardened_runtime = true in [apple.macos]",
      })
    }
    if @Manifest.resolve_entry_pkg(self.manifest, "android") is Some(_) &&
      self.manifest.android.target_sdk < 35 {
      findings.push({
        severity: "error",
        category: "store",
        message: "Google Play requires [android].target_sdk >= 35 (got \{self.manifest.android.target_sdk})",
        hint: "Raise target_sdk to 35 or 36 in [android]",
      })
    }
    if @Manifest.resolve_entry_pkg(self.manifest, "ios") is Some(_) &&
      self.manifest.app.icon.trim().is_empty() {
      findings.push({
        severity: "error",
        category: "store",
        message: "iOS App Store builds require [app].icon (1024x1024 PNG)",
        hint: "Set [app].icon in mbt-app.toml before submitting to App Store Connect",
      })
    }
    if self.manifest.apple.ios.info_plist.get("NSAppTransportSecurity")
      is Some(TTable(ats)) &&
      ats.get("NSAllowsArbitraryLoads") is Some(TBool(true)) {
      findings.push({
        severity: "warn",
        category: "store",
        message: "NSAppTransportSecurity.NSAllowsArbitraryLoads = true triggers Apple App Store review justification",
        hint: "Restrict ATS exceptions to specific domains or use a non-store variant for local HTTP",
      })
    }
  }

  if !self.manifest.app.icon.trim().is_empty() {
    let icon_p = join_path(self.project_dir, self.manifest.app.icon)
    if (@CoreFfi.fs_is_file(icon_p) catch { _ => false }) {
      findings.push({
        severity: "ok",
        category: "manifest",
        message: "App icon found: '\{self.manifest.app.icon}'",
        hint: "",
      })
    } else {
      findings.push({
        severity: "error",
        category: "manifest",
        message: "Configured [app].icon '\{self.manifest.app.icon}' does not exist",
        hint: "Provide a 1024x1024 PNG or remove [app].icon",
      })
    }
  }

  let caps = @Manifest.map_capabilities(
    self.manifest.capabilities.allow,
    self.manifest.capabilities.reasons,
  ) catch {
    err => {
      findings.push({
        severity: "error",
        category: "capabilities",
        message: "Capability mapping failed: \{err}",
        hint: "Fix [capabilities] in mbt-app.toml",
      })
      return { findings, }
    }
  }
  if caps.missing_reasons.is_empty() {
    findings.push({
      severity: "ok",
      category: "capabilities",
      message: "\{caps.mbt_cap_names.length()} capability declaration(s) validated with explicit usage reasons",
      hint: "",
    })
  } else {
    for cap in caps.missing_reasons {
      findings.push({
        severity: "warn",
        category: "capabilities",
        message: "Capability '\{cap}' is missing an explicit [capabilities.reasons].\{cap} explanation",
        hint: "Add [capabilities.reasons] \{cap} = \"...\" so iOS/macOS TCC prompts and App Store review show a real reason",
      })
    }
  }

  // Validate macOS config & existing bundle
  if @Manifest.resolve_entry_pkg(self.manifest, "macos") is Some(_) &&
    matches_target_filter(target_filter, "macos") {
    let mp = self.manifest.apple.macos.info_plist_merge.trim().to_owned()
    if !mp.is_empty() {
      let abs = if is_abs_path(mp) {
        mp
      } else {
        join_path(self.project_dir, mp)
      }
      let raw = @CoreFfi.fs_read_bytes(abs) catch { _ => b"" }
      if raw.is_empty() {
        findings.push({
          severity: "error",
          category: "macos",
          message: "apple.macos.info_plist_merge file not found: '\{mp}'",
          hint: "Create the plist file or remove info_plist_merge",
        })
      } else {
        let fmt_s = match @Plist.detect_plist_format(raw) {
          Binary => "bplist00"
          Xml => "XML"
        }
        match (Ok(@Plist.parse_plist_dict_bytes(raw)) catch { e => Err(e) }) {
          Ok(_) =>
            findings.push({
              severity: "ok",
              category: "macos",
              message: "apple.macos.info_plist_merge '\{mp}' (\{fmt_s}) parsed cleanly",
              hint: "",
            })
          Err(e) =>
            findings.push({
              severity: "error",
              category: "macos",
              message: "Invalid \{fmt_s} plist in apple.macos.info_plist_merge '\{mp}': \{e}",
              hint: "Fix Property List syntax or binary format",
            })
        }
      }
    }
    for tid in ["macos-arm64", "macos-x86_64", "macos-universal"] {
      let bundle = join_path(
        join_path(self.out_dir, tid),
        "\{self.manifest.app.name}.app",
      )
      let exp_plat = if tid == "macos-universal" {
        "macos-universal"
      } else {
        "macos"
      }
      check_apple_bundle_artifact(findings, "macos", bundle, true, exp_plat)
    }
  }

  // Validate iOS UISceneDelegate lifecycle contract & existing bundle
  if @Manifest.resolve_entry_pkg(self.manifest, "ios") is Some(ios_pkg) &&
    matches_target_filter(target_filter, "ios") {
    let detected = scan_ios_entry_scene_delegates(self.project_dir, ios_pkg)
    let cfg_sd = self.manifest.apple.ios.scene_delegate.trim().to_owned()
    let has_manual_manifest = self.manifest.apple.ios.info_plist.contains(
      "UIApplicationSceneManifest",
    )
    if !detected.is_empty() && cfg_sd.is_empty() && !has_manual_manifest {
      findings.push({
        severity: "error",
        category: "ios",
        message: "iOS entry '\{ios_pkg}' registers UISceneDelegate '\{detected[0]}', but [apple.ios].scene_delegate is unset (app will launch to a black screen on iOS 13+)",
        hint: "Add `scene_delegate = \"\{detected[0]}\"` under [apple.ios] in mbt-app.toml",
      })
    } else if !cfg_sd.is_empty() &&
      !detected.is_empty() &&
      !detected.contains(cfg_sd) {
      findings.push({
        severity: "error",
        category: "ios",
        message: "[apple.ios].scene_delegate is '\{cfg_sd}', but '\{ios_pkg}' registers '\{detected.join(", ")}'",
        hint: "Align [apple.ios].scene_delegate with the Objective-C class name in ClassDecl::new(...)",
      })
    } else if !cfg_sd.is_empty() {
      findings.push({
        severity: "ok",
        category: "ios",
        message: "iOS UISceneDelegate contract verified (scene_delegate='\{cfg_sd}')",
        hint: "",
      })
    } else {
      findings.push({
        severity: "ok",
        category: "ios",
        message: "iOS entry '\{ios_pkg}' uses zero-config dynamic UIScene lifecycle (UIApplicationSceneManifest generated automatically)",
        hint: "",
      })
    }
    let mp = self.manifest.apple.ios.info_plist_merge.trim().to_owned()
    if !mp.is_empty() {
      let abs = if is_abs_path(mp) {
        mp
      } else {
        join_path(self.project_dir, mp)
      }
      let raw = @CoreFfi.fs_read_bytes(abs) catch { _ => b"" }
      if raw.is_empty() {
        findings.push({
          severity: "error",
          category: "ios",
          message: "apple.ios.info_plist_merge file not found: '\{mp}'",
          hint: "Create the plist file or remove info_plist_merge",
        })
      } else {
        let fmt_s = match @Plist.detect_plist_format(raw) {
          Binary => "bplist00"
          Xml => "XML"
        }
        match (Ok(@Plist.parse_plist_dict_bytes(raw)) catch { e => Err(e) }) {
          Ok(_) =>
            findings.push({
              severity: "ok",
              category: "ios",
              message: "apple.ios.info_plist_merge '\{mp}' (\{fmt_s}) parsed cleanly",
              hint: "",
            })
          Err(e) =>
            findings.push({
              severity: "error",
              category: "ios",
              message: "Invalid \{fmt_s} plist in apple.ios.info_plist_merge '\{mp}': \{e}",
              hint: "Fix Property List syntax or binary format",
            })
        }
      }
    }
    let prov_cfg = self.manifest.apple.ios.mobileprovision.trim().to_owned()
    if !prov_cfg.is_empty() {
      let abs_prov = if is_abs_path(prov_cfg) {
        prov_cfg
      } else {
        join_path(self.project_dir, prov_cfg)
      }
      let raw_prov = @CoreFfi.fs_read_bytes(abs_prov) catch { _ => b"" }
      if raw_prov.is_empty() {
        findings.push({
          severity: "error",
          category: "ios",
          message: "apple.ios.mobileprovision file not found: '\{prov_cfg}'",
          hint: "Check [apple.ios].mobileprovision path in mbt-app.toml",
        })
      } else {
        match
          (Ok(@Plist.parse_mobileprovision(raw_prov)) catch { e => Err(e) }) {
          Ok(prof) => {
            let team_label = if prof.team_ids.is_empty() {
              prof.team_name
            } else {
              prof.team_ids.join(",")
            }
            if !prof.matches_bundle_id(self.manifest.app.id) {
              findings.push({
                severity: "error",
                category: "ios",
                message: "iOS mobileprovision '\{prof.name}' pattern '\{prof.app_id_pattern}' does not match [app].id '\{self.manifest.app.id}'",
                hint: "Use a provisioning profile matching '\{self.manifest.app.id}' or update [app].id",
              })
            } else {
              findings.push({
                severity: "ok",
                category: "ios",
                message: "iOS mobileprovision '\{prof.name}' verified (team=\{team_label}, pattern=\{prof.app_id_pattern}, expires=\{prof.expiration_date})",
                hint: "",
              })
              if self.manifest.app.channel == "store" && !prof.is_app_store() {
                findings.push({
                  severity: "warn",
                  category: "store",
                  message: "iOS mobileprovision '\{prof.name}' contains ProvisionedDevices (Development/Ad-Hoc profile, not App Store distribution)",
                  hint: "Switch to an App Store distribution provisioning profile before uploading to App Store Connect",
                })
              }
            }
          }
          Err(e) =>
            findings.push({
              severity: "error",
              category: "ios",
              message: "Invalid CMS/plist in apple.ios.mobileprovision '\{prov_cfg}': \{e}",
              hint: "Download a valid .mobileprovision from Apple Developer Portal",
            })
        }
      }
    }
    check_apple_bundle_artifact(
      findings,
      "ios",
      join_path(
        join_path(self.out_dir, "ios-sim-arm64"),
        "\{self.manifest.app.name}.app",
      ),
      false,
      "sim",
    )
    check_apple_bundle_artifact(
      findings,
      "ios",
      join_path(
        join_path(self.out_dir, "ios-arm64"),
        "\{self.manifest.app.name}.app",
      ),
      false,
      "ios",
    )
  }

  // Validate Android manifest & existing APK
  if @Manifest.resolve_entry_pkg(self.manifest, "android") is Some(and_pkg) &&
    matches_target_filter(target_filter, "android") {
    let manifest_xml_path = join_path(
      join_path(self.project_dir, and_pkg),
      "AndroidManifest.xml",
    )
    if (@CoreFfi.fs_is_file(manifest_xml_path) catch { _ => false }) {
      let raw = @CoreFfi.fs_read_text(manifest_xml_path) catch { _ => "" }
      match (Ok(@Xml.parse_xml(raw)) catch { e => Err(e) }) {
        Ok(_) => {
          let act = if raw.contains("mbt.runtime.MbtActivity") {
            "mbt.runtime.MbtActivity"
          } else {
            "custom/NativeActivity"
          }
          findings.push({
            severity: "ok",
            category: "android",
            message: "Android entry manifest '\{and_pkg}/AndroidManifest.xml' parsed cleanly (activity=\{act})",
            hint: "",
          })
        }
        Err(e) =>
          findings.push({
            severity: "error",
            category: "android",
            message: "Invalid XML in '\{and_pkg}/AndroidManifest.xml': \{e}",
            hint: "Fix AndroidManifest.xml syntax",
          })
      }
    } else {
      findings.push({
        severity: "ok",
        category: "android",
        message: "Android entry '\{and_pkg}' uses generated AndroidManifest.xml (minSdk=\{self.manifest.android.min_sdk}, targetSdk=\{self.manifest.android.target_sdk})",
        hint: "",
      })
    }
    let lib_slug = self.manifest.app.slug.replace_all(old="-", new="_")
    for tid in ["android-arm64", "android-x86_64", "android-universal"] {
      let unstripped = join_path(
        join_path(join_path(self.out_dir, tid), "symbols"),
        "lib\{lib_slug}.unstripped.so",
      )
      if (@CoreFfi.fs_is_file(unstripped) catch { _ => false }) {
        let info = @CoreFfi.inspect_elf(unstripped) catch { _ => continue }
        if info.is_elf && info.is_shared {
          let needed = @Pack.inspect_elf_needed_libs(unstripped)
          findings.push({
            severity: "ok",
            category: "android",
            message: "Verified \{tid} ELF shared library (e_machine=\{info.machine}, DT_NEEDED=\{needed.length()})",
            hint: "",
          })
        } else {
          findings.push({
            severity: "error",
            category: "android",
            message: "\{tid} native library '\{unstripped}' is not an ELF shared object (ET_DYN)",
            hint: "Ensure Android entry uses pkgtype(kind: \"foreign_library\")",
          })
        }
      }
      let tid_dir = join_path(self.out_dir, tid)
      if (@CoreFfi.fs_is_dir(tid_dir) catch { _ => false }) {
        let entries = @CoreFfi.fs_list_dir(tid_dir) catch { _ => [] }
        for f in entries {
          if f.has_suffix(".aab") {
            let aab_path = join_path(tid_dir, f)
            match (Ok(inspect_artifact(aab_path)) catch { e => Err(e) }) {
              Ok(rep) => {
                if rep.ok && rep.warnings.is_empty() {
                  findings.push({
                    severity: "ok",
                    category: "android",
                    message: "AAB '\{aab_path}' structure and JAR signature verified",
                    hint: "",
                  })
                } else {
                  let detail = rep.warnings.join("; ")
                  findings.push({
                    severity: if !rep.ok {
                      "error"
                    } else {
                      "warn"
                    },
                    category: "android",
                    message: "AAB '\{aab_path}' audit issue: \{detail}",
                    hint: "Re-run `mx pack -t \{tid} -f aab`",
                  })
                }
                if tid == "android-universal" {
                  let mut abis_str = ""
                  for kv in rep.fields {
                    if kv.0 == "native_abis" {
                      abis_str = kv.1
                      break
                    }
                  }
                  let has_arm64 = abis_str.contains("arm64-v8a")
                  let has_x64 = abis_str.contains("x86_64")
                  if has_arm64 && has_x64 {
                    findings.push({
                      severity: "ok",
                      category: "android",
                      message: "Universal AAB '\{f}' contains both arm64-v8a and x86_64 native slices",
                      hint: "",
                    })
                  } else {
                    findings.push({
                      severity: "error",
                      category: "android",
                      message: "Universal AAB '\{f}' is missing expected ABI slices (found: '\{abis_str}')",
                      hint: "Re-run `mx pack -t android-universal -f aab`",
                    })
                  }
                }
              }
              Err(e) =>
                findings.push({
                  severity: "error",
                  category: "android",
                  message: "Failed to inspect AAB '\{aab_path}': \{e}",
                  hint: "Re-run `mx pack -t \{tid} -f aab`",
                })
            }
            continue
          }
          if !f.has_suffix(".apk") {
            continue
          }
          let apk_path = join_path(tid_dir, f)
          let tmp_dir = make_unique_inspect_tmp("mx-check-apk")
          let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }
          let extracted = match
            (Ok(@CoreFfi.fs_extract_zip(apk_path, tmp_dir)) catch {
              e => Err(e)
            }) {
            Ok(_) => true
            Err(e) => {
              findings.push({
                severity: "error",
                category: "android",
                message: "Failed to unpack APK '\{apk_path}' for AXML audit: \{e}",
                hint: "Re-run `mx pack -t \{tid}`",
              })
              false
            }
          }
          if extracted {
            let bin_manifest = join_path(tmp_dir, "AndroidManifest.xml")
            let arsc_path = join_path(tmp_dir, "resources.arsc")
            let axml_bytes = @CoreFfi.fs_read_bytes(bin_manifest) catch {
              _ => b""
            }
            let arsc_bytes : Bytes? = if (@CoreFfi.fs_is_file(arsc_path) catch {
                _ => false
              }) {
              Some(@CoreFfi.fs_read_bytes(arsc_path)) catch {
                _ => None
              }
            } else {
              None
            }
            if axml_bytes.is_empty() {
              findings.push({
                severity: "error",
                category: "android",
                message: "APK '\{apk_path}' is missing compiled AndroidManifest.xml",
                hint: "Re-run `mx pack -t \{tid}`",
              })
            } else {
              match
                (Ok(@Axml.inspect_android_manifest(axml_bytes, arsc_bytes~)) catch {
                  e => Err(e)
                }) {
                Ok(sum) => {
                  let expected_pkg = if self.manifest.android.application_id
                    .trim()
                    .is_empty() {
                    sanitize_android_id(self.manifest.app.id)
                  } else {
                    self.manifest.android.application_id.trim().to_owned()
                  }
                  if !sum.package_id.is_empty() &&
                    sum.package_id != expected_pkg {
                    findings.push({
                      severity: "error",
                      category: "android",
                      message: "APK '\{f}' AXML package '\{sum.package_id}' does not match expected '\{expected_pkg}'",
                      hint: "Check [android].application_id in mbt-app.toml",
                    })
                  }
                  if !sum.has_main_launcher {
                    findings.push({
                      severity: "error",
                      category: "android",
                      message: "APK '\{f}' AXML has no MAIN+LAUNCHER activity (app will not appear in Android launcher)",
                      hint: "Ensure an <activity> declares android.intent.action.MAIN + android.intent.category.LAUNCHER",
                    })
                  }
                  let missing_perms : Array[String] = []
                  for req in caps.android_permissions {
                    if !sum.permissions.contains(req) {
                      missing_perms.push(req)
                    }
                  }
                  if !missing_perms.is_empty() {
                    let miss_str = missing_perms.join(", ")
                    findings.push({
                      severity: "warn",
                      category: "android",
                      message: "APK '\{f}' AXML is missing declared permissions: \{miss_str}",
                      hint: "Re-run `mx pack -t \{tid}` or add them to your custom AndroidManifest.xml",
                    })
                  }
                  let min_s = match sum.min_sdk {
                    Some(v) => "\{v}"
                    None => "?"
                  }
                  let tgt_s = match sum.target_sdk {
                    Some(v) => "\{v}"
                    None => "?"
                  }
                  findings.push({
                    severity: "ok",
                    category: "android",
                    message: "APK '\{f}' binary AndroidManifest.xml (AXML) verified (pkg=\{sum.package_id}, minSdk=\{min_s}, targetSdk=\{tgt_s}, perms=\{sum.permissions.length()}, launcher=\{sum.has_main_launcher})",
                    hint: "",
                  })
                  if tid == "android-universal" {
                    let has_arm64 = @CoreFfi.fs_is_dir(
                      join_path(tmp_dir, "lib/arm64-v8a"),
                    ) catch {
                      _ => false
                    }
                    let has_x64 = @CoreFfi.fs_is_dir(
                      join_path(tmp_dir, "lib/x86_64"),
                    ) catch {
                      _ => false
                    }
                    if has_arm64 && has_x64 {
                      findings.push({
                        severity: "ok",
                        category: "android",
                        message: "Universal APK '\{f}' contains both arm64-v8a and x86_64 native slices",
                        hint: "",
                      })
                    } else {
                      findings.push({
                        severity: "error",
                        category: "android",
                        message: "Universal APK '\{f}' is missing expected ABI slices (arm64-v8a=\{has_arm64}, x86_64=\{has_x64})",
                        hint: "Re-run `mx pack -t android-universal -f apk`",
                      })
                    }
                  }
                }
                Err(e) =>
                  findings.push({
                    severity: "error",
                    category: "android",
                    message: "Failed to decode binary AndroidManifest.xml in '\{apk_path}': \{e}",
                    hint: "Inspect aapt2 packaging step",
                  })
              }
            }
          }
          let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }
        }
      }
    }
  }

  // Validate Windows WinUI 3 runtime prerequisites
  if @Manifest.resolve_entry_pkg(self.manifest, "windows") is Some(_) &&
    matches_target_filter(target_filter, "windows") {
    let backend = self.manifest.windows.ui_backend.trim().to_lower()
    if backend == "winui3" {
      let ver = if self.manifest.windows.winappsdk.trim().is_empty() {
        "1.8"
      } else {
        self.manifest.windows.winappsdk.trim().to_owned()
      }
      let arch = if self.manifest.windows.arch.trim().to_lower() == "arm64" {
        "arm64"
      } else {
        "x64"
      }
      let mode = self.manifest.windows.winappsdk_mode.trim().to_lower()
      match @Sdk.discover_winappsdk_dir(version=ver, arch~) {
        Some(rt_dir) =>
          if mode == "self-contained" || mode.is_empty() {
            let has_dll = @CoreFfi.fs_is_file(
              join_path(rt_dir, "Microsoft.WindowsAppRuntime.dll"),
            ) catch {
              _ => false
            }
            let has_pri = @CoreFfi.fs_is_file(
              join_path(rt_dir, "resources.pri"),
            ) catch {
              _ => false
            }
            if has_dll && has_pri {
              findings.push({
                severity: "ok",
                category: "windows",
                message: "WinAppSDK \{ver} (\{arch}) self-contained runtime verified (Microsoft.WindowsAppRuntime.dll + resources.pri)",
                hint: "",
              })
            } else {
              findings.push({
                severity: "error",
                category: "windows",
                message: "WinAppSDK \{ver} (\{arch}) at '\{rt_dir}' is missing Microsoft.WindowsAppRuntime.dll or resources.pri",
                hint: "Run `mx sdk install winappsdk --version \{ver} --arch \{arch} --accept-ms-license`",
              })
            }
          } else {
            findings.push({
              severity: "ok",
              category: "windows",
              message: "WinAppSDK \{ver} (\{arch}) ready for mode '\{mode}'",
              hint: "",
            })
          }
        None =>
          findings.push({
            severity: "warn",
            category: "windows",
            message: "WinAppSDK \{ver} (\{arch}) cache not installed on this host (needed to pack WinUI 3)",
            hint: "Run `mx sdk install winappsdk --version \{ver} --arch \{arch} --accept-ms-license`",
          })
      }
    }
  }

  // Validate Linux ELF artifacts & inferred .deb Depends
  if @Manifest.resolve_entry_pkg(self.manifest, "linux") is Some(_) &&
    matches_target_filter(target_filter, "linux") {
    let mut checked_any = false
    for tid in ["linux-x86_64", "linux-arm64"] {
      let dbg_bin = join_path(
        join_path(join_path(self.out_dir, tid), "symbols"),
        "\{self.manifest.app.slug}.debug",
      )
      if (@CoreFfi.fs_is_file(dbg_bin) catch { _ => false }) {
        checked_any = true
        let info = @CoreFfi.inspect_elf(dbg_bin) catch { _ => continue }
        let expected_mach = if tid == "linux-arm64" { 183 } else { 62 }
        if !info.is_elf || info.machine != expected_mach {
          findings.push({
            severity: "error",
            category: "linux",
            message: "\{tid} ELF mismatch for '\{dbg_bin}' (is_elf=\{info.is_elf}, e_machine=\{info.machine})",
            hint: "Re-run `mx pack -t \{tid}`",
          })
        } else {
          let deps = @Pack.infer_deb_depends_from_elf(
            dbg_bin,
            self.manifest.linux.depends,
          )
          match @Pack.inspect_elf_max_glibc(dbg_bin) {
            Some(max_g) =>
              if @Pack.glibc_exceeds(max_g, self.manifest.linux.min_glibc) {
                findings.push({
                  severity: "warn",
                  category: "linux",
                  message: "\{tid} ELF requires GLIBC_\{max_g}, which exceeds [linux].min_glibc=\{self.manifest.linux.min_glibc} (likely from a prebuilt staticlib)",
                  hint: "Raise [linux].min_glibc or rebuild vendor static libraries targeting glibc \{self.manifest.linux.min_glibc}",
                })
              } else {
                findings.push({
                  severity: "ok",
                  category: "linux",
                  message: "\{tid} ELF verified (e_machine=\{info.machine}, max_glibc=GLIBC_\{max_g} <= \{self.manifest.linux.min_glibc}, deb Depends='\{deps}')",
                  hint: "",
                })
              }
            None =>
              findings.push({
                severity: "ok",
                category: "linux",
                message: "\{tid} ELF verified (e_machine=\{info.machine}, min_glibc=\{self.manifest.linux.min_glibc}, deb Depends='\{deps}')",
                hint: "",
              })
          }
        }
      }
    }
    if !checked_any {
      findings.push({
        severity: "ok",
        category: "linux",
        message: "Linux config valid (min_glibc=\{self.manifest.linux.min_glibc}, formats=\{self.manifest.linux.formats.join(",")})",
        hint: "",
      })
    }
  }

  { findings, }
}
