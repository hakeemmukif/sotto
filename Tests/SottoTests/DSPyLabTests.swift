import Foundation
import Testing
@testable import Sotto

@Suite("DSPy Lab")
@MainActor
struct DSPyLabTests {
    // MARK: Ollama /api/ps

    // Captured from Ollama 0.40.3 on 2026-12-07 after a DSPy run with num_ctx=16384, keep_alive=2m.
    private let psFixture = """
    {"models":[{"name":"qwen3.5:9b","model":"qwen3.5:9b","size":9164733144,"digest":"d63f830f","details":{"parent_model":"","format":"safetensors","family":"","families":null,"parameter_size":"","quantization_level":""},"expires_at":"2026-12-07T11:06:14.637378+08:00","size_vram":9164733144,"context_length":16384,"runner":"mlx"}]}
    """

    @Test func decodesWhatIsLoadedFromApiPs() throws {
        let models = try OllamaRuntime.decodeLoaded(Data(psFixture.utf8))

        #expect(models.count == 1)
        #expect(models[0].name == "qwen3.5:9b")
        #expect(models[0].sizeVRAM == 9_164_733_144)
        #expect(models[0].contextLength == 16384)
        #expect(models[0].expiresAt != nil)
        #expect(models[0].expiresAt == OllamaLoadedModel.parseDate("2026-12-07T03:06:14.637378Z"))
    }

    @Test func anEmptyApiPsMeansNothingLoaded() throws {
        #expect(try OllamaRuntime.decodeLoaded(Data(#"{"models":[]}"#.utf8)).isEmpty)
    }

    // MARK: Input

    // The bug a user hit on 2026-12-07: a typed prompt left Optimize disabled because the tab also
    // wanted hand-written examples. The prompt alone must be enough.
    @Test func aTypedPromptAloneEnablesOptimize() {
        let model = DSPyLabModel(runner: FakeRunner(.success(Self.result)))
        #expect(!model.canRun)
        #expect(model.hint?.contains("Type or paste a prompt") == true)

        model.prompt = "build a finance dashboard using reactjs and python"

        #expect(model.canRun)
        #expect(!model.canSend)
        #expect(model.hint?.contains("Optimize") == true)
    }

