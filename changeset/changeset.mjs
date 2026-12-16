#!/usr/bin/env node
// Changesets-compatible version & changelog manager for MoonBit + mx.jsonc (or mx.toml) apps.
// Zero external dependencies; reads/writes .changeset/*.md, mx.jsonc, moon.mod, CHANGELOG.md.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";

const BUMP_RANK = { patch: 1, minor: 2, major: 3 };

function usage(code = 0) {
  console.error(`Usage:
  changeset.mjs status [--dir <path>]
  changeset.mjs version [--dir <path>] [--changelog <path>]
  changeset.mjs extract-notes --version <ver> [--dir <path>] [--changelog <path>] [--out <path>]`);
  process.exit(code);
}

function parseArgs(argv) {
  const args = argv.slice(2);
  if (args.length === 0 || args[0] === "-h" || args[0] === "--help") {
    usage(0);
  }
  const cmd = args[0];
  const opts = { dir: ".", changelog: "CHANGELOG.md", version: "", out: "" };
  for (let i = 1; i < args.length; i++) {
    const a = args[i];
    if (a === "--dir" && i + 1 < args.length) {
      opts.dir = args[++i];
    } else if (a === "--changelog" && i + 1 < args.length) {
      opts.changelog = args[++i];
    } else if (a === "--version" && i + 1 < args.length) {
      opts.version = args[++i];
    } else if (a === "--out" && i + 1 < args.length) {
      opts.out = args[++i];
    } else {
      console.error(`Unknown argument: ${a}`);
      usage(2);
    }
  }
  return { cmd, opts };
}

function parseSemver(ver) {
  const clean = ver.trim().replace(/^v/, "");
  const m = clean.match(/^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/);
  if (!m) {
    throw new Error(`Invalid semver version: "${ver}"`);
  }
  return {
    major: Number(m[1]),
    minor: Number(m[2]),
    patch: Number(m[3]),
    prerelease: m[4] || "",
  };
}

function bumpSemver(ver, bump) {
  const s = parseSemver(ver);
  if (bump === "major") return `${s.major + 1}.0.0`;
  if (bump === "minor") return `${s.major}.${s.minor + 1}.0`;
  if (bump === "patch") return `${s.major}.${s.minor}.${s.patch + 1}`;
  throw new Error(`Unsupported bump type: "${bump}"`);
}

function maxBump(a, b) {
  if (!a) return b;
  if (!b) return a;
  return BUMP_RANK[a] >= BUMP_RANK[b] ? a : b;
}

function stripJsonc(raw) {
  const src = raw.charCodeAt(0) === 0xfeff ? raw.slice(1) : raw;
  let noComments = "";
  let inStr = false;
  for (let i = 0; i < src.length; i++) {
    const ch = src[i];
    if (inStr) {
      noComments += ch;
      if (ch === "\\" && i + 1 < src.length) {
        noComments += src[++i];
      } else if (ch === '"') {
        inStr = false;
      }
      continue;
    }
    if (ch === '"') {
      inStr = true;
      noComments += ch;
    } else if (ch === "/" && src[i + 1] === "/") {
      i += 2;
      while (i < src.length && src[i] !== "\n") i++;
      if (i < src.length) noComments += "\n";
    } else if (ch === "/" && src[i + 1] === "*") {
      i += 2;
      let closed = false;
      while (i + 1 < src.length) {
        if (src[i] === "*" && src[i + 1] === "/") {
          i += 1;
          closed = true;
          break;
        }
        if (src[i] === "\n") noComments += "\n";
        i++;
      }
      if (!closed) {
        throw new Error("Unterminated block comment in mx.jsonc");
      }
    } else {
      noComments += ch;
    }
  }
  let out = "";
  let inStr2 = false;
  for (let i = 0; i < noComments.length; i++) {
    const ch = noComments[i];
    if (inStr2) {
      out += ch;
      if (ch === "\\" && i + 1 < noComments.length) {
        out += noComments[++i];
      } else if (ch === '"') {
        inStr2 = false;
      }
      continue;
    }
    if (ch === '"') {
      inStr2 = true;
      out += ch;
    } else if (ch === ",") {
      let k = i + 1;
      while (k < noComments.length && /\s/.test(noComments[k])) k++;
      if (k < noComments.length && (noComments[k] === "}" || noComments[k] === "]")) {
        continue;
      }
      out += ch;
    } else {
      out += ch;
    }
  }
  return out;
}

function isJsoncManifest(mxPath, raw) {
  if (mxPath.endsWith(".jsonc") || mxPath.endsWith(".json")) return true;
  const trimmed = raw.replace(/^\uFEFF/, "").trimStart();
  return trimmed.startsWith("{") || trimmed.startsWith("//") || trimmed.startsWith("/*");
}

