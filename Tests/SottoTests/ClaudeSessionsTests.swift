import Foundation
import Testing
@testable import Sotto

@Suite("Claude Code sessions")
@MainActor
struct ClaudeSessionsTests {
    @Test func listsTranscriptsNewestFirstWithTitleAndProject() throws {
        let root = try Self.root()
        let old = try Self.transcript(root, project: "-Users-me-api", id: "old", lines: [
            #"{"type":"user","message":{"role":"user","content":"add pagination"},"cwd":"/Users/me/api"}"#,
        ], modified: Date(timeIntervalSinceNow: -7200))
        let new = try Self.transcript(root, project: "-Users-me-web", id: "new", lines: [
            #"{"type":"ai-title","aiTitle":"Weekly dashboard view","sessionId":"new"}"#,
            #"{"type":"user","message":{"role":"user","content":"hi"},"cwd":"/Users/me/web"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"torn"#,
        ], modified: Date())
        // A subagent transcript in a subfolder is not a session anyone types into.
        try Self.transcript(root.appending(path: "-Users-me-web"), project: "new", id: "agent-1", lines: [], modified: Date())

        let sessions = ClaudeSessions.discover(root: root)

        #expect(sessions.map { canon($0.path) } == [canon(new), canon(old)])
        #expect(sessions[0].title == "Weekly dashboard view")
        #expect(sessions[0].project == "web")
        #expect(sessions[1].title == "add pagination")  // no title yet: the first prompt stands in
        #expect(sessions[1].project == "api")
    }

    @Test func aMissingRootMeansNoSessions() {
        #expect(ClaudeSessions.discover(root: URL(fileURLWithPath: "/nonexistent-\(UUID())")).isEmpty)
    }

    @Test func agesReadNaturally() {
        let now = Date()
        #expect(ClaudeSessions.age(of: now, now: now) == "active now")
        #expect(ClaudeSessions.age(of: now.addingTimeInterval(-300), now: now) == "5 min ago")
        #expect(ClaudeSessions.age(of: now.addingTimeInterval(-7200), now: now) == "2 h ago")
    }

    @Test func latestFollowsTheMostRecentSessionAndNoneSendsNoPath() async throws {
        let root = try Self.root()
        let older = try Self.transcript(root, project: "p", id: "a", lines: [], modified: Date(timeIntervalSinceNow: -60))
        let model = DSPyLabModel(runner: RecordingRunner(), sessionsRoot: root)
        model.prompt = "fix it"
        await model.refreshSessions()

        #expect(model.sessionChoice == .latest)
        #expect(canon(model.makeRequest().sessionPath) == canon(older))

        let newer = try Self.transcript(root, project: "p", id: "b", lines: [], modified: Date())
        await model.refreshSessions()
        #expect(canon(model.makeRequest().sessionPath) == canon(newer))

        model.sessionChoice = .pinned(older)
        #expect(model.makeRequest().sessionPath == older.path)

        model.sessionChoice = .none
        #expect(model.makeRequest().sessionPath == nil)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(model.makeRequest())) as? [String: String]
        #expect(json?.keys.sorted() == ["model", "prompt", "target"])
    }

    @Test func aRunReadsTheSessionThatIsLatestWhenOptimizeIsPressed() async throws {
        let root = try Self.root()
        let runner = RecordingRunner()
        let model = DSPyLabModel(runner: runner, sessionsRoot: root)
        model.prompt = "fix it"
        // Never polled: the run itself must find the session.
        let session = try Self.transcript(root, project: "p", id: "s", lines: [], modified: Date())

        model.run()
        for _ in 0 ..< 200 where model.isRunning { try? await Task.sleep(for: .milliseconds(10)) }

        let request = try #require(runner.requests.first)
        #expect(canon(request.sessionPath) == canon(session))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: String]
        #expect(canon(json?["session_path"]) == canon(session))
        #expect(model.status?.contains("read 4 recent turns + a brief of 30 earlier") == true)
    }

    @Test func summaryLeavesContextOutWhenNoSessionWasRead() throws {
        let result = try JSONDecoder().decode(DSPyLabResult.self, from: Data(
            #"{"ok":true,"optimized_prompt":"x","seconds":5,"context":null}"#.utf8
        ))
        #expect(DSPyLabModel.summary(result) == "Optimized in 5 s.")
    }

    // MARK: Helpers

    /// The temp folder is reachable as /var and /private/var; compare the file, not the spelling.
    private func canon(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
    private func canon(_ path: String?) -> String? { path.map { canon(URL(fileURLWithPath: $0)) } }

    private static func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "sotto-sessions-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private static func transcript(_ root: URL, project: String, id: String, lines: [String], modified: Date) throws -> URL {
        let dir = root.appending(path: project)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "\(id).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }
}

private final class RecordingRunner: DSPyLabRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [DSPyLabRequest] = []

    var requests: [DSPyLabRequest] { lock.withLock { recorded } }

    func run(_ request: DSPyLabRequest, onProgress: @escaping @Sendable (String) -> Void) async throws -> DSPyLabResult {
        lock.withLock { recorded.append(request) }
        return try JSONDecoder().decode(DSPyLabResult.self, from: Data("""
        {"ok":true,"optimized_prompt":"<task>Fix it.</task><done_when>green</done_when>","seconds":7,
         "context":{"recent_turns":4,"summarized_turns":30,"newly_summarized":2}}
        """.utf8))
    }
}
