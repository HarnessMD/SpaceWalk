import CoreML
import Foundation
import JevCore
import Synchronization

/// The two encoders share a tokenizer. Screen changes warm one batch cache off the decision path.
final class ClickPicker: @unchecked Sendable {
    private struct Meta: Decodable {
        let query_prefix, element_prefix: String
        let max_len: Int
        let null: [Float]
    }
    private let meta: Meta
    private let tokenizer: PickerTokenizer
    private let query, passage: MLModel
    private let cache = Mutex<([String], [[Float]])>(([], []))
    private let warm = Mutex<Task<Void, Never>?>(nil)
    private let lock = NSLock()

    init(folder: URL, options: MLModelConfiguration) throws {
        meta = try JSONDecoder().decode(Meta.self, from: Data(contentsOf: folder.appendingPathComponent("meta.json")))
        tokenizer = try PickerTokenizer(contentsOf: folder.appendingPathComponent("tokenizer/tokenizer.json"))
        func load(_ name: String) throws -> MLModel {
            let url = try MLModel.compileModel(at: folder.appendingPathComponent(name + ".mlpackage"))
            defer { try? FileManager.default.removeItem(at: url) }
            return try MLModel(contentsOf: url, configuration: options)
        }
        query = try load("ClickQuery")
        passage = try load("ClickElements")
    }

    private func embed(_ lines: [String], model: MLModel, batch: Int) throws -> [[Float]] {
        let width = meta.max_len
        guard width > 1, !meta.null.isEmpty else { return [] }
        var result = [[Float]]()
        for start in stride(from: 0, to: lines.count, by: batch) {
            try Task.checkCancellation()
            let shape = [NSNumber(value: batch), NSNumber(value: width)]
            let ids = try MLMultiArray(shape: shape, dataType: .int32)
            let mask = try MLMultiArray(shape: shape, dataType: .int32)
            let count = min(batch, lines.count - start)
            for row in 0..<batch {
                let tokens = tokenizer.encode(row < count ? lines[start + row] : "", length: width)
                for i in 0..<width {
                    ids[row * width + i] = NSNumber(value: tokens.ids[i])
                    mask[row * width + i] = NSNumber(value: tokens.mask[i])
                }
            }
            let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": MLFeatureValue(multiArray: ids),
                                                                      "attention_mask": MLFeatureValue(multiArray: mask)])
            let output = try lock.withLock { try model.prediction(from: input) }
            guard let vector = output.featureValue(for: "embedding")?.multiArrayValue,
                  vector.count == batch * meta.null.count else { return [] }
            let values = CoreMLCommandPicker.floats(vector)
            for i in 0..<count { result.append(Array(values[(i * meta.null.count)..<((i + 1) * meta.null.count)])) }
        }
        return result
    }

    private func vectors(_ labels: [String]) throws -> [[Float]] {
        if let hit = cache.withLock({ $0.0 == labels ? $0.1 : nil }) { return hit }
        let rows = try embed(labels.map { meta.element_prefix + $0 }, model: passage, batch: 32)
        if rows.count == labels.count { cache.withLock { $0 = (labels, rows) } }
        return rows
    }

    // Element exposes a separate value only for controls with a checked state.
    private static func passageLabel(_ element: Element) -> String {
        let label = ModelScreen.label(element)
        guard let checked = element.checked else { return label }
        return label + (checked ? " = checked" : " = unchecked")
    }

    func prepare(_ elements: [Element]) {
        warm.withLock { task in
            task?.cancel()
            task = Task.detached(priority: .utility) { [weak self] in
                _ = try? self?.vectors(elements.map(Self.passageLabel))
            }
        }
    }

    func best(_ request: String, _ elements: [Element]) throws -> String? {
        guard !elements.isEmpty, let q = try embed([meta.query_prefix + request], model: query, batch: 1).first else { return nil }
        func score(_ vector: [Float]) -> Float { zip(q, vector).reduce(0) { $0 + $1.0 * $1.1 } }
        var highest = score(meta.null)
        var id: String?
        for (element, vector) in zip(elements, try vectors(elements.map(Self.passageLabel))) {
            let value = score(vector)
            if value > highest { highest = value; id = element.id }
            else if value == highest { id = nil }
        }
        return id
    }
}
