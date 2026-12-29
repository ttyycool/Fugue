import Foundation

struct TerminalSmoothScroll {
    private(set) var fraction: CGFloat = 0
    mutating func reset() { fraction = 0 }
    mutating func advance(offset: UInt64, maximum: UInt64, delta: CGFloat) -> UInt64 {
        guard delta.isFinite else { return offset }
        let target = min(CGFloat(maximum), max(0, CGFloat(offset) + fraction + delta))
        let nearest = target.rounded()
        let resolved = abs(target - nearest) < 0.000001 ? nearest : target
        let row = floor(resolved)
        fraction = resolved - row
        return UInt64(row)
    }
}
