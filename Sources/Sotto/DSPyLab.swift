import AppKit
import Foundation
import SwiftUI

// MARK: - Choices

/// The two models the lab may optimize with. The ids must match `MODELS` in
/// Tools/dspy-lab/dspy_lab.py, which refuses anything else.
enum LabModel: String, CaseIterable, Identifiable, Sendable {
    case qwen = "ollama_chat/qwen3.5:9b"
    // The plain `gemma4:26b` tag is not installed here (`ollama list`, 2026-12-07); the nvfp4 quant is.
    case gemma = "ollama_chat/gemma4:26b-nvfp4"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .qwen: "qwen3.5:9b — daily"
        case .gemma: "gemma4:26b — batch"
        }
    }

    /// The name `/api/ps` reports for this model.
    var ollamaName: String { String(rawValue.dropFirst("ollama_chat/".count)) }
}

// MARK: - Sidecar protocol

/// Only the user's prompt and the model: the training examples, metric and optimizer are built into
/// the sidecar, which trains once per model and caches the compiled program.
struct DSPyLabRequest: Encodable, Equatable, Sendable {
    let model: String
    let target: String
    let prompt: String
    /// A Claude Code transcript to read as conversation context; left out of the JSON when nil.
    var sessionPath: String? = nil

    private enum CodingKeys: String, CodingKey {
        case model, target, prompt
        case sessionPath = "session_path"
    }
}

/// How much of an attached session the sidecar used: recent turns verbatim, older ones as a brief.
struct DSPyLabContextStats: Decodable, Equatable, Sendable {
    let recentTurns: Int
    let summarizedTurns: Int
    let newlySummarized: Int

    private enum CodingKeys: String, CodingKey {
        case recentTurns = "recent_turns"
        case summarizedTurns = "summarized_turns"
        case newlySummarized = "newly_summarized"
    }
}

struct DSPyLabResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let error: String?
    let optimizedPrompt: String?
    let checks: [String: Bool]?
    let attempts: Int?
    let trained: Bool?
    let trainSeconds: Double?
    let demoCount: Int?
    let seconds: Double?
    var context: DSPyLabContextStats? = nil

    private enum CodingKeys: String, CodingKey {
        case ok, error, checks, attempts, trained, seconds, context
        case optimizedPrompt = "optimized_prompt"
        case trainSeconds = "train_seconds"
        case demoCount = "demo_count"
    }
}

enum DSPyLabError: Error, Equatable, CustomStringConvertible {
    case uvNotFound
    case sidecarNotFound
    case failed(String)
    case noResult(status: Int32, stderrTail: String)

    var description: String {
        switch self {
        case .uvNotFound:
            "uv is not installed (looked in ~/.local/bin, /opt/homebrew/bin, /usr/local/bin). Set SOTTO_UV to its path."
        case .sidecarNotFound:
            "dspy_lab.py was not found in the app bundle. Rebuild with build.sh or set SOTTO_DSPY_LAB_DIR."
        case let .failed(message):
            message
        case let .noResult(status, tail):
            tail.isEmpty ? "the DSPy sidecar exited \(status) without a result" : "the DSPy sidecar exited \(status): \(tail)"
        }
    }

    static func parse(stdout: Data, status: Int32, stderr: String) throws -> DSPyLabResult {
        // The sidecar prints exactly one JSON line last; anything before it is a library writing
        // to stdout, which must not turn a real result into a decode error.
        let lastLine = String(decoding: stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix("{") }
        guard let lastLine, let result = try? JSONDecoder().decode(DSPyLabResult.self, from: Data(lastLine.utf8)) else {
            let tail = stderr.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " · ")
            throw DSPyLabError.noResult(status: status, stderrTail: tail)
        }
        guard result.ok, result.optimizedPrompt != nil else {
            throw DSPyLabError.failed(result.error ?? "the DSPy sidecar reported failure without a reason")
        }
        return result
    }
}

protocol DSPyLabRunning: Sendable {
    func run(_ request: DSPyLabRequest, onProgress: @escaping @Sendable (String) -> Void) async throws -> DSPyLabResult
}

