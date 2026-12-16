import Foundation
import Testing
@testable import JevCore

@Suite struct EnvTests {
    @Test func parsesKeyValueLines() {
        let text = """
        # comment
        TYPESAFE_API_KEY=abc123
        export OTHER="quoted value"
        SINGLE='x'
        TRAILING=value # a comment
        BAD LINE
        =nokey
        """
        let env = Env.parse(text)
        #expect(env["TYPESAFE_API_KEY"] == "abc123")
        #expect(env["OTHER"] == "quoted value")
        #expect(env["SINGLE"] == "x")
        #expect(env["TRAILING"] == "value")
        #expect(env.count == 4)
    }

    @Test func keepsHashInsideQuotedValue() {
        let env = Env.parse("K=\"a#b\"")
        #expect(env["K"] == "a#b")
    }

    /// A copy of the app outside the project keeps its files in Application Support. A `.env` above it belongs
    /// to something else: its keys and endpoint must not be used (#83).
    @Test func aConfinedSearchIgnoresTheParentsDotEnv() throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appending(path: "env-\(UUID().uuidString)"), home = parent.appending(path: "SpaceWalk")
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        try "JEV_ENDPOINT=gateway".write(to: parent.appending(path: ".env"), atomically: true, encoding: .utf8)
        func found(only: URL?) -> [String] {
            Env.candidates(startingAt: home, maxDepth: 6, only: only).filter { files.fileExists(atPath: $0.path) }.map { $0.resolvingSymlinksInPath().path }
        }
        #expect(found(only: nil).contains(parent.appending(path: ".env").resolvingSymlinksInPath().path), "the search from a terminal goes up")
        #expect(found(only: home) == [])
        #expect(Env.candidates(startingAt: parent, maxDepth: 6, only: home) == [home.appending(path: ".env")], "wherever a later load starts")
    }
}
