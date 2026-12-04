import AppKit

/// Which windows of a layout to show: everything, one desktop, or windows whose desktop is unknown.
enum DesktopFilter: Hashable {
    case all, desk(Desk), unknown

    func includes(_ r: WindowRecord, in layout: Layout) -> Bool {
        switch self {
        case .all: return true
        case .desk(let d): return layout.desk(of: r) == d
        case .unknown: return layout.desk(of: r) == nil
        }
    }

    /// "Desktop 2", with the display when the layout has several ("Desktop 2 · Studio Display", short: "Studio 2").
    func title(in layout: Layout, short: Bool = false) -> String {
        switch self {
        case .all: return short ? "All" : "All Desktops"
        case .unknown: return short ? "Other" : "Other Windows"
        case .desk(let d):
            guard layout.displays.count > 1, let name = layout.displays.first(where: { $0.key == d.displayKey })?.name else { return "Desktop \(d.number)" }
            if !short { return "Desktop \(d.number) · \(name)" }
            func first(_ s: String) -> String { String(s.split(separator: " ").first ?? Substring(s)) }
            let unique = layout.displays.filter { first($0.name) == first(name) }.count == 1
            return "\(unique ? first(name) : name) \(d.number)"
        }
    }

    /// Filters that have at least one window: display by display, in desktop order.
    static func present(in layout: Layout, includeRemembered: Bool = true) -> [DesktopFilter] {
        let windows = includeRemembered ? layout.windows : layout.open
        var out = layout.desks(includeRemembered: includeRemembered).map { DesktopFilter.desk($0) }
        if windows.contains(where: { layout.desk(of: $0) == nil }) { out.append(.unknown) }
        return out
    }
}

/// Pure geometry for drawing a saved layout: display and window rects scaled into a (flipped) view.
struct LayoutGeometry {
    struct Item { let rec: WindowRecord; let rect: CGRect }
    let displays: [(info: DisplayInfo, rect: CGRect)]
    /// Back-to-front: larger windows first so small ones stay visible on top.
    let items: [Item]

    init(layout: Layout, filter: DesktopFilter, in bounds: CGRect, inset: CGFloat = 4, includeRemembered: Bool = true) {
        // One desktop lives on one display: show just that display, as large as it fits.
        var shown = layout.displays
        if case .desk(let d) = filter, let only = layout.displays.first(where: { $0.key == d.displayKey }) { shown = [only] }
        let union = shown.reduce(CGRect.null) { $0.union($1.frame.cg) }
        guard !union.isNull, union.width > 0, union.height > 0 else { displays = []; items = []; return }
        let s = min((bounds.width - 2 * inset) / union.width, (bounds.height - 2 * inset) / union.height)
        let ox = bounds.minX + (bounds.width - union.width * s) / 2
        let oy = bounds.minY + (bounds.height - union.height * s) / 2
        func map(_ r: CGRect) -> CGRect {
            CGRect(x: ox + (r.minX - union.minX) * s, y: oy + (r.minY - union.minY) * s, width: r.width * s, height: r.height * s)
        }
        let byKey = Dictionary(layout.displays.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        displays = shown.map { ($0, map($0.frame.cg).integral) }
        let area = map(union)
        items = layout.windows.filter { filter.includes($0, in: layout) && !$0.minimized && (includeRemembered || $0.stale != true) }.compactMap { rec in
            let d = byKey[rec.displayKey]
            let frame = d.map { rec.rel.cg.offsetBy(dx: $0.frame.x, dy: $0.frame.y) } ?? rec.abs.cg
            var r = map(frame)
            if let d { r = r.intersection(map(d.frame.cg)) }
            r = r.intersection(area)
            return r.isNull || r.width < 1 || r.height < 1 ? nil : Item(rec: rec, rect: r)
        }.sorted { $0.rect.width * $0.rect.height > $1.rect.width * $1.rect.height }
    }

    /// Topmost window under a point.
    func item(at p: CGPoint) -> Item? { items.last { $0.rect.contains(p) } }
}

enum AppLook {
    private static var icons: [String: NSImage] = [:]

    static func icon(_ bundleID: String) -> NSImage {
        if let i = icons[bundleID] { return i }
        let img: NSImage
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            img = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            img = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
        }
        icons[bundleID] = img
        return img
    }

    /// Stable per-app tint.
    static func color(_ bundleID: String) -> NSColor {
        var h: UInt32 = 5381
        for b in bundleID.utf8 { h = (h &* 33) &+ UInt32(b) }
        return NSColor(calibratedHue: CGFloat(h % 360) / 360, saturation: 0.42, brightness: 0.92, alpha: 1)
    }
}

