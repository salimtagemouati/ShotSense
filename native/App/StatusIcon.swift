import AppKit

/// Menu bar mark drawn from the app icon: four viewfinder corners framing two stacked capture cards.
/// It is a template image, so AppKit tints it for light, dark, tinted and highlighted menu bars.
enum StatusIcon {
    static let pointSize = NSSize(width: 18, height: 18)

    static func image(accessibilityDescription: String = "ShotSense") -> NSImage {
        let image = NSImage(size: pointSize, flipped: false) { rect in
            draw(in: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    static func draw(in rect: NSRect) {
        let s = min(rect.width, rect.height) / 18
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        NSColor.black.setStroke()
        NSColor.black.setFill()

        // Viewfinder corners with round caps, inset so the stroke stays inside the 18 pt square.
        let corners = NSBezierPath()
        corners.lineWidth = 1.5 * s
        corners.lineCapStyle = .round
        corners.lineJoinStyle = .round
        let (lo, hi, arm, r): (CGFloat, CGFloat, CGFloat, CGFloat) = (1.5, 16.5, 4.2, 1.9)
        for (cx, cy, dx, dy) in [(lo, lo, 1.0, 1.0), (hi, lo, -1.0, 1.0), (lo, hi, 1.0, -1.0), (hi, hi, -1.0, -1.0)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            corners.move(to: p(cx, cy + dy * arm))
            corners.line(to: p(cx, cy + dy * r))
            corners.curve(to: p(cx + dx * r, cy), controlPoint1: p(cx, cy + dy * r * 0.45), controlPoint2: p(cx + dx * r * 0.45, cy))
            corners.line(to: p(cx + dx * arm, cy))
        }
        corners.stroke()

        // Two tilted cards. The back card is an outline so the pair still reads at 1x.
        func card(center: NSPoint, angle: CGFloat) -> NSBezierPath {
            let path = NSBezierPath(roundedRect: NSRect(x: -3.5 * s, y: -2.25 * s, width: 7.0 * s, height: 4.5 * s),
                                    xRadius: 1.2 * s, yRadius: 1.2 * s)
            var transform = AffineTransform(translationByX: center.x, byY: center.y)
            transform.rotate(byDegrees: angle)
            path.transform(using: transform)
            return path
        }
        let back = card(center: p(8.1, 7.7), angle: 16)
        back.lineWidth = 1.3 * s
        back.stroke()
        let front = card(center: p(9.8, 10.3), angle: 16)
        // Clear a gap around the front card so the outline behind it does not touch it.
        if let context = NSGraphicsContext.current {
            context.saveGraphicsState()
            context.compositingOperation = .clear
            let gap = front.copy() as! NSBezierPath
            gap.lineWidth = 2.0 * s
            gap.stroke()
            gap.fill()
            context.restoreGraphicsState()
        }
        front.fill()
    }
}