/// Runs Tools/dspy-lab/dspy_lab.py through `uv`, one process per run, so no Python stays resident
/// between runs. The venv lives in Application Support: creating it inside the signed bundle would
/// invalidate the signature.
final class DSPyLabProcessRunner: DSPyLabRunning, @unchecked Sendable {
    private let environment: [String: String]

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    static func locateUV(environment: [String: String], fileManager: FileManager = .default) -> URL? {
        let home = fileManager.homeDirectoryForCurrentUser.path
        // A Finder-launched LSUIElement app inherits launchd's PATH, which has none of these.
        let candidates = [environment["SOTTO_UV"], "\(home)/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
        return candidates.compactMap { $0 }.first { fileManager.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    static func locateSidecar(environment: [String: String], bundle: Bundle = .main, fileManager: FileManager = .default) -> URL? {
        let candidates = [
            environment["SOTTO_DSPY_LAB_DIR"].map(URL.init(fileURLWithPath:)),
            bundle.resourceURL?.appending(path: "dspy-lab"),
        ]
        return candidates.compactMap { $0 }.first {
            fileManager.fileExists(atPath: $0.appending(path: "dspy_lab.py").path)
        }
    }

    func run(_ request: DSPyLabRequest, onProgress: @escaping @Sendable (String) -> Void) async throws -> DSPyLabResult {
        guard let uv = Self.locateUV(environment: environment) else { throw DSPyLabError.uvNotFound }
        guard let sidecar = Self.locateSidecar(environment: environment) else { throw DSPyLabError.sidecarNotFound }

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Sotto/dspy-lab-venv")

        let process = Process()
        process.executableURL = uv
        process.arguments = [
            "run", "--project", sidecar.path, "--frozen", "--no-dev", "--quiet",
            "python", sidecar.appending(path: "dspy_lab.py").path,
        ]
        var env = environment
        env["UV_PROJECT_ENVIRONMENT"] = support.path
        env["PYTHONUNBUFFERED"] = "1"
        process.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let out = LockedData(), err = LockedData()
        // Both streams are drained as they arrive: a pipe left unread blocks the child once its
        // 64 KB buffer fills, and tqdm alone can write that much while bootstrapping.
        stdout.fileHandleForReading.readabilityHandler = { out.append($0.availableData) }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            err.append(chunk)
            // tqdm redraws with \r and logs with timestamps; only the sidecar's own sentences
            // (which end in "…") are worth showing as progress.
            let text = String(decoding: chunk, as: UTF8.self)
            if let line = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                .map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { $0.hasSuffix("…") }) {
                onProgress(line)
            }
        }

        let body = try JSONEncoder().encode(request)
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: DSPyLabError.failed("could not start uv: \(error.localizedDescription)"))
                    return
                }
                stdin.fileHandleForWriting.write(body)
                try? stdin.fileHandleForWriting.close()
            }
        } onCancel: {
            process.terminate()
        }

        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        out.append(stdout.fileHandleForReading.readDataToEndOfFile())
        err.append(stderr.fileHandleForReading.readDataToEndOfFile())

        try Task.checkCancellation()
        return try DSPyLabError.parse(stdout: out.value, status: status, stderr: String(decoding: err.value, as: UTF8.self))
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.withLock { data.append(chunk) }
    }

    var value: Data {
        lock.withLock { data }
    }
}

// MARK: - Line diff

struct DiffLine: Equatable {
    enum Kind: Equatable { case same, added, removed }
    let kind: Kind
    let text: String
}

enum LineDiff {
    /// A unified, line-level diff in reading order: each removal sits before the insertion that
    /// replaced it, and unchanged lines appear once.
    static func diff(old: String, new: String) -> [DiffLine] {
        let before = old.components(separatedBy: "\n")
        let after = new.components(separatedBy: "\n")
        let changes = after.difference(from: before)

        var removed = Set<Int>(), inserted = Set<Int>()
        for change in changes {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }

        var lines: [DiffLine] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            if i < before.count, removed.contains(i) {
                lines.append(DiffLine(kind: .removed, text: before[i]))
                i += 1
            } else if j < after.count, inserted.contains(j) {
                lines.append(DiffLine(kind: .added, text: after[j]))
                j += 1
            } else {
                lines.append(DiffLine(kind: .same, text: i < before.count ? before[i] : after[j]))
                i += 1
                j += 1
            }
        }
        return lines
    }
}

