import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Sotto

/// Drives the real tab end to end: the real `uv` sidecar, real DSPy, real Ollama, then Send to Main
/// Enhancer and Unload. Loads qwen3.5:9b (~9 GB), so it only runs with SOTTO_LIVE_DSPY=1.
/// With SOTTO_SNAPSHOT_DIR set it also renders the window to PNG at each step.
@Suite("DSPy Lab — drives the real sidecar and Ollama", .serialized)
@MainActor
struct DSPyLabLiveTests {
    private nonisolated static let env = ProcessInfo.processInfo.environment
    private nonisolated static let sidecarDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tools/dspy-lab")

    @Test(.enabled(if: env["SOTTO_LIVE_DSPY"] == "1"), .timeLimit(.minutes(5)))
    func optimizeSendAndUnload() async throws {
        var runnerEnv = Self.env
        runnerEnv["SOTTO_DSPY_LAB_DIR"] = Self.sidecarDir.path
        // A fresh program cache, so the first run must train and the second must reuse it.
        runnerEnv["SOTTO_DSPY_PROGRAMS"] = FileManager.default.temporaryDirectory
            .appending(path: "dspy-lab-programs-\(UUID())").path
        let defaultsName = "sotto-live-\(UUID())"
        let target = EnhanceTargetSetting(defaults: UserDefaults(suiteName: defaultsName)!)
        let lab = DSPyLabModel(runner: DSPyLabProcessRunner(environment: runnerEnv), target: target)
        let enhancer = PromptPlaygroundModel(cleaner: nil, target: target)
        enhancer.text = "my own draft"
        let tab = HistoryWindowTab()
        tab.index = HistoryWindowTab.dspyLab

        let window = Self.window(lab: lab, enhancer: enhancer, tab: tab)
        try await settle()
        try snapshot(window, "0-empty")

        // The prompt from the user's screenshot, typos included.
        lab.prompt = "build a finance dashbaord using reactjs and python, it should be classed based object oop style."
        #expect(lab.canRun)
        try await settle()
        try snapshot(window, "1-typed")

        lab.run()
        #expect(lab.isRunning)
        try await Task.sleep(for: .seconds(4))
        try snapshot(window, "2-training")

        while lab.isRunning { try await Task.sleep(for: .milliseconds(250)) }
        try await settle()
        try snapshot(window, "3-optimized")

        let optimized = try #require(lab.optimizedPrompt, "run failed: \(lab.status ?? "no status")")
        #expect(!lab.isFailure)
        #expect(lab.status?.hasPrefix("Trained the optimizer once") == true)
        #expect(lab.canSend)
        #expect(lab.loaded.contains { $0.name == "qwen3.5:9b" && $0.contextLength == 16384 })
        print("RUN 1:", lab.status ?? "")
        print("OPTIMIZED:\n\(optimized)")

        // Second run: the trained program comes from the cache.
        lab.run()
        while lab.isRunning { try await Task.sleep(for: .milliseconds(250)) }
        #expect(lab.status?.hasPrefix("Optimized in") == true)
        #expect(optimized.contains("<task>") && optimized.contains("</task>"), "Claude target should use XML tags")
        print("RUN 2:", lab.status ?? "")
        print("RAM:", lab.ramStatus)

        let diffWindow = Self.window(lab: lab, enhancer: enhancer, tab: tab, outputTab: 1)
        try await settle()
        try snapshot(diffWindow, "4-diff")

        // What HistoryView's onSendToEnhancer closure does.
        let sent = try #require(lab.optimizedPrompt)
        enhancer.load(sent)
        tab.index = HistoryWindowTab.prompt
        try await settle()
        try snapshot(window, "5-enhancer")
        #expect(enhancer.text == sent)
        enhancer.revert()
        #expect(enhancer.text == "my own draft")

        // Switch the shared target: the lab trains a DeepSeek optimizer once and answers in labels.
        tab.index = HistoryWindowTab.dspyLab
        target.target = .deepseek
        lab.run()
        while lab.isRunning { try await Task.sleep(for: .milliseconds(250)) }
        try await settle()
        try snapshot(window, "5b-deepseek")
        let deepseek = try #require(lab.optimizedPrompt)
        #expect(deepseek.contains("GOAL:"), "DeepSeek target should use labeled sections")
        #expect(!deepseek.contains("<task>"))
        print("RUN 3 (deepseek):", lab.status ?? "")
        UserDefaults().removePersistentDomain(forName: defaultsName)

        lab.unloadAll()
        while lab.isUnloading { try await Task.sleep(for: .milliseconds(100)) }
        try await settle()
        try snapshot(window, "6-unloaded")
        #expect(lab.loaded.isEmpty)
        #expect(try await OllamaRuntime.loaded().isEmpty)
    }

    // MARK: Rendering

    private static func window(lab: DSPyLabModel, enhancer: PromptPlaygroundModel, tab: HistoryWindowTab, outputTab: Int = 0) -> NSWindow {
        let store = HistoryStore(url: FileManager.default.temporaryDirectory.appending(path: "dspy-lab-live-\(UUID()).jsonl"))
        let root: AnyView
        if outputTab == 0 {
            root = AnyView(HistoryView(
                viewModel: HistoryViewModel(store: store), promptModel: enhancer, labModel: lab,
                settingsModel: nil, hotkeyLabel: nil, tab: tab,
                onMinimize: {}, onZoom: {}, onClose: {}
            ))
        } else {
            root = AnyView(DSPyLabView(model: lab, outputTab: outputTab) { _ in }
                .padding(6).background(Chicago.face))
        }
        let size = NSSize(width: 900, height: 620)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let hosting = NSHostingView(rootView: root.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.orderBack(nil)
        return window
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(600))
    }

    private func snapshot(_ window: NSWindow, _ name: String) throws {
        guard let dir = Self.env["SOTTO_SNAPSHOT_DIR"], let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appending(path: "\(name).png"))
    }
}
