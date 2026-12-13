import Foundation

/// Peak of one direction's measured rates during the last minute, by interval end time.
/// The reader resets both directions when it discards the counter baseline.
struct NetworkRatePeak {
    private var samples: [(time: TimeInterval, rate: Double)] = []

    mutating func record(_ rate: Double?, at uptime: TimeInterval) -> Double? {
        guard let rate, rate.isFinite, rate >= 0, uptime.isFinite else {
            self.samples.removeAll()
            return nil
        }
        // A newer equal or higher reading outlasts the older one, so only keep possible future peaks.
        self.samples.removeAll { uptime - $0.time >= 60 || $0.rate <= rate }
        self.samples.append((uptime, rate))
        return self.samples.first?.rate
    }
}
