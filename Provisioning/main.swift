// Stub entry point for the Xcode "provisioning shell" target.
//
// This file exists so Xcode has a buildable target with bundle ID
// dev.steve.nativebrowser — Xcode then drives the App ID + provisioning
// profile flow from Signing & Capabilities. The actual browser is built
// from Sources/ via scripts/build.sh and never goes through this target.
//
// If you accidentally Run this in Xcode you'll see a 1×1 empty window —
// that's fine, just quit it. The profile we care about gets created the
// first time Xcode resolves signing, before any build runs.

import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.run()
