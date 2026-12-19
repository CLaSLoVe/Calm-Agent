import AppKit

enum CapsuleEdge: String, Codable, CaseIterable {
    case left, right, bottom

    var vertical: Bool { self == .left || self == .right }
    var detail: DetailEdge {
        switch self {
        case .left: .right
        case .right: .left
        case .bottom: .above
        }
    }
    var chevron: String {
        switch self {
        case .left: "chevron.right"
        case .right: "chevron.left"
        case .bottom: "chevron.up"
        }
    }
    func inward(_ delta: NSPoint) -> CGFloat {
        switch self {
        case .left: delta.x
        case .right: -delta.x
        case .bottom: delta.y
        }
    }
    func distance(to point: NSPoint, in screen: NSRect) -> CGFloat {
        switch self {
        case .left: max(0, point.x - screen.minX)
        case .right: max(0, screen.maxX - point.x)
        case .bottom: max(0, point.y - screen.minY)
        }
    }
}

/// A normalized position along a display's usable edge survives resolution and Dock changes.
struct EdgeParking: Equatable, Codable {
    var edge: CapsuleEdge = .right
    var position: CGFloat = 0.5
    var displayID: String?

    static func restore(_ preferences: UserDefaults) -> Self {
        guard let data = preferences.data(forKey: "capsule.edgeParking") else { return Self() }
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(Self.self, from: data) {
            return (0...1).contains(saved.position) ? saved : Self()
        }
        // A horizontal offset on the former top edge has no vertical equivalent.
        struct Legacy: Decodable { let edge: String; let displayID: String? }
        guard let old = try? decoder.decode(Legacy.self, from: data), old.edge == "top" else { return Self() }
        let moved = Self(edge: .right, displayID: old.displayID)
        moved.save(preferences)
        return moved
    }

    func save(_ preferences: UserDefaults) {
        preferences.set(try? JSONEncoder().encode(self), forKey: "capsule.edgeParking")
    }

    func moving(to point: NSPoint, offset: CGFloat, on display: PresentationDisplay) -> Self {
        let screen = display.visible
        let nearest = CapsuleEdge.allCases.min {
            $0.distance(to: point, in: screen) < $1.distance(to: point, in: screen)
        } ?? edge
        // Give the current edge a little priority near a corner.
        let side = nearest.distance(to: point, in: screen) + 10 < edge.distance(to: point, in: screen) ? nearest : edge
        let along = side.vertical ? point.y - screen.minY : point.x - screen.minX
        let fraction = (along - (side == edge ? offset : 0)) / max(1, side.vertical ? screen.height : screen.width)
        return Self(edge: side, position: min(1, max(0, fraction)), displayID: display.identifier)
    }

    func anchor(size: NSSize, in screen: NSRect) -> NSRect {
        func start(_ low: CGFloat, _ length: CGFloat, _ span: CGFloat) -> CGFloat {
            low + min(max(0, length - span), max(0, (length * position - span / 2).rounded()))
        }
        let x = edge.vertical ? (edge == .left ? screen.minX : screen.maxX - size.width)
            : start(screen.minX, screen.width, size.width)
        let y = edge.vertical ? start(screen.minY, screen.height, size.height) : screen.minY
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }
}

/// The slot coordinate system stays fixed while the window crops down to the visible tabs.
struct EdgeStripLayout: Equatable {
    let edge: CapsuleEdge
    let expanded: Bool
    let size: NSSize
    let toolbar: CGRect
    let rows: [UUID: CGRect]
    private let occupied: CGRect
    private let tools: [CapsuleTool?]

    var grip: CGRect {
        CGRect(x: toolbar.minX + toolCenter(nil).x - Self.tab / 2, y: toolbar.midY - Self.tab / 2,
               width: Self.tab, height: Self.tab)
    }
    var visible: CGRect {
        expanded ? CGRect(origin: .zero, size: size) : occupied.union(grip)
    }

    static let tab: CGFloat = 30
    static let toggleWidth: CGFloat = 22
    static let barWidth: CGFloat = 142
    static let gap: CGFloat = 4

