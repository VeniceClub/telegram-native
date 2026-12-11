import Foundation

struct WorkWebRecovery {
    private static let delays: [Duration] = [.seconds(1), .seconds(5), .seconds(15)]
    private var attempts = 0
    private var loadedSince: ContinuousClock.Instant?

    var nextDelay: Duration? {
        Self.delays.indices.contains(attempts) ? Self.delays[attempts] : nil
    }

    mutating func pageDidLoad(at now: ContinuousClock.Instant) {
        if loadedSince == nil { loadedSince = now }
    }

    mutating func processDidStop(at now: ContinuousClock.Instant) {
        if let loadedSince, now - loadedSince >= .seconds(60) { attempts = 0 }
        loadedSince = nil
    }

    mutating func didRetry() {
        attempts += 1
    }
}