// MARK: - Model

@MainActor
final class DSPyLabModel: ObservableObject {
    static let pollInterval: Duration = .seconds(3)
    /// Session discovery reads up to a dozen transcript tails, so it runs every fifth poll, plus
    /// right before every run.
    static let sessionPollEvery = 5

    private let runner: DSPyLabRunning
    private let ollamaBase: URL
    private let sessionsRoot: URL
    private var runTask: Task<Void, Never>?
    let targetSetting: EnhanceTargetSetting

    @Published var prompt = ""
    @Published var model: LabModel = .qwen

    @Published private(set) var isRunning = false
    @Published private(set) var progress: String?
    @Published private(set) var status: String?
    @Published private(set) var isFailure = false
    @Published private(set) var optimizedPrompt: String?
    /// The prompt the run started from, so the diff stays true if the input is edited after.
    @Published private(set) var originalPrompt: String?

    @Published private(set) var loaded: [OllamaLoadedModel] = []
    @Published private(set) var ollamaReachable = true
    @Published private(set) var isUnloading = false

    @Published private(set) var sessions: [ClaudeSession] = []
    @Published var sessionChoice: SessionChoice = .latest

    init(
        runner: DSPyLabRunning = DSPyLabProcessRunner(),
        ollamaBase: URL = OllamaRuntime.defaultBase,
        target: EnhanceTargetSetting = EnhanceTargetSetting(),
        sessionsRoot: URL = ClaudeSessions.defaultRoot
    ) {
        self.runner = runner
        self.ollamaBase = ollamaBase
        self.sessionsRoot = sessionsRoot
        targetSetting = target
    }

    /// The session the next run reads, or nil for a prompt optimized on its own.
    var selectedSession: ClaudeSession? {
        switch sessionChoice {
        case .none: nil
        case .latest: sessions.first
        case let .pinned(url):
            // A pinned session that has fallen off the list is still read by path; the sidecar
            // reports it if the file is gone.
            sessions.first { $0.path == url } ?? ClaudeSession(
                path: url, title: url.deletingPathExtension().lastPathComponent, project: "", modified: .distantPast
            )
        }
    }

    var sessionLabel: String {
        switch sessionChoice {
        case .none: return "No session — optimize the prompt on its own"
        case .latest:
            guard let session = sessions.first else { return "Latest session — none found" }
            return "Latest: " + session.label()
        case .pinned:
            return selectedSession.map { $0.label() } ?? "No session"
        }
    }

    func refreshSessions() async {
        let root = sessionsRoot
        sessions = await Task.detached(priority: .utility) { ClaudeSessions.discover(root: root) }.value
    }

    private var trimmedPrompt: String {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canRun: Bool { !isRunning && !trimmedPrompt.isEmpty }
    var canSend: Bool { !isRunning && optimizedPrompt != nil }

    /// What the bottom line says when nothing is running and nothing has been reported, so a
    /// disabled button is never left unexplained.
    var hint: String? {
        if trimmedPrompt.isEmpty { return "Type or paste a prompt, then Optimize (⌘↩)." }
        if optimizedPrompt == nil { return "Ready — press Optimize (⌘↩)." }
        return nil
    }

    var diff: [DiffLine] {
        guard let originalPrompt, let optimizedPrompt else { return [] }
        return LineDiff.diff(old: originalPrompt, new: optimizedPrompt)
    }

    func makeRequest() -> DSPyLabRequest {
        DSPyLabRequest(
            model: model.rawValue, target: targetSetting.target.rawValue, prompt: trimmedPrompt,
            sessionPath: selectedSession?.path.path
        )
    }

    func run() {
        guard canRun else { return }
        isRunning = true
        isFailure = false
        status = nil
        progress = "Starting DSPy…"
        // The pane shows this run's result or nothing: a previous prompt left beside this run's
        // error reads as if it were this run's output.
        optimizedPrompt = nil
        originalPrompt = nil

        runTask = Task {
            // "Latest" means latest when Optimize is pressed, not when the list was last polled.
            if sessionChoice == .latest { await refreshSessions() }
            let request = makeRequest()
            do {
                let result = try await runner.run(request) { [weak self] line in
                    Task { @MainActor in self?.progress = line }
                }
                originalPrompt = request.prompt
                optimizedPrompt = result.optimizedPrompt
                status = Self.summary(result)
                isFailure = false
            } catch is CancellationError {
                status = "Cancelled."
                isFailure = false
            } catch {
                // No fallback: a failed run says why and shows no prompt, never the raw prompt
                // dressed up as an optimized one.
                status = String(describing: error)
                isFailure = true
            }
            progress = nil
            isRunning = false
            runTask = nil
            await refreshLoaded()
        }
    }

    func cancel() {
        runTask?.cancel()
    }

    static func summary(_ result: DSPyLabResult) -> String {
        let seconds = Int((result.seconds ?? 0).rounded())
        var text = "Optimized in \(seconds) s"
        if result.trained == true {
            let train = Int((result.trainSeconds ?? 0).rounded())
            text = "Trained the optimizer once (\(train) s), then optimized — \(seconds) s total"
        }
        if let attempts = result.attempts, attempts > 1 {
            text += " (\(attempts) tries)"
        }
        if let context = result.context {
            text += " · read \(context.recentTurns) recent turns"
            if context.summarizedTurns > 0 {
                text += " + a brief of \(context.summarizedTurns) earlier"
            }
        }
        if let checks = result.checks, !checks.isEmpty {
            let missed = checks.filter { !$0.value }.keys.sorted()
            text += missed.isEmpty
                ? " · \(checks.count)/\(checks.count) checks"
                : " · missed: " + missed.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: ", ")
        }
        return text + "."
    }