function resolveMxPath(dir) {
  const jsoncPath = path.join(dir, "mx.jsonc");
  if (fs.existsSync(jsoncPath)) return jsoncPath;
  const tomlPath = path.join(dir, "mx.toml");
  if (fs.existsSync(tomlPath)) return tomlPath;
  throw new Error(`mx.jsonc (or mx.toml) not found in ${dir}`);
}

function readMxManifest(dir) {
  const mxPath = resolveMxPath(dir);
  const raw = fs.readFileSync(mxPath, "utf8");
  if (isJsoncManifest(mxPath, raw)) {
    const parsed = JSON.parse(stripJsonc(raw));
    const app = parsed && typeof parsed.app === "object" && parsed.app ? parsed.app : {};
    const version = String(app.version || "").trim();
    const slug = String(app.slug || "").trim();
    const name = String(app.name || "").trim();
    if (!version) {
      throw new Error(`Missing app.version in ${mxPath}`);
    }
    return { mxPath, raw, version, slug, name };
  }
  const lines = raw.split(/\r?\n/);
  let inApp = false;
  let version = "";
  let slug = "";
  let name = "";
  for (const line of lines) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const sec = trimmed.match(/^\[([^\]]+)\]$/);
    if (sec) {
      inApp = sec[1].trim() === "app";
      continue;
    }
    if (!inApp) continue;
    const kv = trimmed.match(/^([A-Za-z0-9_]+)\s*=\s*"([^"]*)"/);
    if (!kv) continue;
    if (kv[1] === "version") version = kv[2];
    if (kv[1] === "slug") slug = kv[2];
    if (kv[1] === "name") name = kv[2];
  }
  if (!version) {
    throw new Error(`Missing [app].version in ${mxPath}`);
  }
  return { mxPath, raw, version, slug, name };
}

