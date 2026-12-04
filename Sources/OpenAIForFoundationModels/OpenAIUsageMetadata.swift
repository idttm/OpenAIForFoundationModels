import Foundation
import FoundationModels
import OpenAIAPI

/// The token counts of one model step, as OpenAI reported them.
public struct OpenAIUsage: Hashable, Sendable {
  /// All input tokens, cached ones included (`usage.input_tokens`).
  public var inputTokens: Int
  /// Input tokens served from the prompt cache
  /// (`usage.input_tokens_details.cached_tokens`).
  public var cachedInputTokens: Int
  /// All output tokens, reasoning included (`usage.output_tokens`).
  public var outputTokens: Int
  /// Output tokens spent on reasoning
  /// (`usage.output_tokens_details.reasoning_tokens`).
  public var reasoningTokens: Int

  public init(
    inputTokens: Int,
    cachedInputTokens: Int = 0,
    outputTokens: Int,
    reasoningTokens: Int = 0
  ) {
    self.inputTokens = inputTokens
    self.cachedInputTokens = cachedInputTokens
    self.outputTokens = outputTokens
    self.reasoningTokens = reasoningTokens
  }
}

/// The host's price for a step's usage: OpenAI reports tokens, not money.
///
/// ```swift
/// let pricing = OpenAIPricing { model, usage in
///   guard let price = prices[model] else { return nil }  // unknown: no cost
///   let fresh = usage.inputTokens - usage.cachedInputTokens
///   return (Double(fresh) * price.input + Double(usage.cachedInputTokens) * price.cached
///     + Double(usage.outputTokens) * price.output) / 1_000_000
/// }
/// ```
///
/// `model` is the id the request named (the ``OpenAIModel/id`` of the
/// language model), not the dated snapshot OpenAI may report as having served
/// it (that one is ``OpenAIUsageMetadata/model``). The closure runs once per
/// step, synchronously on the executor's task; keep it cheap and free of I/O.
/// Two values are equal only when created by the same `init`, so create one
/// and reuse it (it is part of the executor configuration).
public struct OpenAIPricing: Hashable, Sendable {
  private let identity: UUID
  private let price: @Sendable (_ model: String, _ usage: OpenAIUsage) -> Double?

  public init(_ price: @escaping @Sendable (_ model: String, _ usage: OpenAIUsage) -> Double?) {
    self.identity = UUID()
    self.price = price
  }

  /// The cost of `usage` on `model`, or `nil` when the host has no price.
  public func cost(model: String, usage: OpenAIUsage) -> Double? {
    guard let value = price(model, usage), value.isFinite else { return nil }
    return value
  }

  public static func == (lhs: OpenAIPricing, rhs: OpenAIPricing) -> Bool {
    lhs.identity == rhs.identity
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(identity)
  }
}

/// Keys and helpers for the usage, cost and routing details this package
/// reports through Foundation Models.
///
/// How Foundation Models accounts usage (iOS / macOS 27 SDK):
/// - every model step (each tool round and the answer) sends its tokens once,
///   with `updateUsage`, on the step's entry: the tool-calls entry for a tool
///   round, the response entry otherwise;
/// - `session.usage` sums **token counts** over every step of the session;
///   its `metadata` stays empty (the framework does not merge it);
/// - `response.usage` (what `respond(…)` returns) is the usage of the **last**
///   step of that turn: tokens and metadata alike.
///
/// So every step reports its own figures, and the last step of a turn also
/// carries the running total of the turn:
///
/// ```swift
/// let response = try await session.respond(to: "…")   // may run tool rounds
/// let turn = OpenAIUsageMetadata.costOfTurn(from: response.usage)  // all rounds
/// let spent = OpenAIUsageMetadata.totalCost(in: session.transcript)  // session
/// ```
///
/// Costs exist only with ``OpenAIRequestOptions/pricing``. Each step's
/// figures are also recorded on the transcript (on the step's first
/// `Transcript.ToolCall`, or on its `Transcript.Response`), which is what
/// ``totalCost(in:)`` sums. Trimming the transcript removes those records.
public enum OpenAIUsageMetadata {
  /// This step's cost from ``OpenAIPricing`` (`Double`).
  public static let cost = "openai.cost"
  /// Cost of the whole turn so far: every tool round since the last prompt,
  /// including this step (`Double`). On `response.usage` this is the turn total.
  public static let turnCost = "openai.turn_cost"
  /// The model OpenAI reports as having served this step (`String`).
  public static let model = "openai.model"
  /// The Responses API id of this step (`String`).
  public static let responseID = "openai.response_id"
  /// HTTP attempts this step took (`Int`), present only when it was retried
  /// (see ``OpenAIRetryPolicy``); absent means one attempt.
  public static let attempts = "openai.attempts"
  /// `usage.input_tokens` of this step (`Int`).
  public static let inputTokens = "openai.usage.input_tokens"
  /// `usage.input_tokens_details.cached_tokens` of this step (`Int`).
  public static let cachedTokens = "openai.usage.cached_tokens"
  /// `usage.output_tokens` of this step (`Int`).
  public static let outputTokens = "openai.usage.output_tokens"
  /// `usage.output_tokens_details.reasoning_tokens` of this step (`Int`).
  public static let reasoningTokens = "openai.usage.reasoning_tokens"
  /// `usage.total_tokens` of this step (`Int`).
  public static let totalTokens = "openai.usage.total_tokens"
  /// The sources this step's answer cites (hosted web search), one per URL
  /// in order of first appearance: an array of objects with `url`, and
  /// `title`, `start_index`, `end_index` (``OpenAICitation/range``, in
  /// Unicode scalars of the whole answer), `raw_start_index`,
  /// `raw_end_index` and `text_part_index` (OpenAI's own offsets and their
  /// text part) when there are any. Absent when
  /// the answer cites nothing. Read it with `citations(from:)`. Recorded like
  /// the token counts: on the step's entry metadata and its usage metadata.
  public static let citations = "openai.citations"