    // MARK: Ollama lifecycle

    /// Polls `/api/ps` until the calling task is cancelled — driven by the view's `.task`, so it
    /// only runs while the tab is on screen.
    func watchLoaded() async {
        var tick = 0
        while !Task.isCancelled {
            await refreshLoaded()
            if tick % Self.sessionPollEvery == 0 { await refreshSessions() }
            tick += 1
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    func refreshLoaded() async {
        do {
            loaded = try await OllamaRuntime.loaded(base: ollamaBase)
            ollamaReachable = true
        } catch {
            loaded = []
            ollamaReachable = false
        }
    }

    /// Evicts every resident model, not only the lab's: the button exists to hand memory back to
    /// the rest of the machine. Sotto's next dictation cleanup then pays its cold-start cost.
    func unloadAll() {
        guard !isUnloading else { return }
        isUnloading = true
        let names = loaded.map(\.name)
        Task {
            var failures: [String] = []
            for name in names {
                do {
                    try await OllamaRuntime.unload(model: name, base: ollamaBase)
                } catch {
                    failures.append("\(name): \(error)")
                }
            }
            if !failures.isEmpty {
                status = "Unload failed — " + failures.joined(separator: "; ")
                isFailure = true
            }
            await refreshLoaded()
            isUnloading = false
        }
    }

    var ramStatus: String {
        guard ollamaReachable else { return "Ollama unreachable" }
        guard !loaded.isEmpty else { return "RAM: no model loaded" }
        return "RAM: " + loaded.map { model in
            let gb = Double(model.sizeVRAM) / 1_000_000_000
            return "\(model.name) \(gb.formatted(.number.precision(.fractionLength(1)))) GB"
        }.joined(separator: ", ")
    }
}

// MARK: - View

/// The Prompt tab's layout with DSPy behind it: your prompt on the left, the optimized prompt (or
/// its diff) on the right, and the one button that turns one into the other.
struct DSPyLabView: View {
    @ObservedObject var model: DSPyLabModel
    @ObservedObject var target: EnhanceTargetSetting
    let onSendToEnhancer: (String) -> Void

    @State private var outputTab: Int

    init(model: DSPyLabModel, outputTab: Int = 0, onSendToEnhancer: @escaping (String) -> Void) {
        self.model = model
        target = model.targetSetting
        self.onSendToEnhancer = onSendToEnhancer
        _outputTab = State(initialValue: outputTab)
    }

    var body: some View {
        VStack(spacing: 6) {
            controls
            sessionRow
            HStack(alignment: .top, spacing: 6) {
                input.frame(maxWidth: .infinity)
                output.frame(maxWidth: .infinity)
            }
            actions
        }
        .padding(.horizontal, 6)
        .task { await model.watchLoaded() }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            ChicagoDropdown(label: model.model.label, width: 190) {
                ForEach(LabModel.allCases) { choice in
                    Button(choice.label) { model.model = choice }
                }
            }
            .disabled(model.isRunning)
            EnhanceTargetDropdown(setting: target)
                .disabled(model.isRunning)
            Spacer(minLength: 6)
            Text(model.ramStatus)
                .font(Chicago.ui(10))
                .foregroundStyle(model.ollamaReachable ? Chicago.muted : Chicago.warning)
                .lineLimit(1)
                .truncationMode(.middle)
            Button(model.isUnloading ? "Unloading…" : "Unload Model") { model.unloadAll() }
                .buttonStyle(ChicagoButtonStyle())
                .disabled(model.loaded.isEmpty || model.isUnloading || model.isRunning)
                .help("Evict every model from RAM now (keep_alive: 0)")
        }
    }

    private var sessionRow: some View {
        HStack(spacing: 6) {
            Text("Context:").font(Chicago.ui(11))
            ChicagoDropdown(label: model.sessionLabel, width: 420) {
                Button("No session — optimize the prompt on its own") { model.sessionChoice = .none }
                Button("Latest session (follows whichever you used last)") { model.sessionChoice = .latest }
                if !model.sessions.isEmpty {
                    Divider()
                    ForEach(model.sessions) { session in
                        Button(session.label()) { model.sessionChoice = .pinned(session.path) }
                    }
                }
            }
            .disabled(model.isRunning)
            .help("A Claude Code session to read for context. Sotto only reads its transcript; nothing is added to the session.")
            Spacer()
        }
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChicagoTabBar(titles: ["Your prompt"], selection: .constant(0))
            TextEditor(text: $model.prompt)
                .scrollContentBackground(.hidden)
                .font(Chicago.body(13.5))
                .padding(7)
                .background(Color.white)
                .chicagoSunken()
        }
    }

