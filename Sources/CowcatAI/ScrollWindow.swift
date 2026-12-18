import Foundation

/// Pure scroll math shared by the renderer and the pre-release tests.
struct ScrollWindow {
    let contentHeight: Int
    let viewportHeight: Int

    var maxOffset: Int { max(0, contentHeight - max(1, viewportHeight)) }

    func clampedOffset(_ offset: Int) -> Int {
        min(max(0, offset), maxOffset)
    }

    func fraction(offset: Int) -> Double {
        guard maxOffset > 0 else { return 0 }
        return Double(clampedOffset(offset)) / Double(maxOffset)
    }

    func offset(fraction: Double) -> Int {
        Int((min(1, max(0, fraction)) * Double(maxOffset)).rounded())
    }
}
