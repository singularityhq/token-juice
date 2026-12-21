import AppKit
import TokenJuiceCore

/// Draws crisp Retina NSImages for the macOS menu bar item (`isTemplate = false` so semantic colors render cleanly).
enum MenuBarIconRenderer {
    private static let emerald = NSColor(srgbRed: 0.24, green: 0.78, blue: 0.56, alpha: 1.0)
    private static let amber = NSColor(srgbRed: 0.92, green: 0.68, blue: 0.25, alpha: 1.0)
    private static let coral = NSColor(srgbRed: 0.93, green: 0.43, blue: 0.35, alpha: 1.0)
    private static let slate = NSColor(srgbRed: 0.55, green: 0.59, blue: 0.65, alpha: 0.85)

    private static func severityColor(for snap: AccountSnapshot) -> NSColor {
        switch snap.status {
        case .live:
            switch snap.severity {
            case .critical: return coral
            case .warning: return amber
            case .watch, .ok: return emerald
            }
        case .stale, .expired:
            return amber.withAlphaComponent(0.70)
        default:
            return slate
        }
    }

    static func render(
        style: MenuBarStyle,
        snapshots: [AccountSnapshot],
        isDark: Bool
    ) -> NSImage {
        let visible = snapshots.filter { $0.status != .notConfigured }
        switch style {
        case .fleetRing:
            return renderFleetRing(visible: visible, isDark: isDark, monochrome: true)
        case .colorRing:
            return renderFleetRing(visible: visible, isDark: isDark, monochrome: false)
        case .fuelBars:
            return renderFuelBars(visible: visible, isDark: isDark)
        case .fuelArc:
            return renderFuelArc(visible: visible, isDark: isDark)
        }
    }

    /// Segmented Fleet Ring (18×18pt):
    /// - `monochrome == true`: bold monochrome healthy arcs, dimmed over-pace arcs, coral critical arc + center dot.
    /// - `monochrome == false`: full-color emerald / amber / coral arcs.
    private static func renderFleetRing(visible: [AccountSnapshot], isDark: Bool, monochrome: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let hasCritical = visible.contains(where: { $0.status == .live && $0.severity == .critical })
        let useTemplate = monochrome && !hasCritical
        let baseInk: NSColor = useTemplate
            ? .black
            : (isDark ? .white : NSColor(srgbRed: 0.07, green: 0.09, blue: 0.11, alpha: 1.0))

        let img = NSImage(size: size, flipped: false) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let radius: CGFloat = 6.5

            if visible.isEmpty {
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360, clockwise: false)
                path.lineWidth = 2.0
                baseInk.withAlphaComponent(0.42).setStroke()
                path.stroke()
                return true
            }

