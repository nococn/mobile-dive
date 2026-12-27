import Foundation
import UIKit

/// One step for text the US keyboard layout can't type: Korean, emoji, a long
/// review. Today Mobile Dive has no Korean keyboard layout (KeyboardLayouts.json
/// holds 115, none of them ko-*), so the only built-in way is the On-screen
/// keyboard mode: the model taps every key it sees. A Hangul syllable is two to
/// three taps, the control tree carries ~40 keyboard keys, and each step costs
/// tokens and seconds.
///
/// Here the whole string goes on the phone's pasteboard and Command-V is
/// pressed once.
///
///  - Primary path: `rr_device_paste` in RoamRunDevice (PasteboardServiceClient
///    + Indigo HID Command-V), works reliably even while Mobile Dive is in the
///    background.
///  - Fallback: set the device pasteboard over the same paired PasteboardService
///    (`rr_device_pasteboard_set`, falling back to `UIPasteboard.general` only
///    when unavailable), press and hold the field, and tap "Paste" / "붙여넣기".
///
/// The clipboard is cleared afterwards over the paired pasteboard service (with
/// `UIPasteboard.general.items = []` as a local best-effort backup). Reading the
/// pasteboard is never done here.
@MainActor enum KoreanPasteHelper {
    struct Outcome: Equatable, Sendable {
        let ok: Bool
        let route: String
        let note: String
        static func failed(_ note: String) -> Self { .init(ok: false, route: "none", note: note) }
    }

    struct Wiring {
        /// `rr_device_paste` through FlightLive's checked delivery (`deliverPaste`).
        var pasteNative: ((String) async -> Bool)?
        /// `rr_device_pasteboard_set` through FlightDriver (works in background over RSD).
        var setPasteboard: ((String) async -> Bool)?
        /// One gesture through FlightLive's checked delivery (`perform`).
        var perform: (Gesture) async -> Bool
        /// The control names right now.
        var controls: () async -> ControlNames?
        /// True once the screen has changed after `since` (same clock as `now`).
        var movedSince: (Double) -> Bool
        var now: () -> Double
        var sleep: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    }

    /// The paste commands iOS adds to the long-press menu, in the languages the
    /// phone may be set to. Matched exactly after `bare`.
    static let pasteLabels: Set<String> = ["paste", "paste and search", "paste and go",
                                           "붙여넣기", "붙여넣기 및 검색", "붙여넣기 및 이동"]
    /// The cross-app paste prompt of iOS 16 and later, matched exactly.
    static let allowLabels: Set<String> = ["allow paste", "붙여넣기 허용"]

    static let maxCharacters = 4000

    /// NFC (a Hangul syllable sent as jamo would paste as broken letters), no
    /// control characters but newline, cut to a sane length.
    static func clean(_ text: String) -> String {
        let folded = text.precomposedStringWithCanonicalMapping
        let kept = folded.unicodeScalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(kept.prefix(maxCharacters)))
    }

    static func bare(_ label: String) -> String {
        label.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func pasteItem(_ names: ControlNames) -> ControlNames.Item? {
        (names.items ?? []).first { $0.touched && pasteLabels.contains(bare($0.label)) }
    }

    static func allowItem(_ names: ControlNames) -> ControlNames.Item? {
        (names.items ?? []).first { $0.touched && allowLabels.contains(bare($0.label)) }
    }

    /// Put `text` into the focused field (tapping `field` first when given),
    /// then Return when `submit`. Returns what happened, for the agent's result.
    static func enter(_ text: String, submit: Bool, field: ControlNames.Item? = nil,
                      wiring w: Wiring) async -> Outcome {
        let body = clean(text)
        guard !body.isEmpty else { return .failed("There was no text.") }
        if let field {
            guard await w.perform(.tap(field.x, field.y)) else { return .failed("The field didn’t take the tap.") }
            await w.sleep(0.35)
        }
        let started = w.now()
        var route = "none"
        var pasted = false

        // 1. The phone's pasteboard service and one Command-V.
        if let native = w.pasteNative, await native(body) {
            route = "native"
            pasted = true
            _ = await waitForChange(since: started, upTo: 1.2, w: w)
            // iOS may ask once whether this app may paste. Tap yes, never read the board.
            if let names = await w.controls(), let allow = allowItem(names) {
                _ = await w.perform(.tap(allow.x, allow.y))
                await w.sleep(0.25)
            }
        }

        // 2. The Paste item of the field's long-press menu.
        if !pasted, let field {
            route = "menu"
            pasted = await pasteThroughMenu(field, text: body, w: w)
        }

        // The text on the pasteboard was ours; leave nothing behind.
        // Prefer the paired RSD pasteboard service because UIPasteboard.general is restricted in background.
        if let setBoard = w.setPasteboard {
            _ = await setBoard("")
        }
        UIPasteboard.general.items = []

        guard pasted else {
            return .failed("The text didn’t go in. Tap the field first, or this app offers no Paste.")
        }
        if submit {
            guard await w.perform(.enter) else { return Outcome(ok: false, route: route, note: "Pasted, but Return didn’t arrive.") }
            await w.sleep(0.15)
        }
        return Outcome(ok: true, route: route,
                       note: "entered \(body.count) characters by " + (route == "native" ? "pasteboard and Command-V" : "the Paste menu"))
    }

    /// Sets the pasteboard over RSD first (works in background), falling back to UIPasteboard.
    private static func pasteThroughMenu(_ field: ControlNames.Item, text: String, w: Wiring) async -> Bool {
        let wroteRemote = if let setBoard = w.setPasteboard { await setBoard(text) } else { false }
        if !wroteRemote {
            UIPasteboard.general.string = text
        }
        await w.sleep(0.1)
        guard await w.perform(.hold(field.x, field.y, Gesture.press)) else { return false }
        let end = w.now() + 1.6
        while w.now() < end {
            if let names = await w.controls(), let item = pasteItem(names) {
                return await w.perform(.tap(item.x, item.y))
            }
            await w.sleep(0.15)
        }
        return false
    }

    private static func waitForChange(since: Double, upTo: Double, w: Wiring) async -> Bool {
        let end = w.now() + upTo
        while w.now() < end {
            if w.movedSince(since) { return true }
            await w.sleep(0.06)
        }
        return w.movedSince(since)
    }
}
