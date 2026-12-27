import CoreGraphics
import Foundation

/// Turns the control names iOS gives for the app in front (`ControlNames`, from
/// Context.rs `list()`) into the smallest text that still says what can be
/// touched and where. The picture is only for when this text isn't enough.
///
/// One node is
///     [id, label, role, left, top, wide, tall]     (thousandths of the screen)
/// plus the state (0/1) for a switch ("s"), or the touch point [x, y] when it is
/// more than 30‰ away from the middle of the frame.
/// Roles: "b" button / link / field, "s" switch, "c" chosen (open tab, picked
/// row), "<" back, "t" text.
///
/// The id is 24-bit FNV-1a (6 hex chars) of the label and the quantized frame,
/// so the same control keeps the same id on the next screen and a diff can name
/// it without sending it again. A screen with nothing new is ~43 bytes (~12 tokens).
struct CompactTreeSerializer {
    struct Options: Equatable, Sendable {
        var maxNodes = 40
        var labelCap = 48
        var interactiveOnly = true
        var hideKeyboardKeys = true
        var omitSecure = false
        var quantize = 1000.0

        static let standard = Options()
        /// Every labelled node and longer labels: asked for only when needed.
        static let detail = Options(maxNodes: 80, labelCap: 80, interactiveOnly: false, hideKeyboardKeys: true, omitSecure: false)
    }

    struct Node: Equatable {
        let id: String
        /// Canonical JSON array; the diff compares this line.
        let line: String
        let json: [Any]

        static func == (a: Node, b: Node) -> Bool { a.id == b.id && a.line == b.line }
    }

    private(set) var last: [String: Node] = [:]
    private(set) var lastHash = ""
    /// The control behind each id of the snapshot last sent, for `tap_id`.
    private(set) var items: [String: ControlNames.Item] = [:]

    mutating func reset() {
        last = [:]; lastHash = ""; items = [:]
    }

    // MARK: Hashing

    /// FNV-1a, 32 bit. Stable between launches and builds.
    static func fnv(_ text: String) -> UInt32 {
        var hash: UInt32 = 0x811c_9dc5
        for byte in text.utf8 { hash ^= UInt32(byte); hash = hash &* 0x0100_0193 }
        return hash
    }
    /// Strictly 6 lowercase hex characters (24 bits).
    static func code(_ hash: UInt32) -> String { String(format: "%06x", hash & 0x00ff_ffff) }
    static func hash(_ text: String) -> String { code(fnv(text)) }

    /// Lightweight fingerprint of the current screen's controls (including secure items
    /// by position only, never their labels) for per-screen SecurityGuard scoping.
    static func screenDigest(app: String, names: ControlNames?) -> String {
        guard let names, names.ok else { return hash(app.lowercased() + "|empty") }
        let parts = (names.items ?? []).prefix(80).map { item -> String in
            let l = Int((item.left * 100).rounded()), t = Int((item.top * 100).rounded())
            if item.secure == true { return "S@\(l),\(t)" }
            return "\(label(item.label, cap: 24))@\(l),\(t)"
        }
        return hash(app.lowercased() + "|" + parts.joined(separator: ";"))
    }

    static func id(_ item: ControlNames.Item, label: String, _ o: Options) -> String {
        let l = Int((item.left * o.quantize).rounded()), t = Int((item.top * o.quantize).rounded())
        let w = Int((item.wide * o.quantize).rounded()), h = Int((item.tall * o.quantize).rounded())
        return code(fnv("\(label)|\(l),\(t),\(w),\(h)"))
    }

    static func role(_ item: ControlNames.Item) -> String {
        if item.on != nil { return "s" }
        if item.back == true { return "<" }
        if item.chosen == true { return "c" }
        if item.touched { return "b" }
        return "t"
    }

    /// One line, spaces collapsed, cut to `cap` with an ellipsis.
    static func label(_ raw: String, cap: Int) -> String {
        let folded = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return folded.count > cap ? String(folded.prefix(max(1, cap - 1))) + "…" : folded
    }

    // MARK: Building

