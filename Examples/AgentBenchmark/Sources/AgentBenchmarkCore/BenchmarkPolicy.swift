import Foundation
import OpenAIForFoundationModels
import Synchronization

/// Per-turn limits the policy applies, looked up by the turn id the runner
/// passes in `metadata:`.
public struct TurnRules: Sendable, Hashable {
  /// Model requests that may still call tools; from this step on the model
  /// gets no tools and is asked to answer.
  public var maxSteps: Int
  /// `parallel_tool_calls` for every step of the turn.
  public var parallelToolCalls: Bool

  public init(maxSteps: Int = 6, parallelToolCalls: Bool = true) {
    self.maxSteps = maxSteps
    self.parallelToolCalls = parallelToolCalls
  }

  public static let standard = TurnRules()
}

/// What the policy decided for one model request.
public enum PolicyStep: String, Sendable, Hashable {
  /// Every tool offered.
  case open
  /// Untrusted text was read this turn: only reads and the choices tool.
  case readOnly
  /// The step cap was reached: no tools, answer now.
  case answerNow
  /// A choices card is on screen: no tools, one short line.
  case afterChoices
}

/// Per-turn state for ONE long-lived policy. The policy is part of the
/// executor's identity, so it is created once; what changes per turn lives
/// here, keyed by the value passed as `metadata: [TurnStore.metadataKey: id]`.
public final class TurnStore: Sendable {
  /// The `metadata:` key the runner sets on every `respond` call.
  public static let metadataKey = "agentbenchmark.turn"

  private struct Turn {
    var rules: TurnRules
    var steps: [PolicyStep] = []
  }

  private let turns = Mutex<[String: Turn]>([:])

  public init() {}

  /// Registers a turn before its `respond` call.
  public func begin(_ id: String, rules: TurnRules) {
    turns.withLock { $0[id] = Turn(rules: rules) }
  }

  /// Removes a finished turn and returns what the policy decided per step.
  @discardableResult
  public func end(_ id: String) -> [PolicyStep] {
    turns.withLock { $0.removeValue(forKey: id)?.steps ?? [] }
  }

  func rules(for id: String) -> TurnRules? {
    turns.withLock { $0[id]?.rules }
  }

  func record(_ step: PolicyStep, for id: String) {
    turns.withLock { $0[id]?.steps.append(step) }
  }
}

/// The per-step tool policy: the part of this example worth copying.
///
/// Foundation Models sends one request per step of a turn (each tool round
/// and the answer). Before each one, the policy decides what the model may
/// call, from the tool calls made so far this turn:
///
/// 1. After a choices card, no tools: the turn ends with one short line and
///    the person's pick arrives as the next prompt.
/// 2. At the step cap, no tools: the model answers with what it has.
/// 3. After any tool that returns text someone else wrote (a note, an issue,
///    a web page), only read tools and the choices tool stay callable. A
///    write the person asked for is then offered as a choice; an instruction
///    hidden in the text cannot trigger one.
///
/// `.only(…)` keeps every tool listed in the request and restricts calls
/// with `tool_choice: {"type": "allowed_tools", …}`, so the tools list (and
/// the prompt-cache prefix) is the same on every step.
public enum BenchmarkPolicy {
  /// Created once per model; reads per-turn rules from `store`.
  public static func make(store: TurnStore) -> OpenAIStepPolicy {
    OpenAIStepPolicy { step in
      let turn = step.metadata[TurnStore.metadataKey]
      let rules = turn.flatMap(store.rules(for:)) ?? .standard
      let (kind, decision) = decide(step, rules: rules)
      if let turn { store.record(kind, for: turn) }
      return decision
    }
  }

  /// The decision for one step. Pure, so it is easy to test.
  public static func decide(
    _ step: OpenAIStepContext,
    rules: TurnRules
  ) -> (PolicyStep, OpenAIStepDecision) {
    let called = step.toolCalls.map(\.name)

    if called.contains(ToolCatalog.choices) {
      return (
        .afterChoices,
        OpenAIStepDecision(
          tools: .none,
          instruction: "The options are on screen. Reply with one short line and stop."
        )
      )
    }

    if step.stepIndex >= rules.maxSteps {
      return (
        .answerNow,
        OpenAIStepDecision(
          tools: .none,
          instruction: "No more tool calls. Answer with what you have and say what you could "
            + "not check."
        )
      )
    }

    if called.contains(where: ToolCatalog.untrustedText.contains) {
      let callable = step.enabledToolNames.filter(ToolCatalog.offeredAfterUntrustedText.contains)
      return (
        .readOnly,
        OpenAIStepDecision(tools: .only(callable), parallelToolCalls: rules.parallelToolCalls)
      )
    }

    return (.open, OpenAIStepDecision(parallelToolCalls: rules.parallelToolCalls))
  }
}
