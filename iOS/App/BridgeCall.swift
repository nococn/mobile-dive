import CoreGraphics
import Foundation
import UIKit

/// First answer wins (a value or the deadline); later ones are dropped.
private final class FirstAnswer<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func finish(_ value: T, _ continuation: CheckedContinuation<T, Never>) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        continuation.resume(returning: value)
    }
}

/// The Pickle Bridge call. An agent outside the phone (Pickle, or any client
/// that speaks bridge-worker/) drives it through the relay: the phone opens the
/// session, says what is on screen as compact text (a small picture only as a
/// fallback) and runs the agent's tool calls through the same checks as the
/// built-in brains:
///   · FlightLive.perform / deliverPaste — foreground view, deadline, screen-share consent
///   · PhoneMove.read                    — the tool vocabulary the built-in brains already use
///   · SecurityGuard                     — payment / sign-in / identity hard stops
///   · KoreanPasteHelper                 — Korean and long text in one step over RSD
///
/// It is a `PhoneCall`, so FlightLive owns pairing, the local/external route,
/// the share picker, the foreground monitor and the 120 s quiet limit as before.
@MainActor final class BridgeCall: PhoneCall {
    private let microphone = LiveVoice(rate: 16_000)
    var voice: any VoiceInput { microphone }

    private(set) var counters = [String: Int]()
    private(set) var errors = 0
    /// A bridge call is never redialled by itself: the owner starts it on the phone.
    var mayRejoin: Bool { false }
    /// Last command, state or owner word: FlightLive's quiet limit counts from it.
    var busyAt: Double { lastActivity }
    var alive: Bool { active && !closed && valid?() == true }

    // The wiring FlightLive.wire() gives every call.
    var valid: (() -> Bool)?
    var clear: (() -> Bool)?
    var perform: ((Gesture) async throws -> Bool)?
    var onConnected: (() async throws -> Void)?
    var onAnswer: ((String) -> Void)?
    var onAsk: ((OwnerAsk) async -> Bool)?
    var onAsked: ((OwnerAsk) -> Void)?
    var onStep: ((SessionStep) -> Void)?
    var onFrame: (() -> Void)?
    var onError: ((FlightFault?) -> Void)?
    var onHangup: (() -> Void)?
    var onTrouble: ((String) -> Void)?

    // Set beside RouterCall.controls in FlightLive.wire() — always resolves the live driver
    // (survives FlightLive.replaceDriver) and routes paste through FlightLive's checked delivery.
    var controls: (() async -> ControlNames?)?
    var pasteNative: ((String) async throws -> Bool)?
    var setPasteboard: ((String) async -> Bool)?
    var appName: (() async -> String?)?
    /// The app in front as FlightLive's tell(pid) reads it.
    var front = ""

    // MARK: State

    private var capture: PhoneCapture?
    private var limits = BridgeLimits()
    private var relay: URL?
    private var token = ""
    private var sid = ""
    private var pollMax = 20.0
    private var closed = false, active = false
    private var seq = 0, cmdAfter = 0
    private var view: UInt64 = 0
    private var connectedAt = 0.0, lastActivity = 0.0
    private var seenAt = 0.0, seen = [UInt8](), changedAt = 0.0
    private var lastSentChange = -1.0
    private var names: ControlNames?
    private var serializer = CompactTreeSerializer()
    private var guardRail = SecurityGuard()
    /// Only the exact (view, guardCode, screenHash) the owner explicitly allowed.
    /// Moving to another screen inside the SAME app re-checks the guard.
    private var allowedScreen: (view: UInt64, code: String, hash: String)?
    private var photoLeft = 0
    private var pendingResult: [String: Any]?
    private var pendingMode: String?
    private var pendingCrop: [Double]?
    private var ownerWords: String?
    private var asked: (id: UUID, yes: Bool?)?
    private var pump: Task<Void, Never>?
    /// Results of the last commands, by cid: a redelivered command (the reply
    /// was lost) returns its old result and is never run twice.
    private var done: [String: [String: Any]] = [:]
    private var doneOrder: [String] = []

