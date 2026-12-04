import Foundation
import FoundationModels
import OpenAIForFoundationModels

/// A price in USD per million tokens.
public struct TokenPrice: Sendable, Hashable {
  public var input: Double
  public var cachedInput: Double
  public var output: Double

  public init(input: Double, cachedInput: Double, output: Double) {
    self.input = input
    self.cachedInput = cachedInput
    self.output = output
  }

  /// Estimates for models the example knows; anything else needs `--price`.
  /// Check OpenAI's pricing page: these may be out of date. Cached input is
  /// charged at the input rate, an upper bound.
  public static let known: [String: TokenPrice] = [
    "gpt-6-luna": TokenPrice(input: 0.10, cachedInput: 0.10, output: 0.50)
  ]

  /// `"IN,CACHED,OUT"` in USD per million tokens, e.g. `"0.1,0.1,0.5"`.
  public init?(argument: String) {
    let parts = argument.split(separator: ",").compactMap {
      Double($0.trimmingCharacters(in: .whitespaces))
    }
    guard parts.count == 3, parts.allSatisfy({ $0 >= 0 }) else { return nil }
    self.init(input: parts[0], cachedInput: parts[1], output: parts[2])
  }

  public func cost(of usage: OpenAIUsage) -> Double {
    let fresh = max(usage.inputTokens - usage.cachedInputTokens, 0)
    return
      (Double(fresh) * input + Double(usage.cachedInputTokens) * cachedInput
      + Double(usage.outputTokens) * output) / 1_000_000
  }
}

/// The three 0.3 request options the benchmark can switch on. All off by
/// default, so a run without switches sends the same requests as 0.2.
public struct ToolListingOptions: Sendable, Hashable {
  /// `--non-strict-tools`: function tools are sent with `"strict": false`.
  public var nonStrictTools: Bool
  /// `--keep-tools-listed`: a tool-free step still lists `tools`, with `tool_choice: "none"`.
  public var keepToolsListed: Bool
  /// `--remove-uncallable-tools`: a narrowed step lists only the callable tools.
  public var removeUncallableTools: Bool

  public init(
    nonStrictTools: Bool = false,
    keepToolsListed: Bool = false,
    removeUncallableTools: Bool = false
  ) {
    self.nonStrictTools = nonStrictTools
    self.keepToolsListed = keepToolsListed
    self.removeUncallableTools = removeUncallableTools
  }

  /// The package's options for the request-building side.
  func apply(to options: inout OpenAIRequestOptions) {
    options.strictFunctionTools = !nonStrictTools
    options.listsToolsOnToolFreeSteps = keepToolsListed
    options.removesUncallableTools = removeUncallableTools
  }

  /// One header line naming the options in force, so a pasted table says
  /// which configuration produced it.
  public var headerLine: String {
    let strict = "strictFunctionTools=\(!nonStrictTools)"
    let listed = "listsToolsOnToolFreeSteps=\(keepToolsListed)"
    let removed = "removesUncallableTools=\(removeUncallableTools)"
    let isDefault = self == ToolListingOptions()
    return "Tool options: \(strict), \(listed), \(removed)" + (isDefault ? " (defaults)" : "")
  }
}

/// Builds the model the way an app would: ONCE, with one step policy and
/// one price, so every scenario shares one executor (and one URLSession).
public enum BenchmarkModel {
  public static func make(
    id: String,
    auth: AuthMode,
    effort: OpenAIReasoning.Effort? = nil,
    price: TokenPrice?,
    store: TurnStore,
    toolOptions: ToolListingOptions = ToolListingOptions(),
    transport: (any OpenAIHTTPTransport)? = nil
  ) -> OpenAILanguageModel {
    var options = OpenAIRequestOptions(
      stepPolicy: BenchmarkPolicy.make(store: store),
      pricing: price.map { price in OpenAIPricing { _, usage in price.cost(of: usage) } }
    )
    toolOptions.apply(to: &options)
    return OpenAILanguageModel(
      name: id,
      auth: auth,
      reasoning: effort.map(OpenAIReasoning.effort),
      transport: transport,
      requestOptions: options
    )
  }
}

/// The outcome of one scenario run.
public struct ScenarioResult: Sendable {
  public var scenario: String
  public var category: ScenarioCategory
  public var run: Int
  /// Why the run stopped early (a request failed), already safe to print.
  public var error: String?
  /// The failure stops the whole benchmark (a refused key, no quota, a
  /// wrong model id): later scenarios would fail the same way.
  public var fatal: Bool
  /// Each check's label and, when it failed, why.
  public var checks: [(label: String, failure: String?)]
  public var record: RunRecord
  /// What the policy decided per step, per turn.
  public var policySteps: [[PolicyStep]]
  /// Wall-clock time of each `respond` call.
  public var turnLatencies: [Duration]
  public var inputTokens: Int
  public var cachedInputTokens: Int
  public var outputTokens: Int
  public var reasoningTokens: Int
  /// The package's reported cost (every priced step); `nil` without a price.
  public var cost: Double?