/// Draws one desktop of a layout: monitors as rounded panels, windows as tinted rectangles with app icons.
final class LayoutMapView: NSView, NSViewToolTipOwner {
    var layout: Layout? { didSet { needsDisplay = true; rebuildToolTips() } }
    var filter: DesktopFilter = .all { didSet { needsDisplay = true; rebuildToolTips() } }
    /// Draw display names and app names (off for small thumbnails).
    var showLabels = true
    /// Draw the display name on each display (off where a caption already says it).
    var showDisplayNames = true
    /// Also draw (dashed) where closed apps were last seen.
    /// Stronger outline, for the desktop on screen right now.
    var highlighted = false
    var showRemembered = true { didSet { needsDisplay = true; rebuildToolTips() } }
    var onClick: (() -> Void)?
    private var geometry: LayoutGeometry?

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuildToolTips()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let layout else { return }
        let g = LayoutGeometry(layout: layout, filter: filter, in: bounds, includeRemembered: showRemembered)
        geometry = g
        let small = bounds.width < 260

        for (_, r) in g.displays {
            let panel = NSBezierPath(roundedRect: r, xRadius: small ? 3 : 6, yRadius: small ? 3 : 6)
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            panel.fill()
            NSColor.labelColor.withAlphaComponent(highlighted ? 0.45 : 0.18).setStroke()
            panel.lineWidth = 1
            panel.stroke()
        }

        for it in g.items {
            let stale = it.rec.stale == true
            let r = it.rect.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: r, xRadius: small ? 2 : 4, yRadius: small ? 2 : 4)
            let tint = AppLook.color(it.rec.bundleID)
            tint.withAlphaComponent(stale ? 0.08 : 0.22).setFill()
            path.fill()
            tint.withAlphaComponent(stale ? 0.5 : 0.8).setStroke()
            path.lineWidth = 1
            if stale { path.setLineDash([4, 3], count: 2, phase: 0) }
            path.stroke()

        }

        // Display names last, on a pill, so windows never cover them.
        if showLabels && showDisplayNames && !small {
            for (info, r) in g.displays {
                let text = info.name + (info.isMain ? " (main)" : "")
                let w = min((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]).width + 14, r.width - 12)
                let pill = CGRect(x: r.minX + 6, y: r.maxY - 24, width: w, height: 18)
                NSColor.windowBackgroundColor.withAlphaComponent(0.85).setFill()
                NSBezierPath(roundedRect: pill, xRadius: 9, yRadius: 9).fill()
                label(text, in: pill.insetBy(dx: 7, dy: 1), size: 11, color: .secondaryLabelColor, align: .bottomLeft)
            }
        }

        // Icons + names: windows sharing a center (maximized apps, stacked dialogs) are drawn as one row of icons
        // with a combined label, so nothing overprints.
        var clusters: [[LayoutGeometry.Item]] = []
        for it in g.items {
            let c = CGPoint(x: it.rect.midX, y: it.rect.midY)
            if let i = clusters.firstIndex(where: { hypot($0[0].rect.midX - c.x, $0[0].rect.midY - c.y) < (small ? 8 : 30) }) {
                clusters[i].append(it)
            } else { clusters.append([it]) }
        }
        var placed: [CGRect] = []
        for cl in clusters {
            let r = cl.map(\.rect).min { $0.width * $0.height < $1.width * $1.height }!
            // Names may spread over the largest window of the stack; icons stay inside the smallest.
            let wide = cl.map(\.rect).max { $0.width < $1.width }!
            var seen = Set<String>()
            let all = cl.reversed().filter { seen.insert($0.rec.bundleID).inserted }
            let side = min(small ? 20 : 36, r.height * 0.55, max((r.width - 8) / CGFloat(all.count) - 3, small ? 10 : 20))
            guard side >= 7 else { continue }
            let apps = Array(all.prefix(max(Int((r.width - 4) / (side + 3)), 1)))
            let nameH: CGFloat = showLabels && !small && r.height > side + 26 ? 16 : 0
            let rowW = CGFloat(apps.count) * side + CGFloat(apps.count - 1) * 3
            var x = r.midX - rowW / 2
            var y = r.midY - (side + nameH) / 2
            // Nudge down (then up) past labels already drawn, staying inside the window where possible.
            let labelW = nameH > 0 ? min(r.width - 8, 220) : rowW
            func block(_ y: CGFloat) -> CGRect { CGRect(x: r.midX - max(rowW, labelW) / 2, y: y, width: max(rowW, labelW), height: side + nameH + 2) }
            for step in [0, 1, -1, 2, -2] as [CGFloat] {
                let cand = r.midY - (side + nameH) / 2 + step * (side + nameH + 6)
                // Icons never leave their window (in a thumbnail they would land on the caption).
                if cand < r.minY || cand + side + nameH > r.maxY { continue }
                if !placed.contains(where: { $0.intersects(block(cand)) }) { y = cand; break }
            }
            placed.append(block(y))
            for it in apps {
                AppLook.icon(it.rec.bundleID).draw(in: CGRect(x: x, y: y, width: side, height: side), from: .zero, operation: .sourceOver,
                                                   fraction: it.rec.stale == true ? 0.45 : 1, respectFlipped: true, hints: nil)
                x += side + 3
            }
            if nameH > 0 {
                let half = min(r.midX - wide.minX, wide.maxX - r.midX) - 4
                label(apps.map(\.rec.appName).joined(separator: ", "), in: CGRect(x: r.midX - half, y: y + side + 2, width: half * 2, height: nameH),
                      size: 11, color: .labelColor, align: .center)
            }
        }
    }

    private enum Align { case center, bottomLeft }

    private func label(_ s: String, in r: CGRect, size: CGFloat, color: NSColor, align: Align) {
        let para = NSMutableParagraphStyle()
        para.alignment = align == .center ? .center : .left
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .medium),
                                                    .foregroundColor: color, .paragraphStyle: para]
        let h = ceil(NSFont.systemFont(ofSize: size).boundingRectForFont.height)
        let rect = align == .center ? CGRect(x: r.minX, y: r.minY, width: r.width, height: h)
                                    : CGRect(x: r.minX, y: r.maxY - h, width: r.width, height: h)
        (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
    }

    // MARK: tooltips and clicks

    private func rebuildToolTips() {
        removeAllToolTips()
        guard let layout, showLabels else { return }
        for it in LayoutGeometry(layout: layout, filter: filter, in: bounds, includeRemembered: showRemembered).items {
            addToolTip(it.rect, owner: self, userData: nil)
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                       userData data: UnsafeMutableRawPointer?) -> String {
        guard let it = geometry?.item(at: point) else { return "" }
        return WindowText.describe(it.rec, in: layout)
    }

    override func mouseUp(with event: NSEvent) {
        guard let onClick else { return super.mouseUp(with: event) }
        enclosingMenuItem?.menu?.cancelTracking()
        onClick()
    }
}

