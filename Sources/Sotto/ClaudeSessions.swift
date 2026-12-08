import Foundation

/// A Claude Code session on this Mac, found from its transcript file. Sotto only ever reads these
/// files: attaching a session to a DSPy Lab run adds nothing to the Claude Code conversation.
struct ClaudeSession: Identifiable, Equatable, Sendable {
    let path: URL
    let title: String
    let project: String
    let modified: Date

    var id: String { path.path }

    func label(now: Date = .now) -> String {
        "\(title) — \(project), \(ClaudeSessions.age(of: modified, now: now))"
    }
}

/// Which session a run reads. `latest` follows whichever transcript changed last, so with many
/// sessions open the one just typed into wins without picking it each time.
enum SessionChoice: Equatable, Sendable {
    case none
    case latest
    case pinned(URL)
}

enum ClaudeSessions {
    /// Transcripts live at `~/.claude/projects/<project-slug>/<session-id>.jsonl`.
    static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")
    }

    static let listLimit = 12
    /// Titles and the working directory are re-written near the end as a session goes on; reading
    /// only the tail keeps discovery cheap on transcripts that run to tens of megabytes.
    static let tailBytes = 512 * 1024

    /// The most recently changed transcripts, newest first.
    static func discover(root: URL, limit: Int = listLimit, fileManager: FileManager = .default) -> [ClaudeSession] {
        guard let projects = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [(url: URL, modified: Date)] = []
        for project in projects {
            // Direct children only: subagent transcripts sit in subfolders and are not a session
            // anyone types into.
            guard let entries = try? fileManager.contentsOfDirectory(
                at: project, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension == "jsonl" {
                let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                files.append((entry, modified ?? .distantPast))
            }
        }
        return files.sorted { $0.modified > $1.modified }.prefix(limit).map { file in
            describe(file.url, modified: file.modified)
        }
    }

    static func describe(_ url: URL, modified: Date) -> ClaudeSession {
        var meta = metadata(in: read(url, fromEnd: true))
        if meta.title == nil {
            // A long session can push its title out of the tail; the head always has the first prompt.
            let head = metadata(in: read(url, fromEnd: false))
            meta = (head.title, meta.cwd ?? head.cwd, meta.firstPrompt ?? head.firstPrompt)
        }
        let project = meta.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? url.deletingLastPathComponent().lastPathComponent
        let title = meta.title ?? meta.firstPrompt.map { String($0.prefix(50)) } ?? "Untitled session"
        return ClaudeSession(path: url, title: title, project: project, modified: modified)
    }

    private static func read(_ url: URL, fromEnd: Bool) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        if fromEnd, let size = try? handle.seekToEnd(), size > UInt64(tailBytes) {
            try? handle.seek(toOffset: size - UInt64(tailBytes))
        } else {
            try? handle.seek(toOffset: 0)
        }
        let data = (try? handle.read(upToCount: tailBytes)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The last title and working directory in a slice of a transcript, and its first typed
    /// prompt. A slice starts and ends mid-line; lines that do not parse are skipped.
    static func metadata(in text: String) -> (title: String?, cwd: String?, firstPrompt: String?) {
        var title: String?, cwd: String?, firstPrompt: String?
        for line in text.split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if object["type"] as? String == "ai-title", let value = object["aiTitle"] as? String, !value.isEmpty {
                title = value
            }
            if let value = object["cwd"] as? String { cwd = value }
            if firstPrompt == nil, object["type"] as? String == "user", object["isMeta"] as? Bool != true,
               let message = object["message"] as? [String: Any], let content = message["content"] as? String,
               !content.hasPrefix("<") {
                firstPrompt = content.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return (title, cwd, firstPrompt)
    }

    static func age(of date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "active now"
        case ..<3600: return "\(seconds / 60) min ago"
        case ..<86400: return "\(seconds / 3600) h ago"
        default: return "\(seconds / 86400) d ago"
        }
    }
}
