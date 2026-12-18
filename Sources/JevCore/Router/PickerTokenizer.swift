import Foundation

/// The command picker's tokenizer: a SentencePiece Unigram model read from a Hugging Face `tokenizer.json`
/// (the multilingual E5 / XLM-R one), written here so the build needs no package.
///
/// It does what that file asks for an XLM-R tokenizer: NFKC, runs of spaces made one, "▁" for each space and one
/// in front, a split before each "▁", the best-scoring split of each word into pieces (Viterbi), unknown characters
/// as one `<unk>`, then `<s> … </s>`, cut to the model's fixed length and padded.
public struct PickerTokenizer: Sendable {
    /// One encoded request, at the model's fixed length.
    public struct Encoding: Sendable, Equatable {
        public var ids: [Int32]
        public var mask: [Int32]
        /// Where each token stands in `text`, in Unicode scalars; empty for `<s>`, `</s>` and padding.
        public var offsets: [Range<Int>]
        /// The request as the model read it (NFKC, single spaces), for cutting slot words out by `offsets`.
        public var text: String
    }

    private let pieces: [String: Int32]
    private let scores: [Float]
    private let maxPieceScalars: Int
    private let unkId: Int32, unkScore: Float
    public let bosId: Int32, eosId: Int32, padId: Int32

    public enum LoadError: Error, CustomStringConvertible {
        case notUnigram, malformed(String)
        public var description: String {
            switch self {
            case .notUnigram: "The picker's tokenizer.json is not a Unigram model."
            case .malformed(let what): "The picker's tokenizer.json has no usable \(what)."
            }
        }
    }

    /// Reads `tokenizer.json`. About 17 MB for XLM-R: do it at launch, off the main thread.
    public init(contentsOf url: URL) throws {
        try self.init(json: try Data(contentsOf: url))
    }

    public init(json: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let model = root["model"] as? [String: Any] else { throw LoadError.malformed("model") }
        guard (model["type"] as? String) == "Unigram" else { throw LoadError.notUnigram }
        guard let vocab = model["vocab"] as? [[Any]], !vocab.isEmpty else { throw LoadError.malformed("vocab") }
        var pieces: [String: Int32] = [:]
        pieces.reserveCapacity(vocab.count)
        var scores: [Float] = []
        scores.reserveCapacity(vocab.count)
        var longest = 1, lowest = Float.greatestFiniteMagnitude
        for (i, entry) in vocab.enumerated() {
            guard entry.count == 2, let piece = entry[0] as? String, let score = (entry[1] as? NSNumber)?.floatValue else {
                throw LoadError.malformed("vocab entry \(i)")
            }
            if pieces[piece] == nil { pieces[piece] = Int32(i) }
            scores.append(score)
            longest = max(longest, piece.unicodeScalars.count)
            lowest = min(lowest, score)
        }
        func special(_ token: String, _ fallback: Int32) -> Int32 { pieces[token] ?? fallback }
        self.pieces = pieces
        self.scores = scores
        maxPieceScalars = longest
        unkId = Int32((model["unk_id"] as? NSNumber)?.intValue ?? Int(special("<unk>", 3)))
        // SentencePiece's penalty for an unknown character: below every real piece.
        unkScore = lowest - 10
        bosId = special("<s>", 0); padId = special("<pad>", 1); eosId = special("</s>", 2)
    }

    /// NFKC, single spaces, no spaces at the ends.
    public static func normalize(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        var out = "", space = false
        for s in nfkc.unicodeScalars {
            if s.properties.isWhitespace {
                space = !out.isEmpty
            } else {
                if space { out.unicodeScalars.append(" ") }
                space = false
                out.unicodeScalars.append(s)
            }
        }
        return out
    }

    /// The pieces' ids for `text` with their places, without `<s>` and `</s>`.
    public func pieces(_ text: String) -> (ids: [Int32], offsets: [Range<Int>], text: String) {
        let norm = Self.normalize(text)
        let scalars = Array(norm.unicodeScalars)
        var ids: [Int32] = [], offsets: [Range<Int>] = []
        // Words: each starts at a space (its "▁") or at the start. `start` is where its letters begin in `scalars`.
        var start = 0
        while start < scalars.count {
            var end = start
            while end < scalars.count, scalars[end] != " " { end += 1 }
            encodeWord(scalars[start..<end], at: start, into: &ids, &offsets)
            start = end + 1
        }
        return (ids, offsets, norm)
    }

    /// The best split of one word ("▁" + its letters) into pieces.
    private func encodeWord(_ letters: ArraySlice<Unicode.Scalar>, at origin: Int, into ids: inout [Int32], _ offsets: inout [Range<Int>]) {
        var word: [Unicode.Scalar] = ["\u{2581}"]
        word.append(contentsOf: letters)
        let n = word.count
        // best[i]: the best score of a split of word[0..<i]; from[i]: where its last piece starts, and that piece's id.
        var best = [Float](repeating: -.infinity, count: n + 1)
        var from = [(start: Int, id: Int32)](repeating: (0, -1), count: n + 1)
        best[0] = 0
        for i in 0..<n where best[i] > -.infinity {
            var matched = false
            var piece = String.UnicodeScalarView()
            for j in i..<min(n, i + maxPieceScalars) {
                piece.append(word[j])
                guard let id = pieces[String(piece)] else { continue }
                if j == i { matched = true }
                let s = best[i] + scores[Int(id)]
                if s > best[j + 1] { best[j + 1] = s; from[j + 1] = (i, id) }
            }
            // A character no piece starts with is one unknown token.
            if !matched {
                let s = best[i] + unkScore
                if s > best[i + 1] { best[i + 1] = s; from[i + 1] = (i, unkId) }
            }
        }
        var path: [(Int, Int, Int32)] = []
        var at = n
        while at > 0 { let f = from[at]; path.append((f.start, at, f.id)); at = f.start }
        path.reverse()
        // Unknown characters in a row are one `<unk>`, as the Hugging Face tokenizer fuses them.
        var fused: [(Int, Int, Int32)] = []
        for p in path {
            if p.2 == unkId, let last = fused.last, last.2 == unkId { fused[fused.count - 1].1 = p.1 } else { fused.append(p) }
        }
        for (a, b, id) in fused {
            ids.append(id)
            // Position 0 of `word` is the "▁" (the space before the word, or nothing for the first one).
            let lo = max(0, a - 1) + origin, hi = max(0, b - 1) + origin
            offsets.append(lo..<max(lo, hi))
        }
    }

    /// `<s>` + pieces + `</s>`, cut to `length` and padded.
    public func encode(_ text: String, length: Int, requestLength: Int? = nil, screen: String? = nil) -> Encoding {
        let (raw, places, norm) = pieces(text)
        let keep = max(0, min(raw.count, min(requestLength ?? length, length) - 2))
        var ids: [Int32] = [bosId], offsets: [Range<Int>] = [0..<0]
        ids += raw.prefix(keep); offsets += places.prefix(keep)
        ids.append(eosId); offsets.append(0..<0)
        if let screen, length >= ids.count + 2 {
            ids.append(eosId)
            ids += pieces(screen).0.prefix(length - ids.count - 1)
            ids.append(eosId)
            // Context tokens must never become slot values.
            offsets += Array(repeating: 0..<0, count: ids.count - offsets.count)
        }
        let used = ids.count
        while ids.count < length { ids.append(padId); offsets.append(0..<0) }
        let mask = (0..<length).map { Int32($0 < used ? 1 : 0) }
        return Encoding(ids: ids, mask: mask, offsets: offsets, text: norm)
    }
}
