import AppKit
import Foundation

@main
struct OSRInputTranslationTests {
    @MainActor
    static func main() {
        testModifierFlags()
        testWindowsKeyCode()
        testWheelDelta()
        testUpdatePaint()
        print("OSRInputTranslationTests passed")
    }

    // MARK: - Modifier flag translation (Shift + Command)

    @MainActor
    static func testModifierFlags() {
        let view = OSRRenderingView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        let evt = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.shift, .command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: 0
        )!

        let flags = view.cefModifiers(from: evt)

        // EVENTFLAG_* bits from cef_types.h
        let SHIFT_DOWN: UInt32 = 1 << 1
        let COMMAND_DOWN: UInt32 = 1 << 7
        let required: UInt32 = SHIFT_DOWN | COMMAND_DOWN

        guard (flags & required) == required else {
            fail("modifier flags: expected SHIFT|COMMAND, got 0x\(String(flags, radix: 16))")
        }

        // Only CapsLock (bit 0) is allowed as a "noise" flag — the test
        // process may have CapsLock on/off depending on host state.
        let allowedExtras: UInt32 = 1 << 0  // CAPS_LOCK_ON
        let unexpected = flags & ~(required | allowedExtras)
        guard unexpected == 0 else {
            fail("modifier flags: unexpected extra bits 0x\(String(unexpected, radix: 16))")
        }
    }

    // MARK: - NSEvent.keyCode → Chromium VKEY_*

    @MainActor
    static func testWindowsKeyCode() {
        let view = OSRRenderingView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        // Mapped keycodes → expected VKEY_* (subset of the switch in
        // OSRRenderingView.windowsKeyCode, cross-referenced against
        // ui/events/keycodes/keyboard_codes.h).
        let mapped: [(UInt16, Int32, String)] = [
            (0x33, 0x08, "VKEY_BACK / backspace"),
            (0x30, 0x09, "VKEY_TAB"),
            (0x24, 0x0D, "VKEY_RETURN"),
            (0x35, 0x1B, "VKEY_ESCAPE"),
            (0x31, 0x20, "VKEY_SPACE"),
            (0x7E, 0x26, "VKEY_UP"),
            (0x7D, 0x28, "VKEY_DOWN"),
            (0x7B, 0x25, "VKEY_LEFT"),
            (0x7C, 0x27, "VKEY_RIGHT"),
            (0x75, 0x2E, "VKEY_DELETE / forward-delete"),
            (0x73, 0x24, "VKEY_HOME"),
            (0x77, 0x23, "VKEY_END"),
            (0x74, 0x21, "VKEY_PRIOR / page up"),
            (0x79, 0x22, "VKEY_NEXT / page down"),
        ]

        for (keyCode, expectedVK, label) in mapped {
            let evt = makeKeyEvent(keyCode: keyCode, characters: "")
            let got = view.windowsKeyCode(from: evt)
            guard got == expectedVK else {
                fail("windowsKeyCode \(label): expected 0x\(String(expectedVK, radix: 16)), got 0x\(String(got, radix: 16))")
            }
        }

        // ASCII-uppercase fallback: keyCode that's NOT in the switch table.
        // 'a' (0x00) should map to 0x41 (uppercase A) via characters lookup.
        let aEvent = makeKeyEvent(keyCode: 0x00, characters: "a")
        let aResult = view.windowsKeyCode(from: aEvent)
        guard aResult == 0x41 else {
            fail("windowsKeyCode ASCII fallback: expected 0x41 ('A'), got 0x\(String(aResult, radix: 16))")
        }

        // Digit '5' (charactersIgnoringModifiers) → 0x35 (which is also
        // VKEY_ESCAPE numerically; but the switch covers escape via keyCode
        // 0x35, while a digit comes in with a different keyCode). Use
        // keyCode=0x17 (the actual '5' key) so it falls through.
        let fiveEvent = makeKeyEvent(keyCode: 0x17, characters: "5")
        let fiveResult = view.windowsKeyCode(from: fiveEvent)
        guard fiveResult == 0x35 else {
            fail("windowsKeyCode '5' fallback: expected 0x35, got 0x\(String(fiveResult, radix: 16))")
        }
    }

    // MARK: - Scroll wheel delta scaling

    static func testWheelDelta() {
        // Precise (trackpad): 1:1 pass-through.
        let (px, py) = OSRRenderingView.cefWheelDelta(
            scrollingDeltaX: 3.0, scrollingDeltaY: -7.0,
            hasPreciseScrollingDeltas: true
        )
        guard px == 3, py == -7 else {
            fail("wheel precise: expected (3, -7), got (\(px), \(py))")
        }

        // Coarse (mouse wheel): multiplied by 40 then truncated.
        let (cx, cy) = OSRRenderingView.cefWheelDelta(
            scrollingDeltaX: 1.0, scrollingDeltaY: -2.0,
            hasPreciseScrollingDeltas: false
        )
        guard cx == 40, cy == -80 else {
            fail("wheel coarse 1:1 line step: expected (40, -80), got (\(cx), \(cy))")
        }

        // Zero is zero.
        let (zx, zy) = OSRRenderingView.cefWheelDelta(
            scrollingDeltaX: 0, scrollingDeltaY: 0, hasPreciseScrollingDeltas: false
        )
        guard zx == 0, zy == 0 else {
            fail("wheel zero: expected (0, 0), got (\(zx), \(zy))")
        }
    }

    // MARK: - OnPaint buffer → CALayer.contents

    @MainActor
    static func testUpdatePaint() {
        let view = OSRRenderingView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        // Build a 2×2 BGRA buffer (16 bytes). Distinct per-channel values
        // so a byte-order regression would change the visible pixel.
        let pixels: [UInt8] = [
            // (0,0) (1,0)
            0x10, 0x20, 0x30, 0xFF,   0x11, 0x21, 0x31, 0xFF,
            // (0,1) (1,1)
            0x12, 0x22, 0x32, 0xFF,   0x13, 0x23, 0x33, 0xFF,
        ]
        let data = Data(pixels)

        // Pre-condition: layer.contents may be a default background color.
        view.updatePaint(data, width: 2, height: 2)

        // updatePaint sets layer.contents to a CGImage of the given size.
        guard let layer = view.layer else {
            fail("updatePaint: view.layer was nil after init")
        }
        guard let contents = layer.contents else {
            fail("updatePaint: layer.contents nil after updatePaint")
        }
        // CALayer.contents accepts CGImage (and a few others). Verify type.
        let typeID = CFGetTypeID(contents as CFTypeRef)
        guard typeID == CGImage.typeID else {
            fail("updatePaint: layer.contents is not a CGImage (typeID=\(typeID))")
        }
        let cgImage = contents as! CGImage
        guard cgImage.width == 2, cgImage.height == 2 else {
            fail("updatePaint: expected 2×2 image, got \(cgImage.width)×\(cgImage.height)")
        }
        guard cgImage.bitsPerComponent == 8, cgImage.bitsPerPixel == 32 else {
            fail("updatePaint: expected 8-bpc / 32-bpp, got \(cgImage.bitsPerComponent)-bpc / \(cgImage.bitsPerPixel)-bpp")
        }

        // Truncated buffer is silently ignored — exercise the guard so a
        // regression that drops the guard doesn't crash on real renders.
        let truncated = Data(pixels.prefix(8))   // half the bytes
        view.updatePaint(truncated, width: 2, height: 2)
        // layer.contents still has the previous valid image.
        guard layer.contents != nil else {
            fail("updatePaint: guard dropped a valid existing layer.contents")
        }
    }

    // MARK: - Helpers

    private static func makeKeyEvent(keyCode: UInt16, characters: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}