    /// Pauses between tries when the relay did not take a state message: 0.4, 0.8, 1.6, then 3.2 s.
    private static let retryPauses: [Double] = [0.4, 0.8, 1.6, 3.2]
    /// After these succeed the next state is the whole new tree, sent with the result.
    private static let settling: Set<String> = ["tap_id", "tap_name", "open_app", "paste", "macro"]
    /// `.sent(cmd)` when the relay stored the message; a v4 relay also hands back a queued
    /// command on the same reply (nil when the queue was empty). `.retry` when it was not
    /// taken (network drop, timeout, 5xx), keeping the result and words for the next try.
    /// `.stop` when the relay closed the session (401/409/410) or the owner refused at a hard stop.
    private enum SendResult { case sent([String: Any]?), retry, stop }
    /// A command the relay handed back with a state ack, run before the next poll.
    private var pendingCommand: [String: Any]?
    /// The relay said a command is queued (`has_cmd`): ask once with wait=0 instead of long-polling.
    private var probeNext = false
    /// ScreenMoved in a row: two or more and the next poll is a wait=0 probe, so a command
    /// queued while the screen keeps moving cannot starve.
    private var movedStreak = 0
    /// Last tool result, for the content-free `dbg` field (no args, labels or text).
    private var lastTool = ""
    private var lastOK = -1

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private let http: URLSession = {
        let setup = URLSessionConfiguration.ephemeral
        setup.timeoutIntervalForRequest = 35
        setup.timeoutIntervalForResource = 60
        setup.httpMaximumConnectionsPerHost = 4
        setup.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: setup)
    }()

    // MARK: PhoneCall

    func connect(account: GlideAccount, capture: PhoneCapture, earlier: String?) async throws {
        guard let url = BridgeVault.relayURL, let key = BridgeVault.token else {
            throw GlideError.account("Connect the Pickle bridge first.")
        }
        relay = url; token = key
        limits = BridgeLimits.saved
        self.capture = capture
        photoLeft = limits.photoBudget
        closed = false
        connectedAt = now; lastActivity = now
        seenAt = 0; seen = []; changedAt = now - 1
        lastSentChange = -1.0

        // Screen-changed time, the same outline diff RouterCall uses. Frames are
        // counted for FlightLive.tick, which ends a call that shows nothing.
        pump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                await self?.follow()
            }
        }
        defer { pump?.cancel(); pump = nil }

        let caps: [String: Any] = ["tree": true, "photo": true, "guard": true, "macro": true, "paste": pasteNative != nil]
        let hello = try await open(relay: url, credentials: key, caps: caps)
        guard let sid = hello["sid"] as? String, !sid.isEmpty else {
            throw FlightFault.service("The bridge answered without a session.", by: "Pickle Bridge")
        }
        self.sid = sid
        if let poll = hello["poll_max_ms"] as? Double { pollMax = min(max(poll / 1000, 2), 25) }

        // The mic track keeps running (the share picker requires it); nothing hears it.
        microphone.send = { _ in }
        microphone.enabled = true
        active = true
        counters["sessions", default: 0] += 1
        try await onConnected?()

        while !closed, active {
            try Task.checkCancellation()
            if now - connectedAt > limits.hardTTL { counters["ttl", default: 0] += 1; break }
            if needsState {
                // A state the relay did not take (network drop, timeout, 5xx) is tried again
                // after a short backoff instead of ending the call. Only 401, an explicit
                // stop, or the owner's refusal at a hard stop ends it.
                var failures = 0
                while !closed, active, !Task.isCancelled {
                    let result = await sendState()
                    if case .sent(let cmd) = result {
                        if let cmd { take(cmd) }
                        break
                    }
                    if case .stop = result { active = false; break }
                    failures += 1
                    counters["state-retry", default: 0] += 1
                    let pause = Self.retryPauses[min(failures - 1, Self.retryPauses.count - 1)]
                    try? await Task.sleep(for: .milliseconds(Int(pause * 1000)))
                }
                if closed || !active { break }
            }
            do {
                var next: [String: Any]?
                if let cmd = pendingCommand {
                    // Handed back by the state ack: run it without entering a long-poll at all.
                    pendingCommand = nil
                    movedStreak = 0
                    next = cmd
                } else {
                    let probe = probeNext || movedStreak >= 2
                    next = try await waitCommand(probe: probe)
                    probeNext = false
                    movedStreak = 0
                }
                if let cmd = next {
                    lastActivity = now
                    await run(cmd)
                }
            } catch is ScreenMoved {
                movedStreak += 1
                counters["moved", default: 0] += 1
                continue
            } catch is CancellationError {
                break
            } catch let fault as FlightFault {
                throw fault
            } catch {
                if closed || Task.isCancelled { break }
                counters["net", default: 0] += 1
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
        await farewell()
        if !closed { onHangup?() }
    }

    func resume(after previous: any PhoneCall) {}

    func arm() {
        microphone.send = { _ in }
        microphone.enabled = true
    }

    func changeView(_ revision: UInt64, after time: Double) {
        view = revision
        allowedScreen = nil
        if time > changedAt { changedAt = time }
    }

    func fence() {}

    /// The owner's written reply in Mobile Dive. Wakes the poll and goes to the agent with the next state.
    func say(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !words.isEmpty, words.utf8.count <= 4000 else { return false }
        ownerWords = String(words.prefix(1000))
        lastActivity = now
        return true
    }

    func answer(_ id: UUID, _ yes: Bool) {
        guard asked?.id == id, asked?.yes == nil else { return }
        asked?.yes = yes
    }

    func close() {
        closed = true
        active = false
        pump?.cancel(); pump = nil
        microphone.stop()
        capture = nil
        http.invalidateAndCancel()
    }

    // MARK: Screen

    private func follow() async {
        guard let capture, capture.lastFrameAt != seenAt, let image = capture.latestFrame else { return }
        let at = capture.lastFrameAt, before = seen
        seenAt = at
        let next = await Task.detached(priority: .userInitiated) { ScreenPatch.outline(image) }.value
        guard !next.isEmpty else { return }
        onFrame?()
        // iOS draws a pulsing dot while sharing, so a new frame alone says nothing.
        if ScreenPatch.differs(before, next) { changedAt = at; seen = next }
    }

    private var needsState: Bool {
        changedAt > lastSentChange || pendingResult != nil || pendingMode != nil || ownerWords != nil
    }

    private func nextSeq() -> Int { seq += 1; return seq }

    private func currentApp() async -> String {
        if front.isEmpty {
            let fetched: String? = await bounded(1200, fallback: nil) { () -> String? in await self.appName?() }
            if let fetched, !fetched.isEmpty { front = fetched }
        }
        return front
    }

    /// Runs `work` but stops waiting after `milliseconds`: a native read that never answers
    /// (a stalled local control link) must not freeze the bridge loop.
    private func bounded<T>(_ milliseconds: Int, fallback: T, _ work: @escaping () async -> T) async -> T {
        let gate = FirstAnswer<T>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            Task {
                let value = await work()
                gate.finish(value, continuation)
            }
            Task {
                try? await Task.sleep(for: .milliseconds(milliseconds))
                gate.finish(fallback, continuation)
            }
        }
    }

    private func isScreenAllowed(_ verdict: SecurityGuard.Verdict, hash: String) -> Bool {
        guard let allowed = allowedScreen else { return false }
        return allowed.view == view && allowed.code == verdict.code && allowed.hash == hash
    }

    /// Keeps a command the relay handed over with a state ack for the next run, and moves the
    /// device cursor past it, as a poll reply would.
    private func take(_ cmd: [String: Any]) {
        pendingCommand = cmd
        counters["piggy", default: 0] += 1
        if let n = cmd["n"] as? Int { cmdAfter = max(cmdAfter, n) }
    }

    /// Content-free numbers attached to each state message as the optional `dbg` field:
    /// no screen text, labels, command args or tokens, only what a device run needs to tell
    /// a stalled loop from a slow one.
    private var diagnostics: [String: Any] {
        [
            "net": counters["net", default: 0],
            "state-retry": counters["state-retry", default: 0],
            "perform-timeout": counters["perform-timeout", default: 0],
            "resync": counters["resync", default: 0],
            "moved": counters["moved", default: 0],
            "guard": counters["guard", default: 0],
            "piggy": counters["piggy", default: 0],
            "last_dseq": seq,
            "last_tool": lastTool.isEmpty ? "none" : lastTool,
            "last_ok": lastOK,
        ]
    }

    // MARK: State → relay

    private func sendState() async -> SendResult {
        let stamp = changedAt
        let appNow = await currentApp()
        let namesNow: ControlNames? = await bounded(3000, fallback: nil) { () -> ControlNames? in await self.controls?() }
        names = namesNow

        let guardOn = BridgeLimits.saved.guardEnabled
        if guardOn {
            // Hard stop first: before anything about this screen is described.
            // Scoped to (view, code, screenHash), so navigating inside the same app re-checks.
            let verdict = guardRail.inspect(app: appNow, names: namesNow)
            let screenHash = CompactTreeSerializer.screenDigest(app: appNow, names: namesNow)
            if verdict.action == .stop, !isScreenAllowed(verdict, hash: screenHash) {
                counters["guard", default: 0] += 1
                var guardBody: [String: Any] = [
                    "v": 1, "seq": nextSeq(), "view": view, "m": "guard",
                    "guard": ["code": verdict.code],
                ]
                if let result = pendingResult { guardBody["res"] = result }
                let guardReply = await post("v1/device/state", body: guardBody)
                if guardReply["stop"] as? Bool == true { return .stop }
                if guardReply.isEmpty { return .retry }   // not taken: the guard goes out again
                pendingResult = nil
                lastSentChange = stamp
                let allowed = await consent("\(verdict.why) 이 화면에서 계속 허용할까요?")
                guard allowed else { return .stop }
                allowedScreen = (view: view, code: verdict.code, hash: screenHash)
                pendingMode = "tree"
                serializer.reset()
            }
        }

        let mode = pendingMode
        let crop = pendingCrop
        let options: CompactTreeSerializer.Options = mode == "detail"
            ? CompactTreeSerializer.Options(maxNodes: 80, labelCap: 80, interactiveOnly: false,
                                            hideKeyboardKeys: true, omitSecure: guardOn)
            : CompactTreeSerializer.Options(maxNodes: limits.maxNodes, labelCap: 48,
                                            interactiveOnly: limits.interactiveOnly,
                                            hideKeyboardKeys: limits.hideKeyboardKeys,
                                            omitSecure: guardOn)
        let image = capture?.latestFrame
        let builtCount = namesNow.map { $0.ok ? CompactTreeSerializer.build($0, options).nodes.count : 0 } ?? 0
        let treeUsable = builtCount > 0
        let wantsImage = mode == "image" || (!treeUsable && limits.autoImage)
        var message: [String: Any]

        if wantsImage, photoLeft > 0, let image, let photo = photoMessage(image, crop: crop) {
            message = ["v": 1, "seq": nextSeq(), "view": view, "app": appNow, "m": "img", "img": photo]
            photoLeft -= 1; counters["photo", default: 0] += 1
            serializer.reset() // the next text state is a full one
        } else if let namesNow, namesNow.ok {
            message = serializer.encode(namesNow, app: appNow, view: view, seq: nextSeq(), options: options)
        } else {
            message = ["v": 1, "seq": nextSeq(), "view": view, "m": "err", "e": "no_tree"]
        }
        if let result = pendingResult { message["res"] = result }
        let said = ownerWords
        if let said { message["say"] = said }
        message["dbg"] = diagnostics
        counters["state", default: 0] += 1
        let reply = await post("v1/device/state", body: message)
        if reply["stop"] as? Bool == true { return .stop }
        if reply.isEmpty {
            // Not taken (network drop, timeout, server error). Keep the result, the owner's
            // words and a full tree so the retry carries all of them again.
            pendingMode = mode == "image" ? "image" : "tree"
            pendingCrop = crop
            serializer.reset()
            return .retry
        }
        pendingMode = nil
        pendingCrop = nil
        pendingResult = nil
        if ownerWords == said { ownerWords = nil }
        lastSentChange = stamp
        // A v4 relay hands a queued command back with the state ack. Older relays send
        // neither field and the command is taken by the next poll as before.
        if let cmd = reply["cmd"] as? [String: Any] { return .sent(cmd) }
        if reply["has_cmd"] as? Bool == true { probeNext = true }
        return .sent(nil)
    }

    /// Long side 540 px, JPEG 0.50; `crop` is [x0, y0, x1, y1] in 0…1 corners.
    private func photoMessage(_ image: CGImage, crop: [Double]?) -> [String: Any]? {
        var source = image
        if let crop, crop.count == 4, crop.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) {
            let box = CGRect(x: crop[0] * Double(image.width), y: crop[1] * Double(image.height),
                             width: max(8, (crop[2] - crop[0]) * Double(image.width)),
                             height: max(8, (crop[3] - crop[1]) * Double(image.height))).integral
            if let cut = image.cropping(to: box) { source = cut }
        }
        guard let photo = ScreenPatch.photo(source, tall: limits.photoSide, quality: limits.photoQuality) else { return nil }
        return ["w": photo.width, "h": photo.height, "q": Int((limits.photoQuality * 100).rounded()),
                "b64": photo.data.base64EncodedString()]
    }

    // MARK: Commands

    private struct ScreenMoved: Error {}
    private enum Waited { case command([String: Any]), idle, stop, moved, resync, failed }

    /// Long-poll for the next command. The wait is given up as soon as the
    /// screen moves or the owner types a reply, so the agent sees it immediately.
    /// `probe` asks once with wait=0 and never watches: the relay said a command is
    /// waiting (or the screen moved twice in a row), so nothing may starve.
    private func waitCommand(probe: Bool = false) async throws -> [String: Any]? {
        guard let base = relay, var parts = URLComponents(url: base.appendingPathComponent("v1/device/next"),
                                                          resolvingAgainstBaseURL: false) else { return nil }
        let waitMs = probe ? 0 : Int(min(pollMax, 20) * 1000)
        parts.queryItems = [URLQueryItem(name: "sid", value: sid), URLQueryItem(name: "after", value: String(cmdAfter)),
                            URLQueryItem(name: "wait", value: String(waitMs))]
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let lookedAt = lastSentChange
        let http = http
        // Both sides run as child tasks of the group, so cancelAll() cancels the real
        // long-poll request and the watch loop at once. (Awaiting an outer Task's `.value`
        // inside the group kept the group alive until that task finished on its own: when
        // the command came back on a still screen the loop sat on the watch that could
        // never end, and when the screen moved the long-poll stayed up for its full 20 s.)
        let answer = await withTaskGroup(of: Waited.self) { group -> Waited in
            group.addTask { await Self.fetchNext(http, request) }
            if !probe {
                group.addTask { [weak self] in
                    guard let self else { return .idle }
                    return await self.watchScreen(since: lookedAt)
                }
            }
            var first = await group.next() ?? .idle
            group.cancelAll()
            if case .moved = first {
                // A command that already came back in the same moment as the move is kept:
                // it is not acked (cmdAfter unchanged) unless it is returned here.
                for await rest in group {
                    if case .command(let cmd) = rest { first = .command(cmd); break }
                }
            }
            return first
        }
        switch answer {
        case .command(let cmd):
            if let n = cmd["n"] as? Int { cmdAfter = max(cmdAfter, n) }
            return cmd
        case .moved: throw ScreenMoved()
        case .resync:
            // The relay lost its copy of the last state (DO evicted while idle):
            // send the whole tree again immediately.
            counters["resync", default: 0] += 1
            pendingMode = "tree"; pendingCrop = nil; serializer.reset(); lastSentChange = -1
            return nil
        case .stop: active = false; return nil
        case .failed:
            // Relay unreachable for a moment: pause before the next poll instead of spinning.
            counters["net", default: 0] += 1
            try? await Task.sleep(for: .milliseconds(700))
            return nil
        case .idle: return nil
        }
    }

    /// GET /v1/device/next. A child task of the wait group: cancellation stops the request.
    private nonisolated static func fetchNext(_ http: URLSession, _ request: URLRequest) async -> Waited {
        do {
            let (data, response) = try await http.data(for: request)
            guard let code = (response as? HTTPURLResponse)?.statusCode else { return .failed }
            if code == 401 || code == 409 || code == 410 { return .stop }
            guard code == 200 else { return .failed }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failed }
            if json["stop"] as? Bool == true { return .stop }
            if json["resync"] as? Bool == true { return .resync }
            if let cmd = json["cmd"] as? [String: Any] { return .command(cmd) }
            return .idle
        } catch {
            // The task is cancelled when the screen moves; that is not a network failure.
            return Task.isCancelled ? .idle : .failed
        }
    }

    /// Runs beside the poll: gives up when the screen moves or the owner types.
    private func watchScreen(since lookedAt: Double) async -> Waited {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(80))
            if closed || !active { return .stop }
            if ownerWords != nil { return .moved }
            if changedAt > lookedAt + 0.001, now - changedAt >= 0.12 { return .moved }
        }
        return .idle
    }

    private func run(_ cmd: [String: Any]) async {
        let cid = cmd["cid"] as? String ?? ""
        let tool = cmd["tool"] as? String ?? ""
        let args = cmd["args"] as? [String: Any] ?? [:]
        if !cid.isEmpty, let old = done[cid] { pendingResult = old; return }
        let started = now
        let result: (ok: Bool, note: String)
        if tool == "end" {
            active = false
            result = (true, "session ended by the agent")
        } else {
            if BridgeLimits.saved.guardEnabled {
                let appNow = await currentApp()
                let verdict = guardRail.inspect(app: appNow, names: names)
                let screenHash = CompactTreeSerializer.screenDigest(app: appNow, names: names)
                if verdict.action == .stop, !isScreenAllowed(verdict, hash: screenHash) {
                    result = (false, "guard: this screen is stopped until the owner allows it.")
                } else {
                    result = await apply(tool, args)
                }
            } else {
                result = await apply(tool, args)
            }
        }
        let took = Int((now - started) * 1000)
        // An action that changes the screen: let the new screen settle and send the whole tree
        // in the same state message as the result, so the agent gets both in one round trip
        // and needs no follow-up observe.
        if result.ok, Self.settling.contains(tool) {
            await settle()
            serializer.reset()
            pendingMode = "tree"
            pendingCrop = nil
        }
        let outcome: [String: Any] = ["cid": cid, "ok": result.ok, "ms": took, "note": String(result.note.prefix(160))]
        pendingResult = outcome
        if !cid.isEmpty {
            done[cid] = outcome; doneOrder.append(cid)
            if doneOrder.count > 32 { done.removeValue(forKey: doneOrder.removeFirst()) }
        }
        counters[tool.isEmpty ? "other" : tool, default: 0] += 1
        lastTool = tool; lastOK = result.ok ? 1 : 0
        onStep?(result.ok ? .success : .failed)
        lastActivity = now
    }

    /// At least 300 ms, then until the outline has been still for 220 ms, at most 800 ms.
    private func settle() async {
        let began = now
        try? await Task.sleep(for: .milliseconds(300))
        while !closed, active, !Task.isCancelled, now - began < 0.8 {
            if now - changedAt >= 0.22 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func pasteWiring() -> KoreanPasteHelper.Wiring {
        KoreanPasteHelper.Wiring(
            pasteNative: { [weak self] text in await self?.deliverPaste(text) ?? false },
            setPasteboard: { [weak self] text in await self?.setPasteboard?(text) ?? false },
            perform: { [weak self] gesture in (try? await self?.perform?(gesture)) == true },
            controls: { [weak self] in await self?.controls?() },
            movedSince: { [weak self] since in (self?.changedAt ?? 0) > since },
            now: { [weak self] in self?.now ?? 0 })
    }

    private func apply(_ tool: String, _ args: [String: Any]) async -> (ok: Bool, note: String) {
        if tool == "end" {
            active = false
            return (true, "session ended by the agent")
        }
        guard valid?() == true else { return (false, "The screen isn’t being shared right now.") }
        switch tool {
        case "observe":
            let mode = args["mode"] as? String ?? "tree"
            pendingMode = mode == "detail" ? "detail" : (mode == "image" ? "image" : "tree")
            if let crop = args["crop"] as? [Double] { pendingCrop = crop }
            return (true, "state follows")
        case "tap_id":
            guard let id = args["id"] as? String, let item = serializer.item(id) else {
                return (false, "No control with that id on the screen you saw.")
            }
            return await tap(item)
        case "tap_name":
            guard let name = args["name"] as? String, let names, let item = names.named(name) else {
                return (false, "No single control has that name.")
            }
            return await tap(item)
        case "open_app":
            let rawName = (args["name"] as? String ?? args["app"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else { return (false, "Give the app's name as it is on the Home Screen.") }
            if let page = WebPlace.address(rawName) {
                return await deliver(.page(page)) ? (true, "opened page") : (false, "The page didn’t open.")
            }
            let beforeApp = await currentApp()
            let beforeChange = changedAt
            let nativeOK = await deliver(.open(rawName))
            if nativeOK {
                for _ in 0..<6 {
                    try? await Task.sleep(for: .milliseconds(100))
                    let afterApp = await currentApp()
                    if changedAt > beforeChange || (!afterApp.isEmpty && afterApp != beforeApp) {
                        return (true, "opened \(rawName)")
                    }
                }
            }
            // Fallback: Spotlight search + Korean paste + Return opens localized Korean
            // apps and already-suspended apps when CoreDevice launchApplication stays behind.
            if await deliver(.spotlight) {
                try? await Task.sleep(for: .milliseconds(450))
                let pasted = await KoreanPasteHelper.enter(rawName, submit: true, field: nil, wiring: pasteWiring())
                if pasted.ok {
                    try? await Task.sleep(for: .milliseconds(350))
                    return (true, "opened \(rawName) via spotlight")
                }
            }
            return nativeOK
                ? (false, "open_app sent for \(rawName) but foreground stayed on \(beforeApp)")
                : (false, "Could not open \(rawName).")
        case "paste":
            let text = args["text"] as? String ?? ""
            if BridgeLimits.saved.guardEnabled {
                let textVerdict = guardRail.inspectText(text)
                if textVerdict.action == .stop {
                    guard await guardTripText(textVerdict) else {
                        return (false, "refused by the hard stop (\(textVerdict.code)); the owner said no")
                    }
                }
            }
            var field: ControlNames.Item?
            if let id = args["field"] as? String { field = serializer.item(id) }
            let outcome = await KoreanPasteHelper.enter(text, submit: (args["submit"] as? Bool) == true,
                                                        field: field, wiring: pasteWiring())
            if outcome.ok { counters["paste", default: 0] += 1 }
            return (outcome.ok, outcome.note)
        case "macro":
            return await macro(args["steps"] as? [[String: Any]] ?? [])
        default:
            // Enforce the same text guard on type_text as on paste when hard stops are enabled.
            if BridgeLimits.saved.guardEnabled, tool == "type_text", let text = args["text"] as? String {
                let textVerdict = guardRail.inspectText(text)
                if textVerdict.action == .stop {
                    guard await guardTripText(textVerdict) else {
                        return (false, "refused by the hard stop (\(textVerdict.code)); the owner said no")
                    }
                }
            }
            // The tools the built-in brains already call: tap, press_and_hold,
            // scroll, type_text, open_app, press, drag, wait, reply, confirm,
            // ignore. PhoneMove.read checks the arguments.
            let json = (try? JSONSerialization.data(withJSONObject: args)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            switch PhoneMove.read(tool, json, size: (1000, 1000)) {
            case .refused(let why): return (false, why)
            case .ignore: return (true, "ignored")
            case .reply(let text):
                onAnswer?(text)
                return (true, text)
            case .confirm(let question):
                let allowed = await consent(question)
                return (allowed, allowed ? "the owner allowed it" : "the owner said no")
            case .hangUp:
                return (false, "Use tool \"end\" or POST /v1/agent/stop to end the bridge session.")
            case .look(let seconds):
                try? await Task.sleep(for: .milliseconds(Int(min(max(seconds, 0.3), 5) * 1000)))
                return (true, "waited")
            case .tap(let x, let y):
                return await deliver(.tap(x, y)) ? (true, "tapped") : (false, "The tap didn’t arrive.")
            case .hold(let x, let y, let d):
                return await deliver(.hold(x, y, d)) ? (true, "held") : (false, "The press didn’t arrive.")
            case .taps(let points):
                for point in points {
                    guard await deliver(.tap(Double(point.x), Double(point.y))) else {
                        return (false, "A tap in the run didn’t arrive.")
                    }
                }
                return (true, "tapped \(points.count)")
            case .gestures(let gestures):
                for gesture in gestures {
                    guard await deliver(gesture) else { return (false, "A step didn’t arrive.") }
                }
                return (true, "done")
            }
        }
    }

    private func tap(_ item: ControlNames.Item) async -> (ok: Bool, note: String) {
        return await deliver(.tap(item.x, item.y)) ? (true, "tapped") : (false, "The tap didn’t arrive.")
    }

    private func deliver(_ gesture: Gesture) async -> Bool {
        guard let perform, gesture.valid, alive else { return false }
        // A gesture that never answers (a stalled local control link) must not freeze the loop.
        let sent: Bool? = await bounded(6000, fallback: nil) { () -> Bool? in (try? await perform(gesture)) == true }
        if sent == nil { counters["perform-timeout", default: 0] += 1 }
        return sent == true
    }

    private func deliverPaste(_ text: String) async -> Bool {
        guard let pasteNative, alive else { return false }
        let ok = (try? await pasteNative(text)) == true
        counters[ok ? "paste-native" : "paste-native-failed", default: 0] += 1
        return ok
    }

    /// Up to 20 steps run on the phone without a relay round trip each time.
    /// When Hard stops are enabled, every interactive step checks SecurityGuard.
    private func macro(_ steps: [[String: Any]]) async -> (ok: Bool, note: String) {
        guard !steps.isEmpty, steps.count <= 20 else { return (false, "A macro has 1 to 20 steps.") }
        var ran = 0
        for step in steps {
            let tool = step["tool"] as? String ?? ""
            let args = step["args"] as? [String: Any] ?? [:]
            if tool == "observe" { continue }
            if BridgeLimits.saved.guardEnabled, !["wait", "reply", "ignore", "end"].contains(tool) {
                let appNow = await currentApp()
                let namesNow = await controls?()
                names = namesNow
                let verdict = guardRail.inspect(app: appNow, names: namesNow)
                let screenHash = CompactTreeSerializer.screenDigest(app: appNow, names: namesNow)
                if verdict.action == .stop, !isScreenAllowed(verdict, hash: screenHash) {
                    return await guardTripScreen(verdict, hash: screenHash)
                }
            }
            let result = await apply(tool, args)
            if !result.ok { return (false, "step \(ran + 1) of \(steps.count) failed: \(result.note)") }
            ran += 1
        }
        return (true, "macro: \(ran) steps")
    }

    /// Screen-level hard stop (e.g. triggered mid-macro).
    private func guardTripScreen(_ verdict: SecurityGuard.Verdict, hash: String) async -> (ok: Bool, note: String) {
        counters["guard", default: 0] += 1
        _ = await post("v1/device/state", body: [
            "v": 1, "seq": nextSeq(), "view": view, "m": "guard", "guard": ["code": verdict.code],
        ])
        lastSentChange = changedAt
        let allowed = await consent("\(verdict.why) 이 화면에서 계속 허용할까요?")
        guard allowed else { active = false; return (false, "refused by the hard stop; the owner said no") }
        allowedScreen = (view: view, code: verdict.code, hash: hash)
        pendingMode = "tree"
        return (false, "stopped by hard stop (\(verdict.code)). The owner allowed this screen; send the next step.")
    }

    /// Text-level hard stop (ID/card number in paste or type_text). Does NOT disable screen guards,
    /// and if the owner approves, lets this single command proceed without an infinite re-prompt loop.
    private func guardTripText(_ verdict: SecurityGuard.Verdict) async -> Bool {
        counters["guard", default: 0] += 1
        _ = await post("v1/device/state", body: [
            "v": 1, "seq": nextSeq(), "view": view, "m": "guard", "guard": ["code": verdict.code],
        ])
        lastSentChange = changedAt
        let allowed = await consent("\(verdict.why) 이 입력을 한 번 허용할까요?")
        if !allowed { active = false; return false }
        pendingMode = "tree"
        return true
    }

    /// The owner's Allow / Don't Allow card, the same one RouterCall uses.
    private func consent(_ question: String) async -> Bool {
        let request = OwnerAsk(["text": question])
        asked = (request.id, nil)
        defer { asked = nil; onAsked?(request) }
        guard await onAsk?(request) == true else { return false }
        let end = now + 90
        while asked?.yes == nil, now < end, active, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return asked?.yes == true && active
    }

    // MARK: Relay I/O

    private func open(relay: URL, credentials: String, caps: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: relay.appendingPathComponent("v1/device/hello"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer " + credentials, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "v": 1,
            "dev": ["ios": UIDevice.current.systemVersion,
                    "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""],
            "caps": caps,
        ])
        let data: Data, response: URLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            throw FlightFault.service("Couldn’t reach the bridge. Check your connection and the relay address.", by: "Pickle Bridge")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 401 { throw GlideError.account("The bridge refused the saved token.") }
        if status == 423 || status == 429 { throw FlightFault.service("The bridge is stopped. Start it again on the phone.", by: "Pickle Bridge") }
        guard status == 200 else { throw FlightFault.service("The bridge answered HTTP \(status).", by: "Pickle Bridge") }
        return json
    }

    /// Sends JSON to the relay with `?sid=` attached (required by Worker `/v1/device/state` & `/bye`).
    private func post(_ suffix: String, body: [String: Any], attachSID: Bool = true) async -> [String: Any] {
        guard let base = relay else { return [:] }
        var target = base.appendingPathComponent(suffix)
        if attachSID, !sid.isEmpty, var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) {
            var items = parts.queryItems ?? []
            items.append(URLQueryItem(name: "sid", value: sid))
            parts.queryItems = items
            if let withQuery = parts.url { target = withQuery }
        }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        do {
            let (data, response) = try await http.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 409 || status == 410 {
                counters["http-\(status)", default: 0] += 1
                active = false
                return ["stop": true]
            }
            guard status == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                counters["http-\(status)", default: 0] += 1
                return [:]
            }
            return json
        } catch {
            counters["net", default: 0] += 1
            return [:]
        }
    }

    /// Best effort: tell the relay this session is over so the agent stops waiting.
    private func farewell() async {
        guard !sid.isEmpty, relay != nil, !closed else { return }
        _ = await post("v1/device/bye", body: ["sid": sid], attachSID: true)
        sid = ""
    }
}
