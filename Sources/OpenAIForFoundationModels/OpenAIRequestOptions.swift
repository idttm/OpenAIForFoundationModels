import Foundation
import FoundationModels
import OpenAIAPI

/// How an ``OpenAILanguageModel`` shapes and sends its requests: retries, a
/// per-step policy, a host price for usage, reasoning summaries, and how
/// function tools are listed.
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
  /// Whether function tools are sent as strict tools. Default `true`: every
  /// function tool carries `"strict": true`, and its parameter schema is
  /// rewritten for strict mode (every optional property becomes nullable and
  /// is listed in `required`, every object gets
  /// `"additionalProperties": false`), so the model writes every optional
  /// argument, as `null` when it has no value.
  ///
  /// `false` sends `"strict": false` and the parameter schema as the tool
  /// declares it: optional properties stay optional (not nullable, not
  /// `required`), and `additionalProperties` appears only where the
  /// declaration has it. The tool definitions are smaller and the model may
  /// leave optional arguments out; OpenAI no longer guarantees that the
  /// arguments match the schema, and Foundation Models still decodes them
  /// into the tool's `Arguments` (an argument that does not decode fails the
  /// tool call). Structured Outputs (`text.format`) stay strict either way.
  public var strictFunctionTools: Bool
  /// Whether a request whose step may call no tool still lists the tools.
  /// Default `false`: a step decided as ``OpenAIStepDecision/Tools/none``
  /// (or ``OpenAIStepDecision/Tools/only(_:)`` with nothing callable left)
  /// sends neither `tools` nor `tool_choice`. Tools are part of the prompt
  /// OpenAI caches, so that request no longer shares the earlier steps'
  /// prefix and its input is billed largely uncached.
  ///
  /// `true` sends the same `tools` (every enabled function tool and built-in
  /// tool) and `parallel_tool_calls` as a step with ``OpenAIStepDecision/Tools/all``,
  /// with `tool_choice: "none"`: the prefix stays cacheable and the model
  /// still cannot call a tool. A step's own ``OpenAIStepDecision/toolChoice``
  /// is ignored on such a request. When the model cannot take function tools
  /// (or a tool cannot be converted), the request sends no tools, as with
  /// `false`.
  public var listsToolsOnToolFreeSteps: Bool
  /// How a step decided as ``OpenAIStepDecision/Tools/only(_:)`` narrows the
  /// callable tools. Default `false`: every enabled tool stays listed in
  /// `tools` and calls are restricted with
  /// `tool_choice: {"type": "allowed_tools", …}`, so the request's prefix
  /// (and OpenAI's prompt cache) is the same from step to step.
  ///
  /// `true` lists only the callable function tools (and built-in tools) in
  /// `tools` and sends no `allowed_tools`: the model never sees a tool it
  /// may not call, which helps a small model that otherwise keeps reaching
  /// for one, but every change of the callable set changes the prompt
  /// prefix, so such a request reuses less of OpenAI's prompt cache.
  /// `tool_choice` is then sent as with every tool callable:
  /// ``OpenAIStepDecision/ToolChoice/fromGenerationOptions`` follows
  /// `GenerationOptions.toolCallingMode`, and a named function that is not
  /// callable falls back to it.
  public var removesUncallableTools: Bool
  /// Size, format and `detail` of image input. Default
  /// ``OpenAIImageEncoding/default``: long edge at most 1568 px, JPEG at 0.8
  /// for photos and large images, PNG for small ones, each image encoded once
  /// and cached. ``OpenAIImageEncoding/original`` sends full-size PNG.
  public var images: OpenAIImageEncoding

  public init(
    retry: OpenAIRetryPolicy = .default,
    stepPolicy: OpenAIStepPolicy? = nil,
    pricing: OpenAIPricing? = nil,
    reasoningSummary: OpenAIReasoning.Summary? = nil,
    strictFunctionTools: Bool = true,
    listsToolsOnToolFreeSteps: Bool = false,
    removesUncallableTools: Bool = false,
    images: OpenAIImageEncoding = .default
  ) {
    self.retry = retry
    self.stepPolicy = stepPolicy
    self.pricing = pricing
    self.reasoningSummary = reasoningSummary
    self.strictFunctionTools = strictFunctionTools
    self.listsToolsOnToolFreeSteps = listsToolsOnToolFreeSteps
    self.removesUncallableTools = removesUncallableTools
    self.images = images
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
