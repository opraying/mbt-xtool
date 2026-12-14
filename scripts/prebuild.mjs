import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const backend = process.env.MOON_BACKEND || "native";
if (backend !== "native" && backend !== "llvm") {
  process.stdout.write(JSON.stringify({ vars: {}, link_configs: [] }) + "\n");
  process.exit(0);
}

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(scriptDir, "..");
const targetReleaseDir = path.join(rootDir, "rust", "xtool_core", "target", "release");

function quoteIfNeeded(p) {
  const normalized = process.platform === "win32" ? p.replaceAll("\\", "/") : p;
  return normalized.includes(" ") ? `"${normalized}"` : normalized;
}

let linkFlags = "";
if (process.platform === "darwin") {
  const libA = quoteIfNeeded(path.join(targetReleaseDir, "libxtool_core.a"));
  linkFlags = `${libA} -framework Security -framework CoreFoundation -liconv`;
} else if (process.platform === "linux") {
  const libA = quoteIfNeeded(path.join(targetReleaseDir, "libxtool_core.a"));
  linkFlags = `${libA} -lpthread -ldl -lm`;
} else if (process.platform === "win32") {
  const msvcLib = path.join(targetReleaseDir, "xtool_core.lib");
  const mingwLib = path.join(targetReleaseDir, "libxtool_core.a");
  if (fs.existsSync(msvcLib) || !fs.existsSync(mingwLib)) {
    linkFlags = `${quoteIfNeeded(msvcLib)} ws2_32.lib bcrypt.lib crypt32.lib userenv.lib ntdll.lib advapi32.lib secur32.lib`;
  } else {
    linkFlags = `${quoteIfNeeded(mingwLib)} -lws2_32 -lbcrypt -lcrypt32 -luserenv -lntdll -ladvapi32 -lsecur32`;
  }
} else {
  const libA = quoteIfNeeded(path.join(targetReleaseDir, "libxtool_core.a"));
  linkFlags = `${libA} -lpthread -ldl -lm`;
}

process.stdout.write(
  JSON.stringify({
    vars: {},
    link_configs: [
      {
        package: "opraying/mbt-xtool/CoreFfi",
        link_flags: linkFlags,
      },
    ],
  }) + "\n",
);
