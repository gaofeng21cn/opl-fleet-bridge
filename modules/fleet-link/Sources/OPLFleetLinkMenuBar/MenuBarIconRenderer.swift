#if os(macOS)
import AppKit

/// Renders a crisp 18×18pt monochrome macOS template icon for each Link/App runtime state.
/// - Pure OPL App mode uses OPL App's own trayTemplate.png (orbit + single-person core).
/// - OPL Link only renders two interlocking geometric links (open hollow center).
/// - App + Link active adds a crisp centered OPL workbench core with a clean knockout halo inside the links.
/// - Paused draws a clean 45-degree diagonal slash; connecting / attention add a distinct corner indicator.
public enum MenuBarIconRenderer {
    public static func render(mode: MenuBarVisualMode) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            draw(mode: mode, in: cg)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func draw(mode: MenuBarVisualMode, in cg: CGContext) {
        let center = CGPoint(x: 9, y: 9)
        let linkStrokeWidth: CGFloat = 1.45
        let paused = mode == .linkPaused || mode == .appActiveLinkPaused
        let linkAlpha: CGFloat = paused ? 0.58 : 1.0

        // 1. Interlocking geometric links (origin-consistent with AppIcon.png).
        cg.saveGState()
        NSColor.black.withAlphaComponent(linkAlpha).setStroke()
        for offset in [CGPoint(x: -1.85, y: -1.85), CGPoint(x: 1.85, y: 1.85)] {
            let link = NSBezierPath(
                roundedRect: NSRect(x: -3.7, y: -2.05, width: 7.4, height: 4.1),
                xRadius: 2.05,
                yRadius: 2.05
            )
            var transform = AffineTransform(rotationByDegrees: 42)
            transform.append(AffineTransform(translationByX: center.x + offset.x, byY: center.y + offset.y))
            link.transform(using: transform)
            link.lineWidth = linkStrokeWidth
            link.lineCapStyle = .round
            link.stroke()
        }
        cg.restoreGState()

        // 2. Central OPL workbench core when OPL App + OPL Link cooperate in single-icon mode.
        if mode.isAppCooperating {
            cg.saveGState()
            cg.setBlendMode(.clear)
            let halo = NSBezierPath(ovalIn: NSRect(x: center.x - 3.3, y: center.y - 3.3, width: 6.6, height: 6.6))
            halo.fill()
            cg.setBlendMode(.normal)
            NSColor.black.setFill()
            let core = NSBezierPath(ovalIn: NSRect(x: center.x - 2.25, y: center.y - 2.25, width: 4.5, height: 4.5))
            core.fill()
            cg.restoreGState()
        }

        // 3. Paused slash across the icon when remote access is turned off.
        if paused {
            cg.saveGState()
            let start = CGPoint(x: 3.1, y: 14.9)
            let end = CGPoint(x: 14.9, y: 3.1)
            cg.setBlendMode(.clear)
            let clearSlash = NSBezierPath()
            clearSlash.move(to: start)
            clearSlash.line(to: end)
            clearSlash.lineWidth = 2.8
            clearSlash.lineCapStyle = .round
            clearSlash.stroke()

            cg.setBlendMode(.normal)
            NSColor.black.setStroke()
            let slash = NSBezierPath()
            slash.move(to: start)
            slash.line(to: end)
            slash.lineWidth = 1.4
            slash.lineCapStyle = .round
            slash.stroke()
            cg.restoreGState()
        }

        // 4. Corner cue for connecting (hollow ring) or attention needed (solid dot).
        if mode == .linkConnecting || mode == .linkAttention {
            let dotCenter = CGPoint(x: 14.5, y: 3.8)
            cg.saveGState()
            cg.setBlendMode(.clear)
            NSBezierPath(ovalIn: NSRect(x: dotCenter.x - 2.7, y: dotCenter.y - 2.7, width: 5.4, height: 5.4)).fill()
            cg.setBlendMode(.normal)
            if mode == .linkConnecting {
                NSColor.black.setStroke()
                let ring = NSBezierPath(ovalIn: NSRect(x: dotCenter.x - 1.55, y: dotCenter.y - 1.55, width: 3.1, height: 3.1))
                ring.lineWidth = 1.15
                ring.stroke()
            } else {
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: dotCenter.x - 1.75, y: dotCenter.y - 1.75, width: 3.5, height: 3.5)).fill()
            }
            cg.restoreGState()
        }
    }
}
#endif
