import SwiftUI

/// The cowcat.ai mark: a compact cat head with pointed ears and bright eyes.
/// It is drawn in a 16 x 16 box so the app bar and exported icon share one
/// recognizable silhouette at every size.
struct CowcatAIMark: View {
    var size: CGFloat = 15
    var tint: Color = AppTheme.accent

    var body: some View {
        Canvas { context, canvas in
            let unit = min(canvas.width, canvas.height) / 16
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * unit, y: y * unit)
            }

            var ears = Path()
            ears.move(to: point(2.8, 6.5))
            ears.addLine(to: point(3.8, 1.8))
            ears.addLine(to: point(7.0, 4.8))
            ears.closeSubpath()
            ears.move(to: point(9.0, 4.8))
            ears.addLine(to: point(12.2, 1.8))
            ears.addLine(to: point(13.2, 6.5))
            ears.closeSubpath()
            context.fill(ears, with: .color(tint))

            let head = Path(roundedRect: CGRect(x: 2.2 * unit, y: 4.0 * unit,
                                                width: 11.6 * unit, height: 10.0 * unit),
                            cornerRadius: 3.5 * unit)
            context.fill(head, with: .color(tint))

            for x in [5.6, 10.4] as [CGFloat] {
                let eye = Path(ellipseIn: CGRect(x: (x - 0.65) * unit, y: 7.0 * unit,
                                                 width: 1.3 * unit, height: 1.6 * unit))
                context.fill(eye, with: .color(AppTheme.canvas))
            }

            var nose = Path()
            nose.move(to: point(7.0, 10.1))
            nose.addLine(to: point(9.0, 10.1))
            nose.addLine(to: point(8.0, 11.2))
            nose.closeSubpath()
            context.fill(nose, with: .color(AppTheme.canvas))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