function updateMxJsoncVersion(raw, mxPath, newVersion) {
  const eol = raw.includes("\r\n") ? "\r\n" : "\n";
  const lines = raw.split(/\r?\n/);
  let depth = 0;
  let inApp = false;
  let inBlockComment = false;
  let replaced = false;
  const out = lines.map((line) => {
    if (replaced) return line;
    let clean = "";
    let inStr = false;
    for (let i = 0; i < line.length; i++) {
      const ch = line[i];
      if (inBlockComment) {
        if (ch === "*" && line[i + 1] === "/") {
          inBlockComment = false;
          i++;
        }
        continue;
      }
      if (inStr) {
        clean += ch;
        if (ch === "\\" && i + 1 < line.length) {
          clean += line[++i];
        } else if (ch === '"') {
          inStr = false;
        }
        continue;
      }
      if (ch === '"') {
        inStr = true;
        clean += ch;
      } else if (ch === "/" && line[i + 1] === "/") {
        break;
      } else if (ch === "/" && line[i + 1] === "*") {
        inBlockComment = true;
        i++;
      } else {
        clean += ch;
      }
    }
    if (!inApp && depth === 1 && /^\s*"app"\s*:\s*\{/.test(clean)) {
      inApp = true;
    }
    if (inApp && depth === 2 && /^\s*"version"\s*:\s*"[^"]*"/.test(clean)) {
      const m = line.match(/^(\s*"version"\s*:\s*")([^"]*)(".*)$/);
      if (m) {
        replaced = true;
        return `${m[1]}${newVersion}${m[3]}`;
      }
    }
    let inStrDepth = false;
    for (let i = 0; i < clean.length; i++) {
      const ch = clean[i];
      if (inStrDepth) {
        if (ch === "\\" && i + 1 < clean.length) i++;
        else if (ch === '"') inStrDepth = false;
        continue;
      }
      if (ch === '"') inStrDepth = true;
      else if (ch === "{") depth++;
      else if (ch === "}") {
        depth--;
        if (inApp && depth < 2) inApp = false;
      }
    }
    return line;
  });
  if (!replaced) {
    throw new Error(`Could not update app.version in ${mxPath}`);
  }
  return out.join(eol);
}

function updateMxVersion(mxPath, newVersion) {
  const raw = fs.readFileSync(mxPath, "utf8");
  if (isJsoncManifest(mxPath, raw)) {
    fs.writeFileSync(mxPath, updateMxJsoncVersion(raw, mxPath, newVersion), "utf8");
    return;
  }
  const eol = raw.includes("\r\n") ? "\r\n" : "\n";
  const lines = raw.split(/\r?\n/);
  let inApp = false;
  let replaced = false;
  const out = lines.map((line) => {
    const trimmed = line.trim();
    const sec = trimmed.match(/^\[([^\]]+)\]$/);
    if (sec) {
      inApp = sec[1].trim() === "app";
      return line;
    }
    if (inApp && !replaced) {
      const m = line.match(/^(\s*version\s*=\s*")([^"]*)(".*)$/);
      if (m) {
        replaced = true;
        return `${m[1]}${newVersion}${m[3]}`;
      }
    }
    return line;
  });
  if (!replaced) {
    throw new Error(`Could not update [app].version in ${mxPath}`);
  }
  fs.writeFileSync(mxPath, out.join(eol), "utf8");
}

function updateMoonModVersion(dir, newVersion) {
  const modPath = path.join(dir, "moon.mod");
  if (!fs.existsSync(modPath)) return false;
  const raw = fs.readFileSync(modPath, "utf8");
  const eol = raw.includes("\r\n") ? "\r\n" : "\n";
  const lines = raw.split(/\r?\n/);
  let replaced = false;
  // Support MoonBit DSL (`version = "x.y.z"`) and legacy JSON (`"version": "x.y.z"`).
  const out = lines.map((line) => {
    if (replaced) return line;
    const dsl = line.match(/^(\s*version\s*=\s*")([^"]*)(".*)$/);
    if (dsl) {
      replaced = true;
      return `${dsl[1]}${newVersion}${dsl[3]}`;
    }
    const json = line.match(/^(\s*"version"\s*:\s*")([^"]*)(".*)$/);
    if (json) {
      replaced = true;
      return `${json[1]}${newVersion}${json[3]}`;
    }
    return line;
  });
  if (replaced) {
    fs.writeFileSync(modPath, out.join(eol), "utf8");
  }
  return replaced;
}

function parseChangesetFile(filePath) {
  const raw = fs.readFileSync(filePath, "utf8");
  const m = raw.match(/^---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$/);
  if (!m) {
    throw new Error(`Invalid changeset frontmatter in ${filePath} (expected --- ... ---)`);
  }
  const fmLines = m[1].split(/\r?\n/);
  let bump = null;
  for (const line of fmLines) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    // Matches `bump: minor` OR `"design-studio": patch` OR `opraying/design-studio: major`
    const kv = trimmed.match(/^(?:"([^"]+)"|'([^']+)'|([A-Za-z0-9_./@-]+))\s*:\s*(patch|minor|major)\s*$/);
    if (!kv) {
      throw new Error(`Invalid frontmatter line in ${filePath}: "${line}" (expected "bump: patch|minor|major" or "<pkg>: patch|minor|major")`);
    }
    bump = maxBump(bump, kv[4]);
  }
  if (!bump) {
    throw new Error(`No bump level declared in ${filePath}`);
  }
  const summary = m[2].trim();
  if (!summary) {
    throw new Error(`Empty changeset summary in ${filePath}`);
  }
  return {
    file: path.basename(filePath),
    path: filePath,
    bump,
    summary,
  };
}

function loadPendingChangesets(dir) {
  const csDir = path.join(dir, ".changeset");
  if (!fs.existsSync(csDir)) return [];
  const entries = fs
    .readdirSync(csDir)
    .filter((name) => {
      if (!name.endsWith(".md")) return false;
      if (name.startsWith(".")) return false;
      if (name.toLowerCase() === "readme.md") return false;
      return fs.statSync(path.join(csDir, name)).isFile();
    })
    .sort();
  return entries.map((name) => parseChangesetFile(path.join(csDir, name)));
}

function gitTagExists(dir, tag) {
  try {
    const out = execFileSync("git", ["tag", "-l", tag], {
      cwd: dir,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    return out === tag;
  } catch {
    return false;
  }
}

function formatSummaryBullet(summary) {
  const lines = summary.split(/\r?\n/);
  const first = lines[0].replace(/^[-*]\s+/, "");
  if (lines.length === 1) return `- ${first}`;
  const rest = lines
    .slice(1)
    .map((l) => (l.trim() ? `  ${l}` : ""))
    .join("\n");
  return `- ${first}\n${rest}`;
}

function formatChangelogSection(version, entries) {
  const today = new Date().toISOString().slice(0, 10);
  const groups = [
    ["Major Changes", entries.filter((e) => e.bump === "major")],
    ["Minor Changes", entries.filter((e) => e.bump === "minor")],
    ["Patch Changes", entries.filter((e) => e.bump === "patch")],
  ];
  const parts = [`## [${version}] - ${today}`, ""];
  for (const [heading, items] of groups) {
    if (items.length === 0) continue;
    parts.push(`### ${heading}`, "");
    for (const item of items) {
      parts.push(formatSummaryBullet(item.summary));
    }
    parts.push("");
  }
  return parts.join("\n");
}

function prependChangelog(changelogPath, sectionText) {
  if (!fs.existsSync(changelogPath)) {
    fs.writeFileSync(changelogPath, `# Changelog\n\n${sectionText}`, "utf8");
    return;
  }
  const raw = fs.readFileSync(changelogPath, "utf8");
  const lines = raw.split(/\r?\n/);
  const firstReleaseIdx = lines.findIndex((l) => /^##\s+/.test(l));
  if (firstReleaseIdx === -1) {
    const base = raw.trimEnd();
    fs.writeFileSync(changelogPath, `${base}\n\n${sectionText}`, "utf8");
    return;
  }
  const head = lines.slice(0, firstReleaseIdx).join("\n").trimEnd();
  const tail = lines.slice(firstReleaseIdx).join("\n").trimStart();
  const prefix = head ? `${head}\n\n` : "";
  fs.writeFileSync(changelogPath, `${prefix}${sectionText}${tail}\n`, "utf8");
}

function extractChangelogNotes(changelogPath, version) {
  if (!fs.existsSync(changelogPath)) return "";
  const clean = version.trim().replace(/^v/, "");
  if (!clean) return "";
  const raw = fs.readFileSync(changelogPath, "utf8");
  const lines = raw.split(/\r?\n/);
  const escaped = clean.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const headerRe = new RegExp(`^##\\s+(?:\\[${escaped}\\]|${escaped})(?:\\s|$)`);
  const startIdx = lines.findIndex((l) => headerRe.test(l));
  if (startIdx === -1) return "";
  let endIdx = lines.length;
  for (let i = startIdx + 1; i < lines.length; i++) {
    if (/^##\s+/.test(lines[i])) {
      endIdx = i;
      break;
    }
  }
  return lines.slice(startIdx + 1, endIdx).join("\n").trim();
}

function cmdStatus(dir) {
  const manifest = readMxManifest(dir);
  const entries = loadPendingChangesets(dir);
  let overallBump = null;
  for (const e of entries) {
    overallBump = maxBump(overallBump, e.bump);
  }
  const nextVersion = overallBump ? bumpSemver(manifest.version, overallBump) : manifest.version;
  const currentTag = `v${manifest.version}`;
  const tagExists = gitTagExists(dir, currentTag);
  const shouldRelease = entries.length === 0 && !tagExists;
  return {
    pendingCount: entries.length,
    hasChangesets: entries.length > 0,
    currentVersion: manifest.version,
    nextVersion,
    bump: overallBump || "none",
    currentTag,
    nextTag: `v${nextVersion}`,
    tagExists,
    shouldRelease,
    slug: manifest.slug,
    appName: manifest.name,
    entries: entries.map(({ file, bump, summary }) => ({ file, bump, summary })),
  };
}

function cmdVersion(dir, changelogRel) {
  const status = cmdStatus(dir);
  if (status.pendingCount === 0) {
    return { updated: false, ...status, prBody: "" };
  }
  const entries = loadPendingChangesets(dir);
  const mxPath = resolveMxPath(dir);
  const changelogPath = path.isAbsolute(changelogRel) ? changelogRel : path.join(dir, changelogRel);

  updateMxVersion(mxPath, status.nextVersion);
  const moonModUpdated = updateMoonModVersion(dir, status.nextVersion);
  const section = formatChangelogSection(status.nextVersion, entries);
  prependChangelog(changelogPath, section);

  for (const e of entries) {
    fs.unlinkSync(e.path);
  }

  const prBody = [
    `This PR was automatically generated by \`mx\` changesets.`,
    ``,
    `- **Next version**: \`${status.currentVersion}\` → \`${status.nextVersion}\` (\`${status.bump}\`)`,
    `- **Consumed changesets**: ${entries.map((e) => `\`${e.file}\``).join(", ")}`,
    ``,
    `Merging this PR into \`main\` will trigger the multi-platform release & GitHub Pages preview for \`v${status.nextVersion}\`.`,
    ``,
    `---`,
    ``,
    section.trim(),
  ].join("\n");

  return {
    updated: true,
    ...status,
    moonModUpdated,
    changelogPath,
    prBody,
  };
}

const { cmd, opts } = parseArgs(process.argv);
const rootDir = path.resolve(opts.dir);

if (cmd === "status") {
  console.log(JSON.stringify(cmdStatus(rootDir), null, 2));
} else if (cmd === "version") {
  console.log(JSON.stringify(cmdVersion(rootDir, opts.changelog), null, 2));
} else if (cmd === "extract-notes") {
  if (!opts.version) {
    console.error("--version is required for extract-notes");
    process.exit(2);
  }
  const changelogPath = path.isAbsolute(opts.changelog)
    ? opts.changelog
    : path.join(rootDir, opts.changelog);
  const notes = extractChangelogNotes(changelogPath, opts.version);
  if (opts.out) {
    fs.writeFileSync(opts.out, notes ? `${notes}\n` : "", "utf8");
  } else {
    process.stdout.write(notes ? `${notes}\n` : "");
  }
} else {
  console.error(`Unknown command: ${cmd}`);
  usage(2);
}
