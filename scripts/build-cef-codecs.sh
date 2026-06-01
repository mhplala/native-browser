#!/usr/bin/env bash
# Build CEF from source with proprietary codecs (H.264 / AAC / HEVC).
#
# Why: the Spotify-CDN prebuilt CEF disables proprietary_codecs to dodge the
# MPEG-LA license question, which means MP4/H.264 video and HLS streams (x.com,
# YouTube live, etc.) silently fail to play. Building Chromium with
# `proprietary_codecs=true ffmpeg_branding=Chrome` flips the codecs back on at
# compile time — there is no runtime switch.
#
# Pre-flight (done once, by hand):
#   - sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
#   - ~/chromium_git/depot_tools  cloned
#   - ~/chromium_git/automate-git.py  downloaded (CEF official build driver)
#
# Output:
#   ~/chromium_git/chromium/src/cef/binary_distrib/
#       cef_binary_<version>_macosarm64_minimal/
#         Release/Chromium Embedded Framework.framework  ← what we replace
#         include/                                       ← CEF C++ headers
#         libcef_dll/                                    ← wrapper sources
#
# Time:  4–6h cold on Apple Silicon (Chromium first sync ~30GB).
# Disk:  ~70-100GB peak under ~/chromium_git/.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- Config ---------------------------------------------------------------
# CEF branch number = Chromium milestone build number.
# 7778 ↔ chromium 148.0.7778.180, matching our current Spotify-CDN CEF 148.
# Override with: CEF_BRANCH=8000 ./scripts/build-cef-codecs.sh
CEF_BRANCH="${CEF_BRANCH:-7778}"

# Build root — kept outside the project repo to avoid polluting git status.
CEF_BUILD_ROOT="${CEF_BUILD_ROOT:-$HOME/chromium_git}"
DEPOT_TOOLS_DIR="$CEF_BUILD_ROOT/depot_tools"
AUTOMATE_PY="$CEF_BUILD_ROOT/automate-git.py"

# --- Pre-flight checks ----------------------------------------------------
fail() { echo "ERROR: $1" >&2; exit 1; }

[[ -d /Applications/Xcode.app ]] || fail "Xcode.app not found in /Applications. Install it from the App Store."

XCODE_SELECTED="$(xcode-select -p)"
if [[ "$XCODE_SELECTED" != "/Applications/Xcode.app/Contents/Developer" ]]; then
  fail "xcode-select points at '$XCODE_SELECTED'. Run: sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer"
fi

command -v python3 >/dev/null || fail "python3 not in PATH"
[[ -d "$DEPOT_TOOLS_DIR" ]]    || fail "depot_tools missing at $DEPOT_TOOLS_DIR. Clone https://chromium.googlesource.com/chromium/tools/depot_tools.git first."
[[ -f "$AUTOMATE_PY" ]]        || fail "automate-git.py missing at $AUTOMATE_PY. Download from https://bitbucket.org/chromiumembedded/cef/raw/master/tools/automate/automate-git.py"

# Disk sanity — refuse to start with <80GB free on the build volume.
FREE_GB="$(df -g "$CEF_BUILD_ROOT" | awk 'NR==2 {print $4}')"
if [[ "$FREE_GB" -lt 80 ]]; then
  fail "Only ${FREE_GB}GB free under $CEF_BUILD_ROOT; need ~80GB minimum (~100GB recommended)."
fi

# --- depot_tools on PATH --------------------------------------------------
# Prepend so its `git`, `python`, `gclient`, `ninja`, `gn` shims win.
export PATH="$DEPOT_TOOLS_DIR:$PATH"

# Tell depot_tools we're not at Google — it otherwise tries to upload metrics.
export DEPOT_TOOLS_METRICS=0
# DO NOT set DEPOT_TOOLS_UPDATE=0 — it also blocks the cipd bootstrap that
# downloads vpython3/python3 bins. Without bootstrap, `gn gen` fails with
# "python3_bin_reldir.txt not found. need to initialize depot_tools by
# running gclient, update_depot_tools or ensure_bootstrap." Let depot_tools
# self-bootstrap normally; it won't actually push us to a new branch within
# a single build run.
# Newer Chromium expects this exact toolchain layout flag.
export GCLIENT_PY3=1

# --- GN args --------------------------------------------------------------
# Read by CEF's `cef_create_projects.sh` which forwards them to `gn gen`.
#
# proprietary_codecs=true  + ffmpeg_branding=Chrome → H.264/AAC/HEVC linked in
# is_official_build=true   → max optimization, dcheck off, matches Google Chrome
# chrome_pgo_phase=0       → skip PGO; otherwise build expects profile downloads
# dcheck_always_on=false   → silence release-build dchecks
#
# Don't set target_cpu/target_os here — automate-git.py's --arm64-build does it.
export GN_DEFINES="is_official_build=true proprietary_codecs=true ffmpeg_branding=Chrome chrome_pgo_phase=0 dcheck_always_on=false"

# --- Build banner ---------------------------------------------------------
cat <<INFO
CEF source build with proprietary codecs
  branch:       $CEF_BRANCH
  build root:   $CEF_BUILD_ROOT
  depot_tools:  $DEPOT_TOOLS_DIR
  GN_DEFINES:   $GN_DEFINES
  Xcode:        $(xcodebuild -version | head -1)
  free disk:    ${FREE_GB}GB

This run will take 4–6 hours and download ~30GB of Chromium source.
INFO

# --- Run automate-git -----------------------------------------------------
# Flags:
#   --no-depot-tools-update : we manage depot_tools ourselves
#   --no-debug-build        : release only (debug is another full build)
#   --no-debug-tests        : skip building ceftests in debug
#   --no-release-tests      : skip building ceftests in release
#   --arm64-build           : Apple Silicon
#   --build-target=cefsimple: tiny client app, not full cefclient
#   --minimal-distrib-only  : we only need framework + headers + libcef_dll
#   --no-distrib-archive    : don't tar.bz2 the output, save 5-10 min
#   --with-pgo-profiles     : NOT set (we use chrome_pgo_phase=0 instead)
exec python3 "$AUTOMATE_PY" \
  --download-dir="$CEF_BUILD_ROOT" \
  --depot-tools-dir="$DEPOT_TOOLS_DIR" \
  --no-depot-tools-update \
  --branch="$CEF_BRANCH" \
  --no-debug-build \
  --no-debug-tests \
  --no-release-tests \
  --arm64-build \
  --build-target=cefsimple \
  --minimal-distrib-only \
  --no-distrib-archive \
  --build-log-file
