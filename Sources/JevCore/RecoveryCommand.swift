import Foundation

/// Whole phrases only. Never interpret a quoted suffix of a typing or search request.
public enum RecoveryCommand: Equatable, Sendable {
    case more, showAgain, retry, carryOn
    case undo(Int), redo, back, close, explain, stop

    var dryRunLabel: String {
        switch self {
        case .more: "Repeat the last scroll or volume change"
        case .showAgain: "Show the last answer"
        case .retry: "Retry the last failed request"
        case .carryOn: "Continue the stopped request"
        case .undo(let n): "Undo \(n) step\(n == 1 ? "" : "s")"
        case .redo: "Redo"
        case .back: "Go back"
        case .close: "Close the last item I opened"
        case .explain: "Describe the last action"
        case .stop: "Stop"
        }
    }

    public static func parse(_ raw: String) -> Self? {
        guard raw.count <= 120 else { return nil }
        let normalized = Transcript.normalize(raw.replacingOccurrences(of: "’", with: "'"), maxChars: 240)
        var words = normalized.split(separator: " ").map(String.init)
        while let first = words.first, ["please", "hey", "okay", "ok", "spacewalk", "just"].contains(first) { words.removeFirst() }
        if words.starts(with: ["space", "walk"]) { words.removeFirst(2) }
        for prefix in [["can", "you"], ["could", "you"], ["would", "you"]] where words.starts(with: prefix) {
            words.removeFirst(2)
        }
        if words.first == "please" { words.removeFirst() }
        if words.last == "please" { words.removeLast() }
        switch words.joined(separator: " ") {
        case "more", "a bit more", "a little more", "some more", "thoda aur", "aur", "aur karo": return .more
        case "show that again", "show it again", "show me that again", "say that again",
             "phir se dikhao", "dobara dikhao", "wapas dikhao": return .showAgain
        case "try again", "try that again", "retry", "give it another try", "phir se try karo",
             "dobara try karo", "phir se koshish karo": return .retry
        case "carry on", "continue", "keep going", "go on", "continue that", "aage badho",
             "jaari rakho", "continue karo": return .carryOn
        case "undo", "un do", "undo that", "undo it", "undo this", "undo last", "undo the last action",
             "take that back", "put it back", "put that back", "no not that", "no not this", "that's wrong",
             "thats wrong", "that is wrong", "reverse that", "undo karo", "undo kar do", "galat ho gaya": return .undo(1)
        case "redo", "re do", "redo that", "redo it", "redo karo": return .redo
        case "go back", "back", "go previous", "go to previous page", "back please", "go one step back",
             "back jao", "wapas jao", "peeche jao": return .back
        case "close", "close that", "close this", "close it", "band karo": return .close
        case "what did you just do", "what did you do", "what you did", "what was the last action": return .explain
        case "never mind", "nevermind", "stop", "stop now", "stop that": return .stop
        default: break
        }
        guard words.first == "undo" else { return nil }
        words.removeFirst()
        if words.first == "the" { words.removeFirst() }
        if words.first == "last" { words.removeFirst() }
        if let last = words.last, ["steps", "actions", "things", "times"].contains(last) { words.removeLast() }
        let numbers = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        guard words.count == 1, let count = Int(words[0]) ?? numbers.firstIndex(of: words[0]), (1...50).contains(count) else { return nil }
        return .undo(count)
    }
}
