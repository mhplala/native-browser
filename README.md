# Native Browser

A macOS browser built on Chromium Embedded Framework — but with a build pipeline that recovers the things stock CEF gives up.

**Why exist:** Spotify CDN's CEF (what every CEF app uses) ships with `proprietary_codecs=false`. That means H.264, AAC, HEVC — the codecs powering X/Twitter video, YouTube live, TikTok, AAC streaming on Apple Music / Spotify web, WebRTC H.264 in Google Meet — all silently fail to play. This project builds CEF from Chromium source with `proprietary_codecs=true ffmpeg_branding=Chrome` so you get the same media stack Google Chrome ships with, then layers a native Swift / AppKit UI on top.

> Status: usable but personal. macOS Apple Silicon only. Touch ID passkey signing pipeline assumes my Apple developer team — strip / replace the codesign identities in `scripts/build.sh` for your own.

---

## Features

- ✅ Multi-tab (native pill items in the toolbar, Cmd+T / Cmd+W / Cmd+1..9)
- ✅ Native macOS chrome — NSToolbar, NSWindow, no Electron
- ✅ **H.264 / AAC / HEVC / HLS** video playback (self-built CEF with proprietary codecs)
- ✅ Persistent cookies + session (login state survives restarts)
- ✅ Touch ID + iCloud passkeys (WebAuthn platform authenticator)
- ✅ AI page summarize (Cmd+Shift+S or ✨ toolbar) — streams via CEF's native net stack to any OpenAI-compatible endpoint
- ✅ Set as default browser (handles http://, https://)
- ✅ Bookmarks + Read Later + new-tab page with weather widget
- ✅ Address bar autocomplete (local history + DuckDuckGo)
- ✅ 120 Hz ProMotion / HiDPI / native input / IME / DevTools / pinch zoom / spellcheck / PDF viewer — all from Chromium's child-window integration

See [`docs/roadmap.html`](docs/roadmap.html) for the capability map (anti-fingerprint, net-stack ad block, more AI integration).

---

## Build

### Prerequisites

| | |
|---|---|
| macOS | 14+ (tested 26 / Tahoe) |
| Architecture | Apple Silicon only |
| Xcode | Full Xcode.app (not just Command Line Tools) |
| Disk space | ~120 GB free if building CEF from source |

### Path A — Quick (stock CEF, no proprietary codecs)

```bash
./scripts/bootstrap-cef.sh        # downloads stock CEF from Spotify CDN
./scripts/build-cef-wrapper.sh    # builds libcef_dll_wrapper.a
./scripts/build.sh --with-cef     # builds + signs NativeBrowser.app
./scripts/run.sh
```

Result: working browser, but MP4/H.264 video on X.com / TikTok / etc. won't play.

### Path B — Full (self-compiled CEF with proprietary codecs)

```bash
# One-time toolchain prep
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
xcodebuild -downloadComponent MetalToolchain   # ~688 MB

# One-time depot_tools + CEF automation prep
mkdir -p ~/chromium_git && cd ~/chromium_git
git clone https://chromium.googlesource.com/chromium/tools/depot_tools.git
curl -O https://bitbucket.org/chromiumembedded/cef/raw/master/tools/automate/automate-git.py

# Build chromium + CEF (4–6 hours on M-series, ~70 GB disk)
cd /path/to/this/repo
./scripts/build-cef-codecs.sh

# Wire in the self-built distrib + build app
CEF_BUILD_TYPE=local ./scripts/bootstrap-cef.sh
./scripts/build-cef-wrapper.sh
./scripts/build.sh --with-cef
./scripts/run.sh
```

Now MP4/H.264/HLS plays.

> The first chromium clone is ~30 GB and notoriously fragile on flaky networks. If it dies mid-clone, just re-run `build-cef-codecs.sh` — `gclient sync` is idempotent. The `automate-git.py` retry budget is limited, so you may need a few iterations.

---

## Configure AI Summarize

`Cmd+Shift+S` or the ✨ toolbar icon streams an LLM summary of the current page. Defaults to OpenAI `gpt-4o-mini`. Configure once via Terminal:

```bash
# Required: API token for whichever endpoint you point at
defaults write app.steve.nativebrowser LLMBearerToken 'sk-...'

# Optional: switch to a different endpoint / model
defaults write app.steve.nativebrowser LLMEndpoint 'https://api.anthropic.com/v1/messages'
defaults write app.steve.nativebrowser LLMModel    'claude-3-5-sonnet-20241022'

# Optional: force chromium through a proxy (useful in restricted networks)
defaults write app.steve.nativebrowser ChromiumProxy 'http://127.0.0.1:7897'
```

The token stays in your local user defaults; nothing leaves your machine except the API call to the endpoint you point at.

---

## Architecture (one paragraph)

`BrowserAppDelegate` boots → creates `TabManager` + `BrowserWindowController` (NSToolbar + tab views). Each tab is a `ChromiumBrowserHost` wrapping a `CEFBrowserBridge` (Obj-C) that owns the underlying `CefBrowser` (C++). State flows back through `NativeBrowserClient` (C++ aggregate) → `CEFBrowserBridge` → `ChromiumBrowserHost` → observable BrowserState → UI reconciliation. CEF runs in child-window mode (it manages its own native NSView subview), so all rendering / input / focus / IME / DevTools are Chromium-native; Swift owns only the chrome. The `app://` URL scheme is wired through `AppSchemeHandler.mm` for the new-tab page and internal endpoints.

Self-built CEF and the chromium source tree live outside the repo at `~/chromium_git/`; the build scripts symlink the result into `Vendor/CEF/current/` (which is `.gitignore`d).

---

## Project layout

```
Sources/NativeBrowser/
  AI/             SummaryService + LLM streaming
  App/            AppDelegate, MainMenuBuilder, lifecycle
  Bookmarks/      Bookmarks store + JSON persistence
  Chromium/       CEFBridge.{h,mm}, ChromiumBrowserHost, helper main, scheme handler
  Core/           Shared utilities, BrowserState
  History/        Visit history (SQLite)
  ReadLater/      Read-later list
  UI/             BrowserWindow(Controller), TabPill, ProgressBar, SummaryPanel
  Weather/        New-tab weather widget

scripts/
  bootstrap-cef.sh        # download stock CEF or symlink self-built
  build-cef-codecs.sh     # build chromium + CEF from source with codecs
  build-cef-wrapper.sh    # build libcef_dll_wrapper.a
  build.sh                # build NativeBrowser.app (Swift + Obj-C++)
  run.sh                  # open the built app
  test.sh                 # Swift Package tests (non-CEF code)

docs/
  roadmap.html            # capability roadmap rendered in-browser
  superpowers/            # design specs for major refactors
```

---

## License

GPL-3.0. See [`LICENSE`](LICENSE).

If you fork and distribute a modified version, you must distribute it under GPL-3.0 with source available. Personal use, modification, and self-distribution are unrestricted.