    init(edge: CapsuleEdge, expanded: Bool, items: [(id: UUID, full: Bool, actionWidth: CGFloat)]) {
        self.edge = edge
        self.expanded = expanded
        let vertical = edge.vertical
        let count = CGFloat(items.count)
        let button = items.map(\.actionWidth).max() ?? 0
        let width = vertical || items.count == 1 ? CalmVisualStyle.rowWidth : max(84, button + 50)
        let height = vertical ? CalmVisualStyle.rowHeight : 64
        let step = (vertical ? height : width) + Self.gap
        let length = max(0, step * count - Self.gap)
        let barHeight: CGFloat = 36
        let breadth = vertical ? Self.barWidth : max(Self.barWidth, length + 12)
        let depth = items.isEmpty ? Self.tab : (vertical ? length + 6 : height) + barHeight
        size = NSSize(width: breadth, height: depth)
        let emptyX: CGFloat = vertical ? (edge == .right ? breadth - Self.tab : 0) : (breadth - Self.tab) / 2
        let emptyTab = CGRect(x: emptyX, y: edge == .bottom ? depth - Self.tab : 0, width: Self.tab, height: Self.tab)
        var slots: [UUID: CGRect] = [:]
        var occupied = items.isEmpty ? emptyTab : CGRect.null
        for (index, item) in items.enumerated() {
            let full = expanded || item.full
            let w = vertical && !full ? Self.tab : width
            let h = !vertical && !full ? Self.tab : height
            let offset = CGFloat(index) * step
            let rect = CGRect(x: vertical ? (edge == .right ? breadth - w : 0) : (breadth - length) / 2 + offset,
                              y: vertical ? 6 + offset : depth - h,
                              width: w, height: h)
            slots[item.id] = rect
            occupied = occupied.union(rect)
        }
        rows = slots
        self.occupied = occupied
        toolbar = CGRect(x: (breadth - Self.barWidth) / 2, y: items.isEmpty ? 1 : (vertical ? depth : occupied.minY) - 32,
                         width: Self.barWidth, height: 28)

        // In an empty strip the plus stays at the edge, with the grip next to it.
        var order: [CapsuleTool?] = CapsuleTool.allCases.map { $0 }
        let anchor = edge == .left ? 0 : edge == .right ? 4 : 2
        if items.isEmpty {
            order.removeAll { $0 == .add }
            order.insert(nil, at: min(anchor, order.count))
            order.insert(.add, at: anchor)
        } else {
            order.insert(nil, at: anchor)
        }
        tools = order
    }

    func toolCenter(_ tool: CapsuleTool?) -> CGPoint {
        CGPoint(x: 15 + CGFloat(tools.firstIndex(of: tool) ?? 0) * 28, y: 14)
    }

    func screenRect(_ rect: CGRect, in anchor: NSRect) -> NSRect {
        anchor.stripRect(rect)
    }

    func hit(_ point: NSPoint?, in anchor: NSRect) -> (inside: Bool, id: UUID?) {
        guard let point else { return (false, nil) }
        let local = CGPoint(x: point.x - anchor.minX, y: anchor.maxY - point.y)
        guard visible.contains(local) else { return (false, nil) }
        let id = rows.first { _, row in
            expanded && edge.vertical ? (row.minY..<row.maxY).contains(local.y) : row.contains(local)
        }?.key
        return (expanded || rows.isEmpty || id != nil || grip.contains(local), id)
    }

    func place(at parking: EdgeParking, content: NSSize?, in screen: NSRect) -> ShellLayout {
        let anchor = parking.anchor(size: size, in: screen)
        let corner = DockCorner(anchor: anchor, screen: screen)
        guard let content else {
            return ShellLayout(frame: screenRect(visible, in: anchor), compact: anchor, content: .zero, edge: nil, corner: corner)
        }
        let gap: CGFloat = 5
        let safe = screen.insetBy(dx: 8, dy: 8)
        let width = min(content.width, max(1, safe.width - (edge.vertical ? anchor.width + gap : 0)))
        let height = min(content.height, max(1, safe.height - (edge.vertical ? 0 : anchor.height + gap)))
        var card = corner.align(NSSize(width: width, height: height), to: anchor)
        switch edge {
        case .left: card.origin.x = anchor.maxX + gap
        case .right: card.origin.x = anchor.minX - gap - width
        case .bottom: card.origin.y = anchor.maxY + gap
        }
        card.origin.x = min(max(safe.minX, card.minX), safe.maxX - width)
        card.origin.y = min(max(safe.minY, card.minY), safe.maxY - height)
        return ShellLayout(frame: anchor.union(card), compact: anchor, content: card, edge: edge.detail, corner: corner)
    }
}