    @Test func theRequestCarriesTheModelTheTargetAndTheTrimmedPrompt() throws {
        let target = EnhanceTargetSetting(defaults: Self.isolatedDefaults())
        let model = DSPyLabModel(runner: FakeRunner(.success(Self.result)), target: target)
        model.prompt = "  build a dashboard  \n"
        model.model = .gemma

        #expect(model.makeRequest() == DSPyLabRequest(
            model: "ollama_chat/gemma4:26b-nvfp4", target: "claude", prompt: "build a dashboard"
        ))

        target.target = .deepseek
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(model.makeRequest())) as? [String: String]
        #expect(json?.keys.sorted() == ["model", "prompt", "target"])
        #expect(json?["target"] == "deepseek")
    }

    // MARK: Target

    @Test func targetDefaultsToClaudeCodeAndIsRemembered() {
        let defaults = Self.isolatedDefaults()
        let first = EnhanceTargetSetting(defaults: defaults)
        #expect(first.target == .claudeCode)

        first.target = .deepseek
        #expect(EnhanceTargetSetting(defaults: defaults).target == .deepseek)
    }

    @Test func targetRawValuesMatchTheSidecar() {
        #expect(EnhanceTarget.allCases.map(\.rawValue) == ["claude", "deepseek"])
    }

    @Test func enhanceUsesThePromptForTheChosenTarget() async {
        let cleaner = RecordingCleaner()
        let target = EnhanceTargetSetting(defaults: Self.isolatedDefaults())
        let enhancer = PromptPlaygroundModel(cleaner: cleaner, target: target)
        enhancer.text = "fix the login bug"

        enhancer.enhance()
        for _ in 0 ..< 200 where enhancer.isEnhancing { try? await Task.sleep(for: .milliseconds(10)) }
        target.target = .deepseek
        enhancer.enhance()
        for _ in 0 ..< 200 where enhancer.isEnhancing { try? await Task.sleep(for: .milliseconds(10)) }

        #expect(cleaner.systems == [Prompts.enhanceClaude, Prompts.enhance])
    }

    @Test func sharedSettingMeansBothTabsAgree() {
        let target = EnhanceTargetSetting(defaults: Self.isolatedDefaults())
        let lab = DSPyLabModel(runner: FakeRunner(.success(Self.result)), target: target)
        let enhancer = PromptPlaygroundModel(cleaner: nil, target: target)

        lab.targetSetting.target = .deepseek
        #expect(enhancer.targetSetting.target == .deepseek)
    }

    @Test func modelIdsMatchTheSidecarAllowList() {
        #expect(LabModel.allCases.map(\.rawValue) == ["ollama_chat/qwen3.5:9b", "ollama_chat/gemma4:26b-nvfp4"])
        #expect(LabModel.qwen.ollamaName == "qwen3.5:9b")
    }

    // MARK: Sidecar output

    @Test func readsTheLastJsonLineAndIgnoresStrayStdout() throws {
        let stdout = "Bootstrapped 3 full traces after 4 examples\n" + Self.resultJSON + "\n"
        let result = try DSPyLabError.parse(stdout: Data(stdout.utf8), status: 0, stderr: "")

        #expect(result.optimizedPrompt == "GOAL: Build it.\nOUTPUT: Code.")
        #expect(result.trained == true)
    }

    @Test func aReportedFailureSurfacesItsMessage() {
        let stdout = #"{"ok": false, "error": "the prompt is empty"}"#
        #expect(throws: DSPyLabError.failed("the prompt is empty")) {
            try DSPyLabError.parse(stdout: Data(stdout.utf8), status: 1, stderr: "")
        }
    }

    @Test func noJsonAtAllReportsTheStderrTail() {
        // The last three stderr lines, joined: one line alone is often just "error: …" without what led to it.
        #expect(throws: DSPyLabError.noResult(status: 2, stderrTail: "resolving · error: lockfile out of date")) {
            try DSPyLabError.parse(stdout: Data(), status: 2, stderr: "resolving\nerror: lockfile out of date\n")
        }
    }

    // MARK: Run

    @Test func aSuccessfulRunKeepsTheOriginalForTheDiffAndEnablesSend() async {
        let model = DSPyLabModel(runner: FakeRunner(.success(Self.result)), ollamaBase: Self.unreachable)
        model.prompt = "build it"

        model.run()
        await waitUntilIdle(model)

        #expect(model.optimizedPrompt == "GOAL: Build it.\nOUTPUT: Code.")
        #expect(model.diff.map(\.kind) == [.removed, .added, .added])
        #expect(model.status == "Trained the optimizer once (23 s), then optimized — 28 s total · 5/5 checks.")
        #expect(model.canSend)
        #expect(!model.isFailure)
    }

    @Test func aMissedCheckIsNamed() {
        let result = DSPyLabResult(
            ok: true, error: nil, optimizedPrompt: "x",
            checks: ["keeps_intent": false, "not_answered": true, "structured": false, "sized": true],
            attempts: 2, trained: false, trainSeconds: 0, demoCount: 3, seconds: 12.6
        )
        #expect(DSPyLabModel.summary(result) == "Optimized in 13 s (2 tries) · missed: keeps intent, structured.")
    }

    @Test func aFailedRunSaysWhyAndLeavesSendOff() async {
        let model = DSPyLabModel(runner: FakeRunner(.failure(DSPyLabError.uvNotFound)), ollamaBase: Self.unreachable)
        model.prompt = "build it"

        model.run()
        await waitUntilIdle(model)

        #expect(model.optimizedPrompt == nil)
        #expect(!model.canSend)
        #expect(model.isFailure)
        #expect(model.status?.contains("uv is not installed") == true)
    }

    // Seen 2026-12-07: a failed run left the previous run's prompt on screen beside the new error.
    @Test func aFailedRunClearsTheResultOfThePreviousRun() async {
        let runner = SequenceRunner([.success(Self.result), .failure(DSPyLabError.failed("did not write a rewrite"))])
        let model = DSPyLabModel(runner: runner, ollamaBase: Self.unreachable, sessionsRoot: Self.unreachable)
        model.prompt = "build it"
        model.run()
        await waitUntilIdle(model)
        #expect(model.optimizedPrompt != nil)

        model.run()
        await waitUntilIdle(model)

        #expect(model.optimizedPrompt == nil)
        #expect(model.diff.isEmpty)
        #expect(!model.canSend)
        #expect(model.status == "did not write a rewrite")
    }

    // MARK: Diff

    @Test func diffShowsRemovalBeforeItsReplacement() {
        let lines = LineDiff.diff(old: "a\nb\nc", new: "a\nB\nc\nd")

        #expect(lines == [
            DiffLine(kind: .same, text: "a"),
            DiffLine(kind: .removed, text: "b"),
            DiffLine(kind: .added, text: "B"),
            DiffLine(kind: .same, text: "c"),
            DiffLine(kind: .added, text: "d"),
        ])
    }

    @Test func identicalTextHasNoChanges() {
        #expect(LineDiff.diff(old: "x\ny", new: "x\ny").allSatisfy { $0.kind == .same })
    }

    // MARK: Send to Main Enhancer

    @Test func sendingToTheEnhancerKeepsTheDraftOneRevertAway() {
        let enhancer = PromptPlaygroundModel(cleaner: nil, target: EnhanceTargetSetting(defaults: Self.isolatedDefaults()))
        enhancer.text = "my draft"

        enhancer.load("optimized prompt")
        #expect(enhancer.text == "optimized prompt")
        #expect(enhancer.canRevert)

        enhancer.revert()
        #expect(enhancer.text == "my draft")
    }

    // MARK: Helpers

    private static let unreachable = URL(string: "http://127.0.0.1:9")!

    private static func isolatedDefaults() -> UserDefaults {
        let name = "sotto-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private static let resultJSON = """
    {"ok": true, "model": "ollama_chat/qwen3.5:9b", "optimized_prompt": "GOAL: Build it.\\nOUTPUT: Code.", "checks": {"keeps_intent": true, "not_answered": true, "structured": true, "sized": true, "no_rule_echo": true}, "trained": true, "train_seconds": 22.8, "demo_count": 3, "seconds": 28.1}
    """

    private static var result: DSPyLabResult {
        try! JSONDecoder().decode(DSPyLabResult.self, from: Data(resultJSON.utf8))
    }

    private func waitUntilIdle(_ model: DSPyLabModel) async {
        for _ in 0 ..< 200 where model.isRunning {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct FakeRunner: DSPyLabRunning {
    let outcome: Result<DSPyLabResult, Error>

    init(_ outcome: Result<DSPyLabResult, Error>) {
        self.outcome = outcome
    }

    func run(_ request: DSPyLabRequest, onProgress: @escaping @Sendable (String) -> Void) async throws -> DSPyLabResult {
        onProgress("working…")
        return try outcome.get()
    }
}

private final class RecordingCleaner: Cleaner, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var systems: [String] { lock.withLock { recorded } }

    func clean(_ transcript: String, system: String) async throws -> String {
        lock.withLock { recorded.append(system) }
        return "rewritten"
    }
}

private final class SequenceRunner: DSPyLabRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [Result<DSPyLabResult, Error>]

    init(_ outcomes: [Result<DSPyLabResult, Error>]) {
        self.outcomes = outcomes
    }

    func run(_ request: DSPyLabRequest, onProgress: @escaping @Sendable (String) -> Void) async throws -> DSPyLabResult {
        try lock.withLock { outcomes.removeFirst() }.get()
    }
}
