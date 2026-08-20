import Foundation

func compactTokenCount(_ count: Int) -> String {
    let value = max(0, count)
    if value >= 1_000_000 {
        return String(format: "%.1fM", Double(value) / 1_000_000)
    }
    if value >= 1_000 {
        return String(format: "%.1fK", Double(value) / 1_000)
    }
    return String(value)
}

func remainingQuotaPercent(_ usedPercent: Double?) -> Double? {
    guard let usedPercent else { return nil }
    return 100 - max(0, min(100, usedPercent))
}
