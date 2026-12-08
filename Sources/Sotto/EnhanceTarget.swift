import Foundation
import SwiftUI

/// The model a rewritten prompt is meant for. It decides the format: Claude reads XML tags,
/// DeepSeek V4.1 reads labeled sections. One choice drives both the Prompt tab's Enhance and the
/// DSPy Lab, so a prompt sent from the lab to the Enhancer is never rewritten into the other format.
enum EnhanceTarget: String, CaseIterable, Identifiable, Sendable {
    // Raw values are the DSPy sidecar's `target` values (TARGETS in Tools/dspy-lab/dspy_lab.py).
    case claudeCode = "claude"
    case deepseek

    var id: String { rawValue }

    var label: String {
        switch self {
        case .claudeCode: "For Claude Code"
        case .deepseek: "For DeepSeek V4.1"
        }
    }

    var enhancePrompt: String {
        switch self {
        case .claudeCode: Prompts.enhanceClaude
        case .deepseek: Prompts.enhance
        }
    }
}

/// The shared, remembered target. Claude Code is the default because it is where prompts go today.
@MainActor
final class EnhanceTargetSetting: ObservableObject {
    static let defaultsKey = "enhanceTarget"

    private let defaults: UserDefaults

    @Published var target: EnhanceTarget {
        didSet { defaults.set(target.rawValue, forKey: Self.defaultsKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        target = defaults.string(forKey: Self.defaultsKey).flatMap(EnhanceTarget.init(rawValue:)) ?? .claudeCode
    }
}

/// The target picker both tabs show. Bound to the one shared setting, so changing it in either tab
/// changes it in both.
struct EnhanceTargetDropdown: View {
    @ObservedObject var setting: EnhanceTargetSetting

    var body: some View {
        ChicagoDropdown(label: setting.target.label, width: 170) {
            ForEach(EnhanceTarget.allCases) { choice in
                Button(choice.label) { setting.target = choice }
            }
        }
        .help("The model you will paste the prompt into: Claude gets XML tags, DeepSeek labeled sections")
    }
}
