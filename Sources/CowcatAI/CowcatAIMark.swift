import SwiftUI

/// Tuxedo cat palette shared by the app icon, the app-bar mark, and the
/// thinking-effort cat: black fur, white markings, green eyes.
enum TuxedoCat {
    /// Near-black fur — a shade above the chrome canvas so the body reads as a
    /// cat shape rather than a hole; the white rim keeps it visible on dark
    /// bars and in light menu bars alike.
    static let fur = Color(red: 0.075, green: 0.075, blue: 0.082)
    /// The white bib/blaze/muzzle markings.
    static let marking = Color(red: 0.96, green: 0.96, blue: 0.94)
    /// White rim around the black silhouette.
    static let rim = Color.white.opacity(0.92)
    /// Green eyes.
    static let eye = Color(red: 0.35, green: 0.90, blue: 0.45)
    /// Slit pupil inside the green eye.
    static let pupil = Color(red: 0.02, green: 0.04, blue: 0.02)
}

/// The cowcat.ai mark: a compact tuxedo cat head with pointed ears, a white
/// blaze and muzzle, and green eyes. Drawn in a 16 x 16 box so the app bar and
/// exported icon share one recognizable silhouette at every size.
struct CowcatAIMark: View {
    var size: CGFloat = 15

    var body: some View {
        Canvas { context, canvas in
            let unit = min(canvas.width, canvas.height) / 16
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * unit, y: y * unit)
            }

            // Ears: black with a white rim so the silhouette stays visible on
            // the near-black chrome.
            var ears = Path()
            ears.move(to: point(2.6, 6.6))
            ears.addLine(to: point(3.6, 1.7))
            ears.addLine(to: point(7.1, 4.8))
            ears.closeSubpath()
            ears.move(to: point(8.9, 4.8))
            ears.addLine(to: point(12.4, 1.7))
            ears.addLine(to: point(13.4, 6.6))
            ears.closeSubpath()
            context.fill(ears, with: .color(TuxedoCat.fur))
            context.stroke(ears, with: .color(TuxedoCat.rim),
                           style: StrokeStyle(lineWidth: 0.55 * unit, lineJoin: .round))

            let head = Path(roundedRect: CGRect(x: 2.0 * unit, y: 4.0 * unit,
                                                width: 12.0 * unit, height: 10.0 * unit),
                            cornerRadius: 3.6 * unit)
            context.fill(head, with: .color(TuxedoCat.fur))
            context.stroke(head, with: .color(TuxedoCat.rim),
                           style: StrokeStyle(lineWidth: 0.7 * unit))

            // White tuxedo markings, clipped to the head: muzzle/chin and the
            // blaze running down from the forehead.
            context.drawLayer { layer in
                layer.clip(to: head)
                let muzzle = Path(ellipseIn: CGRect(x: 4.8 * unit, y: 8.9 * unit,
                                                    width: 6.4 * unit, height: 4.6 * unit))
                layer.fill(muzzle, with: .color(TuxedoCat.marking))
                var blaze = Path()
                blaze.move(to: point(8.0, 4.4))
                blaze.addQuadCurve(to: point(9.35, 8.2), control: point(8.7, 6.0))
                blaze.addLine(to: point(6.65, 8.2))
                blaze.addQuadCurve(to: point(8.0, 4.4), control: point(7.3, 6.0))
                blaze.closeSubpath()
                layer.fill(blaze, with: .color(TuxedoCat.marking))
            }

            // Green eyes with a dark slit pupil.
            for x in [5.55, 10.45] as [CGFloat] {
                let eye = Path(ellipseIn: CGRect(x: (x - 0.78) * unit, y: 6.8 * unit,
                                                 width: 1.56 * unit, height: 1.86 * unit))
                context.fill(eye, with: .color(TuxedoCat.eye))
                let pupil = Path(ellipseIn: CGRect(x: (x - 0.26) * unit, y: 7.25 * unit,
                                                   width: 0.52 * unit, height: 1.1 * unit))
                context.fill(pupil, with: .color(TuxedoCat.pupil))
            }

            // Nose on the white muzzle.
            var nose = Path()
            nose.move(to: point(7.25, 10.6))
            nose.addLine(to: point(8.75, 10.6))
            nose.addLine(to: point(8.0, 11.6))
            nose.closeSubpath()
            context.fill(nose, with: .color(TuxedoCat.fur))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
