import SwiftUI

/// Settings → Your AI → Pickle Bridge. Two values only: the relay address and
/// the device token. Both are checked by BridgeVault before they are saved, and
/// kept in the Keychain. The token is never shown again; leave the field empty
/// to keep the saved one.
struct BridgePage: View {
    var onChanged: () -> Void = {}
    let close: () -> Void
    @State private var address = BridgeVault.read(BridgeVault.urlAccount) ?? ""
    @State private var token = ""
    @State private var trouble: String?
    @State private var saving = false
    @State private var saved = BridgeVault.configured
    @State private var guardEnabled = BridgeLimits.saved.guardEnabled

    var body: some View {
        FlightPage(title: "Pickle Bridge", id: "bridge.done", close: close) {
            FlightTitle(title: "Let an agent outside drive this iPhone",
                        words: "Through a relay you run on Cloudflare Workers. The screen goes out as control names first; a small picture only when the names aren’t enough.")
            FlightSection {
                FlightRow(title: "Relay address", note: "https://your-relay.workers.dev")
                TextField("https://…", text: $address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(.URL).font(.body.monospaced())
                    .accessibilityIdentifier("bridge.url")
                FlightRow(title: "Device token", note: saved ? "Saved. Leave empty to keep it." : "16 to 300 characters, no spaces.")
                SecureField("Device token", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.body.monospaced())
                    .accessibilityIdentifier("bridge.token")
            }
            FlightSection(footer: LocalizedStringKey(SecurityGuard.privacyAdvice.joined(separator: "\n"))) {
                Toggle(isOn: $guardEnabled) {
                    FlightRow(title: "Hard stops", note: "Auto-pause on payment, finance or sign-in screens.", icon: "hand.raised")
                }
                .padding(.trailing, 14)
                .onChange(of: guardEnabled) { _, on in
                    var next = BridgeLimits.saved
                    next.guardEnabled = on
                    BridgeLimits.saved = next
                }
                .accessibilityIdentifier("bridge.guard")
                FlightRow(title: "Session", note: "Ends after 30 minutes, or after 2 minutes without a command.", icon: "timer")
                FlightRow(title: "Paste", note: "Korean and long text go in by the phone’s pasteboard in one step.", icon: "doc.on.clipboard")
            }
            if let trouble {
                Text(trouble).font(.subheadline.weight(.medium))
                    .foregroundStyle(.red).multilineTextAlignment(.center)
                    .accessibilityIdentifier("bridge.trouble")
            }
        } bottom: {
            VStack(spacing: 6) {
                Button(saving ? "Saving…" : (saved ? "Save changes" : "Save"), action: save)
                    .buttonStyle(FlightButton()).disabled(saving)
                    .accessibilityIdentifier("bridge.save")
                if saved {
                    Button("Forget bridge", action: forget)
                        .buttonStyle(FlightTextButton())
                        .accessibilityIdentifier("bridge.forget")
                }
            }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true; trouble = nil
        defer { saving = false }
        if let why = BridgeVault.refusal(address) { trouble = why; return }
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty, BridgeVault.token == nil { trouble = "Enter the device token from the relay setup."; return }
        if let why = BridgeVault.tokenRefusal(key.isEmpty ? (BridgeVault.token ?? "") : key) { trouble = why; return }
        do {
            try BridgeVault.write(BridgeVault.urlAccount, address)
            if !key.isEmpty { try BridgeVault.write(BridgeVault.tokenAccount, key) }
            token = ""
            saved = BridgeVault.configured
            onChanged()
        } catch {
            trouble = (error as? GlideError)?.message ?? "Couldn’t save the bridge settings."
        }
    }

    private func forget() {
        do {
            try BridgeVault.forget()
            address = ""; token = ""; saved = false; trouble = nil
            onChanged()
        } catch {
            trouble = (error as? GlideError)?.message ?? "Couldn’t forget the bridge settings."
        }
    }
}
