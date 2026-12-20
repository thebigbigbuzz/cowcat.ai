import AppKit

/// Renders the cowcat.ai app icon: a tuxedo cat — black fur, white blaze and
/// muzzle, green eyes — on a light neutral rounded tile.
enum IconExport {
    static func export(to path: String, size: CGFloat = 1024) -> Bool {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let s = rect.width
            let k = s / 1024.0
            func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
                NSPoint(x: x * k, y: y * k)
            }
            let furTop = NSColor(calibratedRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)
            let furBottom = NSColor(calibratedRed: 0.045, green: 0.045, blue: 0.05, alpha: 1)
            let white = NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.94, alpha: 1)
            let green = NSColor(calibratedRed: 0.35, green: 0.90, blue: 0.45, alpha: 1)
            let pupil = NSColor(calibratedRed: 0.02, green: 0.04, blue: 0.02, alpha: 1)

            NSGraphicsContext.saveGraphicsState()
            let tile = NSBezierPath(roundedRect: rect, xRadius: 230 * k, yRadius: 230 * k)
            tile.addClip()
            NSGradient(
                starting: NSColor(calibratedRed: 0.965, green: 0.96, blue: 0.945, alpha: 1),
                ending: NSColor(calibratedRed: 0.76, green: 0.76, blue: 0.75, alpha: 1))?
                .draw(in: rect, angle: -90)

            // Subtle green glow behind the cat echoes the eyes.
            if let ctx = NSGraphicsContext.current?.cgContext {
                let colors = [green.withAlphaComponent(0.16).cgColor,
                              green.withAlphaComponent(0.05).cgColor,
                              green.withAlphaComponent(0).cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                             colors: colors, locations: [0, 0.45, 1]) {
                    ctx.drawRadialGradient(gradient, startCenter: P(512, 520), startRadius: 0,
                                           endCenter: P(512, 520), endRadius: 440 * k,
                                           options: [])
                }
            }

            // Ears sit behind the head, giving a clear silhouette at small sizes.
            let leftEar = NSBezierPath()
            leftEar.move(to: P(250, 650))
            leftEar.line(to: P(305, 845))
            leftEar.line(to: P(470, 690))
            leftEar.close()
            let rightEar = NSBezierPath()
            rightEar.move(to: P(554, 690))
            rightEar.line(to: P(719, 845))
            rightEar.line(to: P(774, 650))
            rightEar.close()
            let head = NSBezierPath(roundedRect: NSRect(x: 220 * k, y: 245 * k,
                                                        width: 584 * k, height: 500 * k),
                                    xRadius: 150 * k, yRadius: 150 * k)
            let furShapes = [leftEar, rightEar, head]

            // Soft shadow under the black silhouette, then the fur gradient.
            // Each shape is filled separately: ear and head subpaths wind in
            // opposite directions, so a combined non-zero fill would cancel
            // out wherever they overlap.
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: -18 * k),
                              blur: 46 * k,
                              color: NSColor.black.withAlphaComponent(0.22).cgColor)
                furBottom.setFill()
                for shape in furShapes { shape.fill() }
                ctx.restoreGState()
            }
            for shape in furShapes {
                NSGraphicsContext.saveGraphicsState()
                shape.addClip()
                NSGradient(starting: furTop, ending: furBottom)?
                    .draw(in: rect, angle: -90)
                NSGraphicsContext.restoreGraphicsState()
            }

            // Tuxedo markings clipped to the head: white muzzle/chin and the
            // blaze rising between the eyes to a point on the forehead.
            NSGraphicsContext.saveGraphicsState()
            head.addClip()
            white.setFill()
            NSBezierPath(ovalIn: NSRect(x: 302 * k, y: 196 * k,
                                        width: 420 * k, height: 292 * k)).fill()
            let blaze = NSBezierPath()
            blaze.move(to: P(512, 716))
            blaze.curve(to: P(584, 462), controlPoint1: P(524, 650), controlPoint2: P(560, 540))
            blaze.line(to: P(440, 462))
            blaze.curve(to: P(512, 716), controlPoint1: P(464, 540), controlPoint2: P(500, 650))
            blaze.close()
            blaze.fill()
            NSGraphicsContext.restoreGraphicsState()

            // Green eyes with dark slit pupils and a small catchlight.
            for cx in [385, 639] as [CGFloat] {
                green.setFill()
                NSBezierPath(ovalIn: NSRect(x: (cx - 58) * k, y: 482 * k,
                                            width: 116 * k, height: 148 * k)).fill()
                pupil.setFill()
                NSBezierPath(ovalIn: NSRect(x: (cx - 17) * k, y: 496 * k,
                                            width: 34 * k, height: 106 * k)).fill()
                white.setFill()
                NSBezierPath(ovalIn: NSRect(x: (cx - 38) * k, y: 584 * k,
                                            width: 18 * k, height: 18 * k)).fill()
            }

            // Nose on the white muzzle.
            pupil.setFill()
            let nose = NSBezierPath()
            nose.move(to: P(462, 440))
            nose.line(to: P(562, 440))
            nose.line(to: P(512, 380))
            nose.close()
            nose.fill()

            // Mid-grey whiskers that read on the white muzzle, the black
            // cheeks, and the light tile.
            NSColor(calibratedWhite: 0.42, alpha: 0.62).setStroke()
            for (y, delta) in [(360.0, 45.0), (405.0, 0.0), (450.0, -45.0)] as [(CGFloat, CGFloat)] {
                let left = NSBezierPath()
                left.lineWidth = 14 * k
                left.lineCapStyle = .round
                left.move(to: P(414, y))
                left.line(to: P(158, y + delta))
                left.stroke()
                let right = NSBezierPath()
                right.lineWidth = 14 * k
                right.lineCapStyle = .round
                right.move(to: P(610, y))
                right.line(to: P(866, y + delta))
                right.stroke()
            }

            NSGraphicsContext.restoreGraphicsState()
            NSColor.black.withAlphaComponent(0.08).setStroke()
            let edge = NSBezierPath(roundedRect: NSRect(x: 2 * k, y: 2 * k,
                                                        width: s - 4 * k, height: s - 4 * k),
                                    xRadius: 228 * k, yRadius: 228 * k)
            edge.lineWidth = 2 * k
            edge.stroke()
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            return true
        } catch {
            return false
        }
    }
}