enum WindowText {
    static func describe(_ r: WindowRecord, in layout: Layout? = nil) -> String {
        var s = r.appName
        if !r.title.isEmpty && r.title != r.appName { s += " — \(r.title)" }
        s += "\n\(Int(r.rel.w))×\(Int(r.rel.h)) at \(Int(r.rel.x)),\(Int(r.rel.y))"
        if let d = layout?.desk(of: r)?.number ?? r.desktop { s += " · Desktop \(d)" }
        if r.minimized { s += " · minimized" }
        if r.stale == true { s += " · app not running (remembered)" }
        return s
    }
}

/// One desktop in the menu: a thumbnail of its display and the apps on it. Click to open it in the Layouts window.
final class DeskRowView: NSView {
    static let width: CGFloat = 330
    private let onClick: () -> Void
    private var hover = false { didSet { needsDisplay = true } }

    init(layout: Layout, desk: Desk, current: Bool, onClick: @escaping () -> Void) {
        self.onClick = onClick
        let display = layout.displays.first { $0.key == desk.displayKey }
        let aspect = display.map { min(max($0.frame.h / max($0.frame.w, 1), 0.4), 0.75) } ?? 0.6
        let thumbW: CGFloat = 68, thumbH = (thumbW * aspect).rounded()
        let h = max(thumbH + 12, 48)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: h))
        autoresizingMask = [.width]

        let map = LayoutMapView(frame: NSRect(x: 16, y: ((h - thumbH) / 2).rounded(), width: thumbW, height: thumbH))
        map.showLabels = false
        map.showRemembered = false
        map.highlighted = current
        map.layout = layout
        map.filter = .desk(desk)
        addSubview(map)

        let apps = layout.apps(on: desk).map(\.appName)
        let x = map.frame.maxX + 11, w = Self.width - x - 16
        let title = NSTextField(labelWithString: "Desktop \(desk.number)")
        title.font = .systemFont(ofSize: 13, weight: current ? .semibold : .regular)
        title.frame = NSRect(x: x, y: (h / 2).rounded(), width: w, height: 17)
        title.autoresizingMask = [.width]
        addSubview(title)

        let names = NSTextField(labelWithString: apps.joined(separator: ", "))
        names.font = .systemFont(ofSize: 11)
        names.textColor = .secondaryLabelColor
        names.lineBreakMode = .byTruncatingTail
        names.frame = NSRect(x: x, y: (h / 2).rounded() - 16, width: w, height: 15)
        names.autoresizingMask = [.width]
        addSubview(names)

        if current {
            let now = NSTextField(labelWithString: "on screen")
            now.font = .systemFont(ofSize: 10, weight: .medium)
            now.textColor = .tertiaryLabelColor
            now.alignment = .right
            now.frame = NSRect(x: Self.width - 16 - 70, y: (h / 2).rounded() + 1, width: 70, height: 14)
            now.autoresizingMask = [.minXMargin]
            addSubview(now)
        }
        toolTip = apps.joined(separator: ", ") + "\nClick to see this desktop in the Layouts window"
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The whole row is one target.
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }

    override func draw(_ dirtyRect: NSRect) {
        guard hover else { return }
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func mouseUp(with event: NSEvent) {
        enclosingMenuItem?.menu?.cancelTracking()
        onClick()
    }

    /// Displays that have desktops to list, each with its rows' desktops. Shared by the menu and `render --menu`.
    static func sections(_ layout: Layout) -> [(title: String, desks: [Desk])] {
        let desks = layout.desks(includeRemembered: false)
        var out = layout.orderedDisplays.map { d in (d.name, desks.filter { $0.displayKey == d.key }) }
        let known = Set(layout.displays.map(\.key))
        out.append(("Other Displays", desks.filter { !known.contains($0.displayKey) }))
        return out.filter { !$0.1.isEmpty }.map { (title: $0.0, desks: $0.1) }
    }

    /// The desktop list as one view, the way the menu shows it (for screenshots).
    static func preview(_ layout: Layout) -> NSView {
        var views: [NSView] = []
        for (i, s) in sections(layout).enumerated() {
            let head = NSTextField(labelWithString: s.title)
            head.font = .systemFont(ofSize: 11, weight: .semibold)
            head.textColor = .secondaryLabelColor
            let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: i == 0 ? 24 : 30))
            head.frame = NSRect(x: 16, y: 4, width: width - 32, height: 15)
            box.addSubview(head)
            views.append(box)
            views += s.desks.enumerated().map { j, d in DeskRowView(layout: layout, desk: d, current: j == 0) {} }
        }
        let total = views.reduce(8) { $0 + $1.frame.height }
        let out = NSView(frame: NSRect(x: 0, y: 0, width: width, height: total))
        var y = total - 4
        for v in views { y -= v.frame.height; v.setFrameOrigin(NSPoint(x: 0, y: y)); out.addSubview(v) }
        return out
    }
}

