import Foundation
import JevMac

enum Recordings {
    static let folder = URL.applicationSupportDirectory.appending(path: "SpaceWalk/Recordings", directoryHint: .isDirectory)

    static func list() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter {
                let info = try $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return $0.lastPathComponent.hasSuffix(".workflow.jsonl") && info.isRegularFile == true && info.isSymbolicLink != true
            }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func save(_ steps: [WorkflowStep]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = ISO8601DateFormatter().string(from: Date()) + "-" + UUID().uuidString + ".workflow.jsonl"
        let file = folder.appending(path: name)
        let encoder = JSONEncoder()
        var data = Data()
        for step in steps {
            data.append(try encoder.encode(step))
            data.append(10)
        }
        let temporary = folder.appending(path: "." + name + ".tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    static func report(_ args: Args) throws {
        let export = args.flag("export")
        var count = 0, matched = 0
        let files = try list()
        for file in files {
            for line in try Data(contentsOf: file).split(separator: 10) {
                let step = try JSONDecoder().decode(WorkflowStep.self, from: Data(line))
                count += 1
                if step.candidateID != nil { matched += 1 }
                if export {
                    var data = try JSONEncoder().encode(step.input)
                    data.append(10)
                    try FileHandle.standardOutput.write(contentsOf: data)
                }
            }
        }
        if !export { print("\(files.count) recordings, \(count) steps, \(matched) matched, \(count - matched) gaps") }
    }
}
