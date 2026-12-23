import Cocoa

final class ClickTargetView: NSView {
    private var markers: [ClickMarker] = []
    private var hitCounter = 0
    private var lastSummary = "点击靶区，查看点击位置和输入来源"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1.2
        layer?.borderColor = NSColor(calibratedRed: 0.28, green: 0.42, blue: 0.62, alpha: 0.85).cgColor
        setAccessibilityIdentifier("click_target_pad")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func recordHit(pointInSelf: NSPoint, verdict: EventVerdict, summary: String) {
        hitCounter += 1
        markers.append(ClickMarker(point: pointInSelf, verdict: verdict, index: hitCounter))
        if markers.count > 24 {
            markers.removeFirst(markers.count - 24)
        }
        lastSummary = summary
        needsDisplay = true
    }

    func clearMarkers() {
        markers.removeAll()
        hitCounter = 0
        lastSummary = "已清空靶区标记 — 等待下一次点击测试…"
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        NSColor(calibratedRed: 0.10, green: 0.13, blue: 0.18, alpha: 1.0).setFill()
        bounds.fill()

        NSColor(calibratedWhite: 1.0, alpha: 0.06).setStroke()
        let grid = NSBezierPath()
        grid.lineWidth = 1.0
        var x: CGFloat = 24
        while x < bounds.width {
            grid.move(to: NSPoint(x: x, y: 0))
            grid.line(to: NSPoint(x: x, y: bounds.height))
            x += 24
        }
        var y: CGFloat = 24
        while y < bounds.height {
            grid.move(to: NSPoint(x: 0, y: y))
            grid.line(to: NSPoint(x: bounds.width, y: y))
            y += 24
        }
        grid.stroke()

        let cx = bounds.midX
        let cy = bounds.midY
        NSColor(calibratedRed: 0.40, green: 0.68, blue: 1.0, alpha: 0.25).setStroke()
        let cross = NSBezierPath()
        cross.lineWidth = 1.0
        cross.move(to: NSPoint(x: cx - 14, y: cy))
        cross.line(to: NSPoint(x: cx + 14, y: cy))
        cross.move(to: NSPoint(x: cx, y: cy - 14))
        cross.line(to: NSPoint(x: cx, y: cy + 14))
        cross.stroke()

        for (i, marker) in markers.enumerated() {
            let isLatest = (i == markers.count - 1)
            let radius: CGFloat = isLatest ? 7.0 : 5.0
            let alpha: CGFloat = isLatest ? 1.0 : 0.65

            if isLatest {
                marker.verdict.dotColor.withAlphaComponent(0.28).setFill()
                NSBezierPath(ovalIn: NSRect(x: marker.point.x - 13, y: marker.point.y - 13, width: 26, height: 26)).fill()
            }

            marker.verdict.dotColor.withAlphaComponent(alpha).setFill()
            let dotRect = NSRect(x: marker.point.x - radius, y: marker.point.y - radius, width: radius * 2, height: radius * 2)
            NSBezierPath(ovalIn: dotRect).fill()

            NSColor.white.withAlphaComponent(isLatest ? 0.95 : 0.5).setStroke()
            let border = NSBezierPath(ovalIn: dotRect)
            border.lineWidth = isLatest ? 1.4 : 0.8
            border.stroke()

            let label = "#\(marker.index)"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(alpha)
            ]
            label.draw(at: NSPoint(x: marker.point.x + radius + 3, y: marker.point.y - 5), withAttributes: attrs)
        }

        let barRect = NSRect(x: 0, y: 0, width: bounds.width, height: 24)
        NSColor(calibratedWhite: 0.04, alpha: 0.78).setFill()
        barRect.fill()

        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.90, alpha: 1.0)
        ]
        (lastSummary as NSString).draw(
            in: NSRect(x: 10, y: 4, width: bounds.width - 20, height: 17),
            withAttributes: textAttrs
        )
    }
}
