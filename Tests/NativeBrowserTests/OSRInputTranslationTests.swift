import AppKit
import Foundation

@main
struct OSRInputTranslationTests {
    @MainActor
    static func main() {
        let view = OSRRenderingView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        // Shift + Command pressed, no mouse buttons.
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
            fputs("FAIL: expected SHIFT|COMMAND in modifiers, got 0x\(String(flags, radix: 16))\n", stderr)
            exit(1)
        }

        // Only CapsLock (bit 0) is allowed as a "noise" flag — the test
        // process may have CapsLock on/off depending on host state. No
        // other bits should be set.
        let allowedExtras: UInt32 = 1 << 0  // CAPS_LOCK_ON
        let unexpected = flags & ~(required | allowedExtras)
        guard unexpected == 0 else {
            fputs("FAIL: unexpected extra modifiers 0x\(String(unexpected, radix: 16))\n", stderr)
            exit(1)
        }

        print("OSRInputTranslationTests passed")
    }
}
