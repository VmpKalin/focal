import Foundation

/// Step timings for `focal://bench`. Off unless a benchmark is running, so it costs nothing normally.
enum Perf {
    static var enabled = false
    private static var samples: [String: [Double]] = [:]

    @discardableResult
    static func time<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        // Main thread only: background collection would race on `samples`.
        guard enabled, Thread.isMainThread else { return try body() }
        let start = CFAbsoluteTimeGetCurrent()
        defer { samples[name, default: []].append((CFAbsoluteTimeGetCurrent() - start) * 1000) }
        return try body()
    }

    static func reset() { samples = [:] }

    /// Median and worst time per step, in milliseconds.
    static func report() -> [String: [String: Double]] {
        samples.mapValues { v in
            let s = v.sorted()
            var r = ["median": (s[s.count / 2] * 10).rounded() / 10, "max": ((s.last ?? 0) * 10).rounded() / 10, "calls": Double(v.count)]
            for (i, x) in v.prefix(20).enumerated() { r[String(format: "#%02d", i + 1)] = (x * 10).rounded() / 10 }
            return r
        }
    }
}
