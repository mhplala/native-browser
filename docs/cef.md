# CEF Setup

This project embeds Chromium through CEF.

Run:

```bash
./scripts/bootstrap-cef.sh
```

The script downloads the latest stable macOS arm64 standard CEF archive from the CEF automated builds index, verifies its SHA1, extracts it into `Vendor/CEF/`, and points `Vendor/CEF/current` at the active distribution.

On May 25, 2026 the index resolved the current macOS arm64 standard build to:

```text
cef_binary_144.0.26+g8b05ce5+chromium-144.0.7559.252_macosarm64.tar.bz2
```

Large CEF files stay outside git. The app bundle copies these runtime pieces during `scripts/build.sh --with-cef`:

- `Chromium Embedded Framework.framework` to `NativeBrowser.app/Contents/Frameworks/`
- `NativeBrowser Helper.app` to `NativeBrowser.app/Contents/Frameworks/`
- CEF resources that are already inside the framework bundle

The helper app is required on macOS because CEF runs renderer and GPU work in separate subprocesses.