/// Every desktop of a layout as a card: its display with the windows on it. "All" in the Layouts window.
final class DeskBoardView: NSView {
    var saved: Layout? { didSet { rebuild() } }
    var showRemembered = false { didSet { rebuild() } }
    var onSelect: ((DesktopFilter) -> Void)?
    private var cards: [(title: NSTextField, map: LayoutMapView)] = []

    override var isFlipped: Bool { true }

    private func rebuild() {
        subviews.forEach { $0.removeFromSuperview() }
        cards = []
        guard let layout = saved else { return }
        let visible = PrivateAPI.visibleSpaceKeys
        for f in DesktopFilter.present(in: layout, includeRemembered: showRemembered) {
            var current = false
            if case .desk(let d) = f { current = visible.contains(d.spaceKey) }
            let title = NSTextField(labelWithString: f.title(in: layout) + (current ? "  ·  on screen" : ""))
            title.font = .systemFont(ofSize: 12, weight: current ? .semibold : .medium)
            title.textColor = current ? .labelColor : .secondaryLabelColor
            title.lineBreakMode = .byTruncatingTail
            title.alignment = .center
            let map = LayoutMapView()
            map.showDisplayNames = false
            map.showRemembered = showRemembered
            map.highlighted = current
            map.layout = layout
            map.filter = f
            map.onClick = { [weak self] in self?.onSelect?(f) }
            addSubview(title)
            addSubview(map)
            cards.append((title, map))
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard !cards.isEmpty else { return }
        let cols = cards.count == 1 ? 1 : (cards.count <= 4 ? 2 : 3)
        let rows = (cards.count + cols - 1) / cols
        let gap: CGFloat = 16, cap: CGFloat = 22
        let w = ((bounds.width - CGFloat(cols - 1) * gap) / CGFloat(cols)).rounded(.down)
        let h = ((bounds.height - CGFloat(rows - 1) * gap) / CGFloat(rows)).rounded(.down)
        for (i, c) in cards.enumerated() {
            let x = CGFloat(i % cols) * (w + gap), y = CGFloat(i / cols) * (h + gap)
            c.title.frame = NSRect(x: x + 4, y: y, width: w - 8, height: 16)
            c.map.frame = NSRect(x: x, y: y + cap, width: w, height: max(h - cap, 10))
        }
    }
}