  /// The citations of the step `usage` belongs to (``citations``).
  public static func citations(from usage: LanguageModelSession.Usage) -> [OpenAICitation] {
    citations(from: usage.metadata)
  }

  /// The citations recorded in an entry's `metadata`, such as a
  /// `Transcript.Response`'s (``citations``).
  public static func citations(from metadata: [String: GeneratedContent]) -> [OpenAICitation] {
    guard let content = metadata[Self.citations], case .array(let elements) = content.kind else {
      return []
    }
    return elements.compactMap { element in
      guard case .structure(let properties, _) = element.kind,
        case .string(let url)? = properties["url"]?.kind
      else { return nil }
      var title: String?
      if case .string(let text)? = properties["title"]?.kind { title = text }
      var range: Range<Int>?
      if case .number(let start)? = properties["start_index"]?.kind,
        case .number(let end)? = properties["end_index"]?.kind,
        let lower = Int(exactly: start), let upper = Int(exactly: end), lower <= upper
      {
        range = lower..<upper
      }
      return OpenAICitation(
        url: url,
        title: title,
        range: range,
        startIndex: integer(properties["raw_start_index"]),
        endIndex: integer(properties["raw_end_index"]),
        textPartIndex: integer(properties["text_part_index"])
      )
    }
  }

  private static func integer(_ content: GeneratedContent?) -> Int? {
    guard case .number(let value)? = content?.kind else { return nil }
    return Int(exactly: value)
  }

  /// `citations` as the metadata value stored under ``citations``.
  static func content(of citations: [OpenAICitation]) -> GeneratedContent {
    GeneratedContent(
      kind: .array(
        citations.map { citation in
          var properties: [String: GeneratedContent] = ["url": GeneratedContent(citation.url)]
          var keys = ["url"]
          if let title = citation.title {
            properties["title"] = GeneratedContent(title)
            keys.append("title")
          }
          if let range = citation.range {
            properties["start_index"] = GeneratedContent(range.lowerBound)
            properties["end_index"] = GeneratedContent(range.upperBound)
            keys += ["start_index", "end_index"]
          }
          let raw: [(String, Int?)] = [
            ("raw_start_index", citation.startIndex),
            ("raw_end_index", citation.endIndex),
            ("text_part_index", citation.textPartIndex),
          ]
          for case (let key, let value?) in raw {
            properties[key] = GeneratedContent(value)
            keys.append(key)
          }
          return GeneratedContent(kind: .structure(properties: properties, orderedKeys: keys))
        }
      )
    )
  }

  /// HTTP attempts of the step `usage` belongs to (1 when it was not retried).
  public static func attempts(from usage: LanguageModelSession.Usage) -> Int {
    number(usage.metadata[Self.attempts]).map { Int($0) } ?? 1
  }

  /// The cost of the turn a response belongs to, summed over all its tool
  /// rounds. `nil` when no step of it was priced.
  public static func costOfTurn(from usage: LanguageModelSession.Usage) -> Double? {
    number(usage.metadata[Self.turnCost]) ?? number(usage.metadata[Self.cost])
  }

  /// The cost of every step recorded in `transcript`: the session total for
  /// an untrimmed session transcript.
  public static func totalCost(in transcript: Transcript) -> Double {
    stepCosts(in: transcript).reduce(0, +)
  }

  /// Cost already spent in the current turn: the steps after the last prompt.
  static func priorTurnCost(in transcript: Transcript) -> Double {
    let entries = Array(transcript)
    let start = entries.lastIndex { entry in
      if case .prompt = entry { return true }
      return false
    }
    let first = start.map { $0 + 1 } ?? entries.startIndex
    return stepCosts(in: entries[first...]).reduce(0, +)
  }

  private static func stepCosts(in entries: some Sequence<Transcript.Entry>) -> [Double] {
    var costs: [Double] = []
    for entry in entries {
      switch entry {
      case .response(let response):
        if let value = number(response.metadata[Self.cost]) { costs.append(value) }
      case .toolCalls(let calls):
        for call in calls {
          if let value = number(call.metadata[Self.cost]) { costs.append(value) }
        }
      default:
        break
      }
    }
    return costs
  }

  private static func number(_ content: GeneratedContent?) -> Double? {
    guard let content else { return nil }
    switch content.kind {
    case .number(let value): return value
    case .string(let text): return Double(text)
    default: return nil
    }
  }
}
