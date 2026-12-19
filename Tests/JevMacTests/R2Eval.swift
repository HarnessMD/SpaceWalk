import Foundation
import JevCore
import JevMac
import Testing

/// Optional offline sweep. Input is a synthetic, tab-separated speaking category and phrase.
/// Report counts only. The first two columns are slice size and former accepts.
@Test func evaluateR2() throws {
    guard let path = ProcessInfo.processInfo.environment["SPACEWALK_SPEECH_EVAL"] else { return }
    let model = try CoreMLCommandPicker(config: .resolve())
    let thresholds = [0.5, 0.8, 0.9, 0.95, 0.99, 0.999, 0.9999, 0.99999]
    var stats = [String: [Int]]()
    for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
        let fields = line.split(separator: "\t", maxSplits: 1)
        guard fields.count == 2 else { continue }
        let kind = String(fields[0]), words = String(fields[1])
        var row = stats[kind] ?? Array(repeating: 0, count: 3 + thresholds.count)
        row[0] += 1
        if SpokenCommand.request(in: words) != nil { row[1] += 1 }
        else if SpokenCommand.addressed(words).named { row[2] += 1 }
        else {
            let pick = try model.pick(words)
            if pick.routeHead != .some(.none), pick.bestId != "none", pick.noneProbability < pick.confidence {
                for (i, threshold) in thresholds.enumerated() where pick.confidence >= threshold { row[i + 3] += 1 }
            }
        }
        stats[kind] = row
    }
    print("EVAL", thresholds, stats)
}
