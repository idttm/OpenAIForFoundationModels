import Foundation
import FoundationModels
import OpenAIAPI

/// How an ``OpenAILanguageModel`` shapes and sends its requests: retries, a
/// per-step policy, a host price for usage, and reasoning summaries.
///
/// ```swift
/// // Created once and reused: policies and prices are equal only by
/// // identity, so a new value per call would mean a new executor per call.
/// let pricing = OpenAIPricing { model, usage in myPrices.cost(model, usage) }
/// let options = OpenAIRequestOptions(stepPolicy: policy, pricing: pricing)
///
/// let model = OpenAILanguageModel(
///   name: "gpt-6-luna",
///   auth: .apiKey(key),
///   requestOptions: options
/// )
/// // One conversation reuses OpenAI's prompt cache:
/// try await session.respond(
///   to: "…",
///   metadata: [OpenAIRequestMetadata.promptCacheKey: conversationID]
/// )
/// ```
///
/// The options are part of the executor configuration, so keep one value per
/// model setup. A value that changes per conversation or per turn (the cache
/// key, the effort, per-turn policy state) is better sent per request through
/// ``OpenAIRequestMetadata``, so every conversation shares one executor.
public struct OpenAIRequestOptions: Hashable, Sendable {
  /// Retries before any content reached the session. Default: two retries.
  public var retry: OpenAIRetryPolicy
  /// Decides, per model request, the tools offered, `tool_choice`,
  /// `parallel_tool_calls` and a one-off instruction. `nil` (default): every
  /// request of a turn is built the same way.
  public var stepPolicy: OpenAIStepPolicy?
  /// Prices each step's usage; the result is reported as
  /// ``OpenAIUsageMetadata/cost`` and ``OpenAIUsageMetadata/turnCost``.
  /// `nil` (default): no cost is reported.
  public var pricing: OpenAIPricing?
  /// `reasoning.summary` sent with reasoning requests. `nil` (default) sends
  /// none: OpenAI only returns summaries to verified organizations, and an
  /// unverified one may be refused.
  public var reasoningSummary: OpenAIReasoning.Summary?

  public init(
    retry: OpenAIRetryPolicy = .default,
    stepPolicy: OpenAIStepPolicy? = nil,
    pricing: OpenAIPricing? = nil,
    reasoningSummary: OpenAIReasoning.Summary? = nil
  ) {
    self.retry = retry
    self.stepPolicy = stepPolicy
    self.pricing = pricing
    self.reasoningSummary = reasoningSummary
  }

  public static let `default` = OpenAIRequestOptions()
}

/// Per-request options, passed as `metadata:` to `respond` / `streamResponse`
/// (Foundation Models hands them to the executor as the request's metadata).
/// Values are strings; blank values are ignored.
///
/// ```swift
/// try await session.respond(
///   to: prompt,
///   metadata: [
///     OpenAIRequestMetadata.promptCacheKey: conversationID,
///     OpenAIRequestMetadata.reasoningEffort: "low",
///   ]
/// )
/// ```
public enum OpenAIRequestMetadata {
  /// `prompt_cache_key` for this request: the host's id for one conversation,
  /// so its requests reuse OpenAI's prompt cache. Overrides the model's
  /// `promptCacheKey:`.
  public static let promptCacheKey = "openai.prompt_cache_key"
  /// `safety_identifier` for this request (a stable, hashed end-user id).
  /// Overrides the model's `safetyIdentifier:`.
  public static let safetyIdentifier = "openai.safety_identifier"
  /// `reasoning.effort` for this request: an ``OpenAIReasoning/Effort`` raw
  /// value (`"none"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`,
  /// `"max"`). Wins over the model's `reasoning:` and over a
  /// `ContextOptions.reasoningLevel` hint; clamped to the model's supported
  /// efforts, and ignored on a model without reasoning.
  public static let reasoningEffort = "openai.reasoning_effort"

  /// A non-blank string stored under `key`, trimmed.
  static func string(_ key: String, in metadata: [String: GeneratedContent]) -> String? {
    guard let content = metadata[key], case .string(let raw) = content.kind else { return nil }
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
  }

  /// Every entry whose value is a string, unchanged; other values are left out.
  static func strings(in metadata: [String: GeneratedContent]) -> [String: String] {
    metadata.compactMapValues { content in
      guard case .string(let value) = content.kind else { return nil }
      return value
    }
  }
}
