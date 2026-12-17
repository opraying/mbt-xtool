// Cross-platform native build, packaging, signing, and delivery CLI for MoonBit & Holt apps.

name = "opraying/xtool"

version = "0.7.0"

readme = "README.md"

license = "Apache-2.0"

keywords = [
  "xtool",
  "build",
  "cross-compile",
  "packaging",
  "android",
  "apple",
  "linux",
  "windows",
  "moonbit",
]

preferred_target = "native"

supported_targets = "native"

options(
  "--moonbit-unstable-prebuild": "scripts/prebuild.mbtx",
)

description = "Cross-platform MoonBit native app builder, unified MOON_CC/ar shim, zero-Docker cross-packager, and device runner."
