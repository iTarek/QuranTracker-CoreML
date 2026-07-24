import Foundation

/// Converts the recognizer's cumulative hypothesis into incremental matcher
/// input. A streaming hypothesis grows *and* may rewrite its recent ending;
/// this diffs each result against the previous one and expresses the change
/// as (backtrack, appended text, per-scalar timestamps).
struct HypothesisTracker {
    private var scalars: [Unicode.Scalar] = []

    /// Current hypothesis length. An empty hypothesis cannot prove a pause.
    var scalarCount: Int { scalars.count }

    struct Delta {
        let backtrack: Int
        let appended: String
        let timestamps: [Double]
        var isEmpty: Bool { backtrack == 0 && appended.isEmpty }
    }

    mutating func update(text: String, tokens: [String], timestamps: [Double]) -> Delta {
        let new = Array(text.unicodeScalars)

        // Expand per-token timestamps to per-scalar (a token may span
        // several scalars). Pad with NaN if the counts ever disagree.
        var scalarTimes: [Double] = []
        scalarTimes.reserveCapacity(new.count)
        for (index, token) in tokens.enumerated() {
            let time = index < timestamps.count ? timestamps[index] : .nan
            scalarTimes.append(contentsOf: repeatElement(time, count: token.unicodeScalars.count))
        }
        if scalarTimes.count < new.count {
            scalarTimes.append(contentsOf: repeatElement(.nan, count: new.count - scalarTimes.count))
        }

        var common = 0
        while common < scalars.count, common < new.count, scalars[common] == new[common] {
            common += 1
        }
        let backtrack = scalars.count - common
        let appendedScalars = Array(new[common...])
        let delta = Delta(backtrack: backtrack,
                          appended: String(String.UnicodeScalarView(appendedScalars)),
                          timestamps: Array(scalarTimes[common...].prefix(appendedScalars.count)))
        scalars = new
        return delta
    }

    mutating func reset() {
        scalars.removeAll(keepingCapacity: true)
    }

}