    private var output: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChicagoTabBar(titles: ["Optimized prompt", "Diff"], selection: $outputTab)
            ScrollView {
                Group {
                    if model.optimizedPrompt == nil {
                        Text("The optimized prompt appears here.")
                            .foregroundStyle(Chicago.muted)
                    } else if outputTab == 0 {
                        Text(model.optimizedPrompt ?? "").textSelection(.enabled)
                    } else {
                        diffView
                    }
                }
                .font(Chicago.body(13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(7)
            }
            .background(Color.white)
            .chicagoSunken()
        }
    }

    private var diffView: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.diff.enumerated()), id: \.offset) { _, line in
                Text(prefix(line.kind) + line.text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(line.kind == .removed ? Chicago.warning : .black)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(background(line.kind))
                    .textSelection(.enabled)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if model.isRunning {
                Button("Cancel") { model.cancel() }
                    .buttonStyle(ChicagoButtonStyle())
            } else {
                Button("Optimize") { model.run() }
                    .buttonStyle(ChicagoButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canRun)
            }
            Button("Send to Main Enhancer") {
                if let optimized = model.optimizedPrompt { onSendToEnhancer(optimized) }
            }
            .buttonStyle(ChicagoButtonStyle())
            .disabled(!model.canSend)
            Button("Copy") {
                guard let optimized = model.optimizedPrompt else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(optimized, forType: .string)
            }
            .buttonStyle(ChicagoButtonStyle())
            .disabled(!model.canSend)
            .help("Copy the optimized prompt, to paste into Claude Code")

            if model.isRunning {
                ChicagoProgressBar(blocks: 12, sweep: 3)
            }
            Spacer()
            if let text = model.progress ?? model.status ?? model.hint {
                Text(text)
                    .font(Chicago.ui(10))
                    .foregroundStyle(model.isFailure && model.progress == nil ? Chicago.warning : Chicago.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func prefix(_ kind: DiffLine.Kind) -> String {
        switch kind {
        case .same: "  "
        case .added: "+ "
        case .removed: "- "
        }
    }

    private func background(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .same: .clear
        case .added: Color(red: 0.86, green: 0.96, blue: 0.86)
        case .removed: Color(red: 0.98, green: 0.88, blue: 0.86)
        }
    }
}