    static func build(_ names: ControlNames, _ o: Options) -> (nodes: [Node], items: [String: ControlNames.Item]) {
        var rows = [(key: (Int, Int, Int), node: Node, item: ControlNames.Item)]()
        for item in names.items ?? [] {
            // Only omit secure fields when hard-stop guard is enabled.
            if o.omitSecure, item.secure == true { continue }
            if o.hideKeyboardKeys, item.key == true { continue }
            if o.interactiveOnly, !(item.touched || item.chosen == true || item.back == true || item.on != nil) { continue }
            guard [item.x, item.y, item.left, item.top, item.wide, item.tall].allSatisfy({ $0.isFinite }) else { continue }
            let text = label(item.label, cap: o.labelCap)
            guard !text.isEmpty else { continue }
            let l = Int((item.left * o.quantize).rounded()), t = Int((item.top * o.quantize).rounded())
            let w = Int((item.wide * o.quantize).rounded()), h = Int((item.tall * o.quantize).rounded())
            let cx = Int((item.x * o.quantize).rounded()), cy = Int((item.y * o.quantize).rounded())
            let nodeID = id(item, label: text, o)
            var row: [Any] = [nodeID, text, role(item), l, t, w, h]
            if let on = item.on { row.append(on ? 1 : 0) }
            else if abs(cx - (l + w / 2)) > 30 || abs(cy - (t + h / 2)) > 30 { row.append([cx, cy]) }
            guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.withoutEscapingSlashes]),
                  let line = String(data: data, encoding: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [Any] else { continue }
            rows.append(((t, l, w), Node(id: nodeID, line: line, json: json), item))
        }
        rows.sort { $0.key < $1.key }
        var seen = Set<String>()
        var nodes = [Node](), map = [String: ControlNames.Item]()
        for row in rows {
            guard seen.insert(row.node.id).inserted else { continue }
            nodes.append(row.node); map[row.node.id] = row.item
            if nodes.count >= o.maxNodes { break }
        }
        if nodes.isEmpty, o.interactiveOnly, !(names.items ?? []).isEmpty {
            var relaxed = o
            relaxed.interactiveOnly = false
            return build(names, relaxed)
        }
        return (nodes, map)
    }

    // MARK: Encoding

    /// What the relay is told about the screen now. `seq` counts state messages.
    /// `m` is "tree" (first screen or too much changed), "diff" (only what
    /// changed) or "none" (same hash: the screen didn't change).
    mutating func encode(_ names: ControlNames, app: String, view: UInt64, seq: Int,
                         options o: Options = .standard) -> [String: Any] {
        let built = Self.build(names, o)
        let digest = Self.hash(built.nodes.map(\.line).joined(separator: "\n"))
        var message: [String: Any] = ["v": 1, "seq": seq, "view": view, "app": app, "hash": digest]
        if names.whole != true { message["part"] = 1 }
        if names.upright == false { message["rot"] = 1 }

        if digest == lastHash, !lastHash.isEmpty {
            message["m"] = "none"
            return message
        }
        if last.isEmpty {
            message["m"] = "tree"
            message["nodes"] = built.nodes.map(\.json)
        } else {
            var added = [[Any]](), changed = [[Any]](), removed = [String]()
            for node in built.nodes {
                if let old = last[node.id] {
                    if old.line != node.line { changed.append(node.json) }
                } else {
                    added.append(node.json)
                }
            }
            for id in last.keys where built.items[id] == nil { removed.append(id) }
            // More than six in ten nodes changed: the full tree is smaller.
            if added.count + changed.count + removed.count > max(5, built.nodes.count * 6 / 10) {
                message["m"] = "tree"
                message["nodes"] = built.nodes.map(\.json)
            } else {
                message["m"] = "diff"
                if !added.isEmpty { message["add"] = added }
                if !changed.isEmpty { message["set"] = changed }
                if !removed.isEmpty { message["del"] = removed }
            }
        }
        last = Dictionary(uniqueKeysWithValues: built.nodes.map { ($0.id, $0) })
        lastHash = digest
        items = built.items
        return message
    }

    /// The control a `tap_id` names, from the snapshot last sent.
    func item(_ id: String) -> ControlNames.Item? { items[id] }
}
