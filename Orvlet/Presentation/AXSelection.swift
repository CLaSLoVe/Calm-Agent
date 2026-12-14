import AppKit

/// The shared AX reader has no clipboard, file or window-content access.
nonisolated final class AXSelection {
    private let deadline = ProcessInfo.processInfo.systemUptime + 1.2
    private let app: AXUIElement
    private(set) var field: AXUIElement?
    private(set) var window: AXUIElement?
    private(set) var role: String?
    private(set) var subrole: String?

    init(pid: pid_t) { app = AXUIElementCreateApplication(pid) }

    struct Result: Codable {
        let reason: String
        var text: String?
    }

    static func read(expected pid: pid_t, foreground: () -> pid_t?) -> Result {
        guard pid > 0, foreground() == pid else { return Result(reason: "foreground_mismatch") }
        let reader = AXSelection(pid: pid)
        var snapshot = reader.read()
        // Some web hosts expose only their window until an assistive client requests the tree.
        // Never move past an editor or a protected field to find a different selection.
        if snapshot != nil, snapshot?.value == nil,
           reader.field == nil || [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, "AXWebArea", kAXApplicationRole].contains(reader.role),
           foreground() == pid, reader.prepare(reader.app),
           AXUIElementSetAttributeValue(reader.app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
            let window = reader.window
            Thread.sleep(forTimeInterval: 0.06)
            guard foreground() == pid else { return Result(reason: "foreground_changed") }
            snapshot = reader.read()
            if let window, reader.window.map({ CFEqual(window, $0) }) != true { return Result(reason: "window_changed") }
        }
        guard foreground() == pid else { return Result(reason: "foreground_changed") }
        guard let snapshot else { return Result(reason: reader.expired ? "timeout" : "window_changed") }
        if let text = snapshot.value { return Result(reason: "selection", text: text) }
        if snapshot.oversized { return Result(reason: "selection_oversized") }
        if reader.field == nil { return Result(reason: "no_field") }
        if reader.role == nil { return Result(reason: "field_unavailable") }
        return Result(reason: "no_selection")
    }

    private var expired: Bool { ProcessInfo.processInfo.systemUptime >= deadline }

    func prepare(_ object: AXUIElement) -> Bool {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, !Task.isCancelled else { return false }
        AXUIElementSetMessagingTimeout(object, Float(min(remaining, 0.12)))
        return true
    }
    func attribute(_ object: AXUIElement, _ key: String) -> CFTypeRef? {
        guard prepare(object) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(object, key as CFString, &value) == .success else { return nil }
        return value
    }
    func element(_ object: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(object, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    struct Snapshot { let value: String?; let oversized: Bool }

    func read() -> Snapshot? {
        role = nil
        subrole = nil
        field = element(app, kAXFocusedUIElementAttribute)
        let originalWindow = element(app, kAXFocusedWindowAttribute)
        window = originalWindow
        let text = field.flatMap { [self] field -> String? in
            var fieldOwner: pid_t = 0
            guard AXUIElementGetPid(field, &fieldOwner) == .success else { return nil }
            if let originalWindow, let fieldWindow = element(field, kAXWindowAttribute),
               !CFEqual(fieldWindow, originalWindow) { return nil }
            return Self.selectionAlongFocus(from: field, role: { node in
                guard let role = attribute(node, kAXRoleAttribute) as? String, prepare(node) else { return nil }
                var subrole: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(node, kAXSubroleAttribute as CFString, &subrole)
                let kind = subrole as? String
                guard status == .attributeUnsupported || status == .noValue ||
                        (status == .success && kind != nil) else { return nil }
                if CFEqual(node, field) { self.role = role; self.subrole = kind }
                return (role, kind)
            }, parent: { node in
                guard let originalWindow, let parent = element(node, kAXParentAttribute),
                      !CFEqual(parent, originalWindow), !CFEqual(parent, node) else { return nil }
                var owner: pid_t = 0
                guard AXUIElementGetPid(parent, &owner) == .success, owner == fieldOwner else { return nil }
                return parent
            }, read: { node in
                return Self.selectedText(attribute: { attribute(node, $0) }) { name, range in
                    guard prepare(node) else { return nil }
                    var value: CFTypeRef?
                    guard AXUIElementCopyParameterizedAttributeValue(node, name as CFString, range, &value) == .success else { return nil }
                    return value as? String
                }
            })
        }
        if let originalWindow {
            guard let current = element(app, kAXFocusedWindowAttribute), CFEqual(originalWindow, current) else { return nil }
        }
        guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        let oversized = (text?.utf16.count ?? 0) > 48_000
        return Snapshot(value: oversized ? nil : text, oversized: oversized)
    }

    static func rangeText(_ range: CFTypeRef, read: (CFTypeRef) -> String?) -> String? {
        guard CFGetTypeID(range) == AXValueGetTypeID() else { return nil }
        var bounds = CFRange(location: 0, length: 0)
        guard AXValueGetValue(range as! AXValue, .cfRange, &bounds),
              bounds.location >= 0, (1...48_000).contains(bounds.length) else { return nil }
        guard let text = read(range), text.utf16.count == bounds.length,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func selectedText(attribute: (String) -> CFTypeRef?,
                                         parameter: (String, CFTypeRef) -> String?) -> String? {
        if let direct = attribute(kAXSelectedTextAttribute) as? String,
           !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return direct }
        if let range = attribute(kAXSelectedTextRangeAttribute),
           let text = rangeText(range, read: { parameter(kAXStringForRangeParameterizedAttribute, $0) }) {
            return text
        }
        if let marker = attribute("AXSelectedTextMarkerRange") {
            return parameter("AXStringForTextMarkerRange", marker)
        }
        return nil
    }

    static func selectionAlongFocus<Node>(
        from field: Node,
        role: (Node) -> (role: String, subrole: String?)?,
        parent: (Node) -> Node?,
        read: (Node) -> String?
    ) -> String? {
        var candidate: Node? = field
        for _ in 0..<8 {
            guard let node = candidate, let identity = role(node),
                  identity.role != kAXWindowRole, identity.role != kAXApplicationRole,
                  identity.role != kAXSheetRole, identity.role != kAXSecureTextFieldSubrole,
                  identity.role != "AXPasswordField", identity.subrole != kAXSecureTextFieldSubrole,
                  identity.subrole != "AXPasswordField" else { return nil }
            if let text = read(node), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            // A focused editor owns its selection, even when the surrounding page has a separate one.
            if identity.role == kAXTextFieldRole || identity.role == kAXTextAreaRole || identity.role == "AXWebArea" {
                return nil
            }
            candidate = parent(node)
        }
        return nil
    }
}
