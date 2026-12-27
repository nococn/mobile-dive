import Foundation
import Security

/// The Pickle Bridge: the phone talks out to a relay the owner runs
/// (bridge-worker/), not to a model. A fork ships no address and no token:
/// both are entered on the phone and kept in the Keychain, the way the
/// OpenRouter key already is (RouterAccount.swift `RouterVault`).
///
/// RouterVault keeps its `sk-or-` check for OpenRouter keys. The bridge token is
/// a separate Keychain item with its own check (visible ASCII, 16…300), so a
/// token that is not an OpenRouter key is not refused here and an OpenRouter
/// key pasted by mistake is refused with a clear reason.
struct BridgeLimits: Codable, Equatable, Sendable {
    /// Hard stop for one bridge session, in seconds, counted on the phone.
    var hardTTL: Double = 1800
    /// No command for this long and the call ends too. FlightLive has its own
    /// 120 s quiet limit (QuietLimit in ControlRecovery.swift); this one is
    /// reported to the relay so the agent knows how long it has.
    var idleTTL: Double = 120
    /// Longest side of a fallback picture, in pixels. 540 × 1170 ≈ 840 vision
    /// tokens against ≈ 3,000 for the built-in 1024 px picture.
    var photoSide: Int = 540
    /// JPEG quality of a fallback picture, 0.1…1. 0.50 is the draft default.
    var photoQuality: Double = 0.50
    /// Fallback pictures one session may send.
    var photoBudget: Int = 24
    /// Send only controls that can be touched (default) or every labelled node.
    var interactiveOnly: Bool = true
    /// Leave the on-screen keyboard keys out: the bridge types by paste.
    var hideKeyboardKeys: Bool = true
    /// Most nodes in one tree message.
    var maxNodes: Int = 40
    /// Send a picture by itself when the tree would be empty (canvas, game, …).
    var autoImage: Bool = true
    /// Optional hard-stop guard (payment/finance/auth auto-halt). Default off so
    /// the owner can delegate freely and stop manually on the phone anytime.
    var guardEnabled: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        hardTTL = try c.decodeIfPresent(Double.self, forKey: .hardTTL) ?? d.hardTTL
        idleTTL = try c.decodeIfPresent(Double.self, forKey: .idleTTL) ?? d.idleTTL
        photoSide = try c.decodeIfPresent(Int.self, forKey: .photoSide) ?? d.photoSide
        photoQuality = try c.decodeIfPresent(Double.self, forKey: .photoQuality) ?? d.photoQuality
        photoBudget = try c.decodeIfPresent(Int.self, forKey: .photoBudget) ?? d.photoBudget
        interactiveOnly = try c.decodeIfPresent(Bool.self, forKey: .interactiveOnly) ?? d.interactiveOnly
        hideKeyboardKeys = try c.decodeIfPresent(Bool.self, forKey: .hideKeyboardKeys) ?? d.hideKeyboardKeys
        maxNodes = try c.decodeIfPresent(Int.self, forKey: .maxNodes) ?? d.maxNodes
        autoImage = try c.decodeIfPresent(Bool.self, forKey: .autoImage) ?? d.autoImage
        guardEnabled = try c.decodeIfPresent(Bool.self, forKey: .guardEnabled) ?? d.guardEnabled
    }

    static let slot = "bridge.limits"
    @MainActor static var saved: Self {
        get { UserDefaults.standard.data(forKey: slot).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: slot) }
    }
}

enum BridgeVault {
    static let urlAccount = "relay_url"
    static let tokenAccount = "device_token"

    private static var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MobileDive") + ".bridge"]
    }
    private static func query(_ account: String) -> [String: Any] {
        base.merging([kSecAttrAccount as String: account]) { _, new in new }
    }

    static func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func write(_ account: String, _ value: String) throws -> String {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf8.count <= 400 else { throw GlideError.account("That value can’t be saved here.") }
        let fields: [String: Any] = [kSecValueData as String: Data(clean.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query(account) as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(account).merging(fields) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GlideError.account("Unlock your phone to save the bridge settings.") }
        return clean
    }

    static func clear(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError.account("Couldn’t remove the saved bridge setting. Unlock your iPhone and try again.")
        }
    }

    static func forget() throws {
        try clear(urlAccount)
        try clear(tokenAccount)
    }

    // MARK: Checks

    /// Why a relay address was refused, or nil when it can be used.
    static func refusal(_ address: String) -> String? {
        let clean = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: clean), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return "The relay address must start with https:// and name a host."
        }
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            return "Leave out the sign-in, query and fragment of the relay address."
        }
        guard clean.count <= 200 else { return "The relay address is too long." }
        guard host != "localhost", host != "127.0.0.1", !host.hasSuffix(".local"), !isAddress(host) else {
            return "The relay must be a public https host, not this phone or a local network name."
        }
        return nil
    }

    /// Why a token was refused, or nil. No `sk-or-` rule: this is not an OpenRouter key.
    static func tokenRefusal(_ token: String) -> String? {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16...300).contains(clean.count) else {
            return "A bridge token is 16 to 300 characters. Copy it from the relay setup again."
        }
        guard clean.unicodeScalars.allSatisfy({ $0.isASCII && (0x21...0x7E).contains($0.value) }) else {
            return "A bridge token is one line of letters, digits and punctuation, with no spaces."
        }
        guard !clean.hasPrefix("sk-or-") else {
            return "That looks like an OpenRouter key. Paste the bridge token from the relay instead."
        }
        return nil
    }

    /// 10.0.0.1 or 2001:db8::1: an address literal typed as a host name.
    private static func isAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }

    /// The saved address, checked again on every use: a value edited on disk
    /// (backup, jailbroken phone) is not trusted.
    static var relayURL: URL? {
        guard let raw = read(urlAccount), refusal(raw) == nil, let url = URL(string: raw) else { return nil }
        return url
    }

    static var token: String? {
        guard let raw = read(tokenAccount), tokenRefusal(raw) == nil else { return nil }
        return raw
    }

    static var configured: Bool { relayURL != nil && token != nil }

    @discardableResult
    static func save(url: String, token: String) throws -> (url: URL, token: String) {
        if let why = refusal(url) { throw GlideError.account(why) }
        if let why = tokenRefusal(token) { throw GlideError.account(why) }
        let keptURL = try write(urlAccount, url)
        let keptToken = try write(tokenAccount, token)
        guard let parsed = URL(string: keptURL) else { throw GlideError.account("That relay address can’t be used.") }
        return (parsed, keptToken)
    }
}