            let count = visible.count
            if count == 1 {
                let snap = visible[0]
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360, clockwise: false)
                if !monochrome {
                    path.lineWidth = 2.6
                    severityColor(for: snap).setStroke()
                    path.stroke()
                } else if snap.status == .live && snap.severity == .critical {
                    path.lineWidth = 2.6
                    coral.setStroke()
                    path.stroke()
                    coral.setFill()
                    NSBezierPath(ovalIn: NSRect(x: center.x - 1.8, y: center.y - 1.8, width: 3.6, height: 3.6)).fill()
                } else {
                    let dim = snap.status != .live || snap.severity == .warning
                    path.lineWidth = dim ? 2.1 : 2.6
                    baseInk.withAlphaComponent(dim ? 0.45 : 0.90).setStroke()
                    path.stroke()
                }
                return true
            }

            let step: CGFloat = 360.0 / CGFloat(count)
            let gapDeg: CGFloat = min(16.0, max(8.0, step * 0.26))

            for (idx, snap) in visible.enumerated() {
                // Start at 12 o'clock (90°) and sweep clockwise.
                let startDeg = 90.0 - CGFloat(idx) * step - gapDeg / 2.0
                let endDeg = 90.0 - CGFloat(idx + 1) * step + gapDeg / 2.0
                let path = NSBezierPath()
                path.appendArc(withCenter: center, radius: radius, startAngle: startDeg, endAngle: endDeg, clockwise: true)
                path.lineCapStyle = .round

                if !monochrome {
                    path.lineWidth = 2.6
                    severityColor(for: snap).setStroke()
                } else if snap.status == .live && snap.severity == .critical {
                    path.lineWidth = 2.6
                    coral.setStroke()
                } else if snap.status == .live && (snap.severity == .ok || snap.severity == .watch) {
                    path.lineWidth = 2.6
                    baseInk.withAlphaComponent(0.90).setStroke()
                } else {
                    path.lineWidth = 2.1
                    baseInk.withAlphaComponent(0.45).setStroke()
                }
                path.stroke()
            }

            if monochrome && hasCritical {
                coral.setFill()
                NSBezierPath(ovalIn: NSRect(x: center.x - 1.8, y: center.y - 1.8, width: 3.6, height: 3.6)).fill()
            }
            return true
        }
        img.isTemplate = useTemplate
        return img
    }

    /// Multi-Tank Fuel Bars: monochrome healthy tanks, color + top pip on over-pace / near-limit.
    private static func renderFuelBars(visible: [AccountSnapshot], isDark: Bool) -> NSImage {
        let count = max(1, visible.count)
        let bw: CGFloat = count <= 3 ? 5.0 : 4.0
        let gap: CGFloat = 2.0
        let barH: CGFloat = 13.0
        let topPad: CGFloat = 3.0
        let width = CGFloat(count) * bw + CGFloat(max(0, count - 1)) * gap
        let size = NSSize(width: width, height: barH + topPad)

        let img = NSImage(size: size, flipped: false) { _ in
            let trackCol = isDark ? NSColor.white.withAlphaComponent(0.20) : NSColor.black.withAlphaComponent(0.18)
            let monoFill = isDark ? NSColor.white.withAlphaComponent(0.88) : NSColor.black.withAlphaComponent(0.82)

            if visible.isEmpty {
                trackCol.setFill()
                NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bw, height: barH), xRadius: 1.2, yRadius: 1.2).fill()
                return true
            }

            for (idx, snap) in visible.enumerated() {
                let x = CGFloat(idx) * (bw + gap)
                trackCol.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: bw, height: barH), xRadius: 1.2, yRadius: 1.2).fill()

                let used = snap.primaryWindow?.usedPct ?? 0
                let rem = max(8.0, min(100.0, 100.0 - used))
                let fh = max(2.0, CGFloat(rem / 100.0) * barH)

                let fillCol: NSColor
                if snap.status == .live && (snap.severity == .ok || snap.severity == .watch) {
                    fillCol = monoFill
                } else {
                    fillCol = severityColor(for: snap)
                }
                fillCol.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: bw, height: fh), xRadius: 1.2, yRadius: 1.2).fill()

                if snap.status == .live && snap.severity == .critical {
                    coral.setFill()
                    NSBezierPath(ovalIn: NSRect(x: x + (bw - 2.4) / 2, y: barH + 0.6, width: 2.4, height: 2.4)).fill()
                } else if snap.status == .live && snap.severity == .warning {
                    amber.setFill()
                    NSBezierPath(roundedRect: NSRect(x: x + 0.5, y: barH + 1.0, width: bw - 1.0, height: 1.3), xRadius: 0.6, yRadius: 0.6).fill()
                }
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    /// Bold Fuel Arc + Critical-Only numeric badge.
    private static func renderFuelArc(visible: [AccountSnapshot], isDark: Bool) -> NSImage {
        let critCount = visible.filter { $0.status == .live && $0.severity == .critical }.count
        let showBadge = critCount > 0
        let width: CGFloat = showBadge ? 31 : 18
        let size = NSSize(width: width, height: 18)

        let img = NSImage(size: size, flipped: false) { _ in
            let fg = isDark ? NSColor.white.withAlphaComponent(0.90) : NSColor.black.withAlphaComponent(0.85)
            let trackCol = isDark ? NSColor.white.withAlphaComponent(0.22) : NSColor.black.withAlphaComponent(0.18)

            let center = NSPoint(x: 9, y: 8.5)
            let radius: CGFloat = 6.2
            let startDeg: CGFloat = 210 // bottom-left
            let endDeg: CGFloat = -30   // bottom-right (240° clockwise sweep)

            let trackPath = NSBezierPath()
            trackPath.appendArc(withCenter: center, radius: radius, startAngle: startDeg, endAngle: endDeg, clockwise: true)
            trackPath.lineWidth = 2.3
            trackPath.lineCapStyle = .round
            trackCol.setStroke()
            trackPath.stroke()

            let live = visible.filter { $0.status == .live }
            let avgRem: Double = live.isEmpty ? 0 : live.map { max(0, 100 - ($0.primaryWindow?.usedPct ?? 0)) }.reduce(0, +) / Double(live.count)
            let sweep = max(12.0, 240.0 * CGFloat(avgRem / 100.0))
            let fillPath = NSBezierPath()
            fillPath.appendArc(withCenter: center, radius: radius, startAngle: startDeg, endAngle: startDeg - sweep, clockwise: true)
            fillPath.lineWidth = 2.3
            fillPath.lineCapStyle = .round
            (critCount > 0 && avgRem < 30 ? coral : fg).setStroke()
            fillPath.stroke()

            (critCount > 0 ? coral : fg.withAlphaComponent(0.65)).setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 1.6, y: center.y - 1.6, width: 3.2, height: 3.2)).fill()

            if showBadge {
                let pillRect = NSRect(x: 18, y: 3, width: 12, height: 12)
                coral.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6).fill()
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .bold),
                    .foregroundColor: NSColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 1.0)
                ]
                let str = NSAttributedString(string: "\(min(9, critCount))", attributes: attrs)
                let strSize = str.size()
                str.draw(at: NSPoint(x: pillRect.midX - strSize.width / 2, y: pillRect.midY - strSize.height / 2))
            }
            return true
        }
        img.isTemplate = false
        return img
    }
}
