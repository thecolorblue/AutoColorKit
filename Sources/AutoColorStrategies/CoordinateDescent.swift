import AutoColorCore
import Foundation

/// Deterministic bounded coordinate descent with two ±step probes per coordinate (G.6).
package struct CoordinateDescent: Sendable {
    package struct Result: Sendable {
        package var point: [Double]
        package var loss: Double
        package var evaluations: Int
        package var acceptedLosses: [Double]
    }

    package var steps: [Double]
    package var lower: [Double]
    package var upper: [Double]
    package var budget: Int
    package var minimumSweeps = 3
    package var earlyStopping = true
    package var fixedSweeps: Int?

    package init(steps: [Double], lower: [Double], upper: [Double], budget: Int) {
        self.steps = steps
        self.lower = lower
        self.upper = upper
        self.budget = budget
    }

    /// Minimizes `objective` from `start`. Non-finite losses are treated as +∞.
    package func minimize(start: [Double], objective: ([Double]) -> Double) -> Result {
        let n = start.count
        func eval(_ x: [Double]) -> Double {
            let v = objective(x)
            return v.isFinite ? v : .infinity
        }
        var x = start.indices.map { Double(Float(min(max(start[$0], lower[$0]), upper[$0]))) }
        var loss = eval(x)
        var count = 1
        var step = steps
        var accepted = [Double]()
        var sweeps = 0
        outer: while true {
            if let f = fixedSweeps, sweeps >= f { break }
            let sweepStart = loss
            for i in 0..<n {
                if fixedSweeps == nil && count + 2 > budget { break outer }
                var minus = x, plus = x
                minus[i] = Double(Float(min(max(x[i] - step[i], lower[i]), upper[i])))
                plus[i] = Double(Float(min(max(x[i] + step[i], lower[i]), upper[i])))
                let lm = eval(minus), lp = eval(plus)
                count += 2
                let im = lm < loss - 1e-4, ip = lp < loss - 1e-4
                if im && ip {
                    if lp < lm { x = plus; loss = lp } else { x = minus; loss = lm }
                } else if im {
                    x = minus; loss = lm
                } else if ip {
                    x = plus; loss = lp
                }
                if im || ip { accepted.append(loss) }
            }
            sweeps += 1
            let improved = sweepStart - loss > 1e-4
            if !improved { step = step.map { $0 * 0.5 } }
            if fixedSweeps == nil && earlyStopping && sweeps >= minimumSweeps {
                if !improved { break }
                if zip(step, steps).allSatisfy({ $0 / $1 < 0.05 }) { break }
            }
        }
        return Result(point: x, loss: loss, evaluations: count, acceptedLosses: accepted)
    }
}