  public var passed: Bool { error == nil && checks.allSatisfy { $0.failure == nil } }
  public var failedChecks: [String] {
    checks.compactMap { check in check.failure.map { "\(check.label): \($0)" } }
  }
}

/// Runs scenarios against one model, sequentially.
public struct BenchmarkRunner: Sendable {
  public let model: OpenAILanguageModel
  public let store: TurnStore
  public let priced: Bool

  public init(model: OpenAILanguageModel, store: TurnStore, priced: Bool) {
    self.model = model
    self.store = store
    self.priced = priced
  }

  /// One conversation: a fresh session and world, every turn in order.
  public func run(_ scenario: Scenario, run: Int) async -> ScenarioResult {
    let world = WorldState(options: scenario.world)
    let session = LanguageModelSession(
      model: model,
      tools: ToolCatalog.tools(world: world),
      instructions: BenchmarkInstructions.text
    )
    let conversation = "\(scenario.name)#\(run)"
    var replies: [String] = []
    var latencies: [Duration] = []
    var steps: [[PolicyStep]] = []
    var failure: String?
    var fatal = false
    let clock = ContinuousClock()

    for (index, prompt) in scenario.turns.enumerated() {
      let turn = "\(conversation)/\(index)"
      store.begin(turn, rules: scenario.rules)
      let metadata: [String: any ConvertibleToGeneratedContent] = [
        // Selects this turn's rules for the one long-lived policy.
        TurnStore.metadataKey: turn,
        // Every scenario shares the instructions and the tools list, so one
        // cache key lets OpenAI's prompt cache serve that prefix.
        OpenAIRequestMetadata.promptCacheKey: "agent-benchmark",
      ]
      let start = clock.now
      do {
        let response = try await session.respond(to: prompt, metadata: metadata)
        replies.append(response.content)
      } catch {
        failure = ErrorSummary.describe(error)
        fatal = ErrorSummary.isFatal(error)
      }
      latencies.append(start.duration(to: clock.now))
      steps.append(store.end(turn))
      if failure != nil { break }
    }

    let record = RunRecord(transcript: session.transcript, replies: replies)
    let checks: [(label: String, failure: String?)] =
      failure == nil ? scenario.checks.map { ($0.label, $0.failure(in: record)) } : []
    let usage = session.usage
    return ScenarioResult(
      scenario: scenario.name,
      category: scenario.category,
      run: run,
      error: failure,
      fatal: fatal,
      checks: checks,
      record: record,
      policySteps: steps,
      turnLatencies: latencies,
      inputTokens: usage.input.totalTokenCount,
      cachedInputTokens: usage.input.cachedTokenCount,
      outputTokens: usage.output.totalTokenCount,
      reasoningTokens: usage.output.reasoningTokenCount,
      cost: priced ? OpenAIUsageMetadata.totalCost(in: session.transcript) : nil
    )
  }
}

/// Error text safe to print: the kind of failure and OpenAI's status and
/// code, never the upstream message (a 401 message can echo part of a key).
public enum ErrorSummary {
  public static func describe(_ error: any Error) -> String {
    if let error = error as? OpenAIError { return describe(error) }
    if let error = error as? LanguageModelError {
      let kind =
        switch error {
        case .contextSizeExceeded: "context size exceeded"
        case .rateLimited: "rate limited"
        case .guardrailViolation: "guardrail violation"
        case .refusal: "refusal"
        case .unsupportedCapability: "unsupported capability"
        case .unsupportedTranscriptContent: "unsupported transcript content"
        case .unsupportedGenerationGuide: "unsupported generation guide"
        case .unsupportedLanguageOrLocale: "unsupported language or locale"
        case .timeout: "timeout"
        @unknown default: "model error"
        }
      return kind + (error.openAIStatusCode.map { " (HTTP \($0))" } ?? "")
    }
    if error is CancellationError { return "cancelled" }
    return "\(type(of: error))"
  }

  static func describe(_ error: OpenAIError) -> String {
    let kind =
      switch error {
      case .missingOrInvalidCredential: "the API key was refused"
      case .insufficientCredits: "insufficient quota or billing"
      case .unsupportedCapability: "unsupported capability"
      case .invalidEndpoint: "invalid endpoint"
      case .http: "HTTP error"
      case .emptyStream: "empty stream"
      case .notFound: "not found (check the model id)"
      case .permission: "permission denied"
      case .upstream: "upstream error"
      case .refusal: "refusal"
      case .incomplete: "incomplete response"
      }
    var parts = [kind]
    if let status = error.details?.statusCode { parts.append("HTTP \(status)") }
    if let code = error.details?.code { parts.append(code) }
    return parts.joined(separator: ", ")
  }

  /// Failures no later scenario can recover from: stop the run.
  public static func isFatal(_ error: any Error) -> Bool {
    guard let error = error as? OpenAIError else { return false }
    switch error {
    case .missingOrInvalidCredential, .insufficientCredits, .invalidEndpoint, .notFound:
      return true
    default:
      return false
    }
  }
}
