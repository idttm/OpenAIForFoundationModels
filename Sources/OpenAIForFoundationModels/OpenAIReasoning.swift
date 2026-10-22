import Foundation
import OpenAIAPI

/// Reasoning configuration exposed by ``OpenAILanguageModel``.
///
/// Which effort a request sends, highest priority first:
/// 1. ``OpenAIRequestMetadata/reasoningEffort`` on the request;
/// 2. the model's fixed `reasoning:`;
/// 3. a Foundation Models `ContextOptions.reasoningLevel` hint (`.light` →
///    `low`, `.moderate` → `medium`, `.deep` → `high`, `.custom("<effort>")`);
/// 4. the catalog default of `OpenAILanguageModel(catalogModel:)`.
///
/// The effort is clamped to the model's ``OpenAIModel/ReasoningSupport``. On a
/// model without reasoning, only a fixed `reasoning:` with
/// `strictCapabilities` throws (`LanguageModelError.unsupportedCapability`);
/// hints, request efforts and defaults are dropped. When OpenAI still rejects
/// the reasoning settings (an unsupported effort, summary or encrypted
/// reasoning), the request is sent once more with them corrected from the
/// error: the nearest effort OpenAI lists as supported, or without the
/// rejected setting.
public enum OpenAIReasoning: Sendable, Hashable {
  /// `medium` effort.
  case automatic
  case effort(Effort)
  /// `none` effort (clamped up on models that do not take it).
  case disabled

  public enum Effort: String, Sendable, Hashable, CaseIterable, Codable {
    case max
    case xhigh
    case high
    case medium
    case low
    case minimal
    case none
  }

  /// `reasoning.summary`: whether OpenAI returns a summary of the reasoning
  /// (streamed as the transcript's reasoning text). Opt-in through
  /// ``OpenAIRequestOptions/reasoningSummary``; OpenAI requires a verified
  /// organization for summaries.
  public enum Summary: String, Sendable, Hashable, CaseIterable, Codable {
    case auto
    case concise
    case detailed
  }
}

enum ReasoningPolicy {
  enum FrameworkReasoningLevel: Sendable, Equatable {
    case none
    case light
    case moderate
    case deep
    case custom(String)
  }

  static func resolve(
    requestEffort: String? = nil,
    fixed: OpenAIReasoning?,
    frameworkLevel: FrameworkReasoningLevel?,
    defaultReasoning: OpenAIReasoning? = nil,
    summary: OpenAIReasoning.Summary? = nil,
    model: OpenAIModel,
    strict: Bool
  ) throws -> ReasoningConfig? {
    let demanded = fixed.flatMap(requestedEffort)
    let requested =
      requestEffort.flatMap(parseEffort)
      ?? demanded
      ?? frameworkLevel.flatMap(frameworkEffort)
      ?? defaultReasoning.flatMap(requestedEffort)

    guard model.capabilities.reasoning else {
      // Only a fixed `reasoning:` on the model value is a demand. Request
      // efforts, framework hints and catalog defaults are dropped quietly.
      if strict, demanded != nil {
        throw ErrorMapper.unsupported(
          .reasoning,
          "\(model.id) does not advertise reasoning support."
        )
      }
      return nil
    }
    guard requested != nil || summary != nil else { return nil }

    let effort = requested.map { clamp($0, supported: model.reasoning?.supportedEfforts) }
    return ReasoningConfig(
      effort: effort.map(wire),
      summary: summary.flatMap { ReasoningConfig.Summary(rawValue: $0.rawValue) }
    )
  }

  /// The supported effort nearest to `effort`: the same, else the next lower
  /// one, else the next higher one.
  static func clamp(
    _ effort: OpenAIReasoning.Effort,
    supported: [OpenAIReasoning.Effort]?
  ) -> OpenAIReasoning.Effort {
    guard let supported, !supported.isEmpty else { return effort }
    if supported.contains(effort) { return effort }

    let order = OpenAIReasoning.Effort.allCases
    guard let index = order.firstIndex(of: effort) else {
      return supported.first ?? .medium
    }
    for candidate in order[index...] where supported.contains(candidate) {
      return candidate
    }
    for candidate in order[..<index].reversed() where supported.contains(candidate) {
      return candidate
    }
    return supported.first ?? .medium
  }

  /// An effort raw value as sent in request metadata (`"off"` / `"disabled"`
  /// mean `none`).
  static func parseEffort(_ raw: String) -> OpenAIReasoning.Effort? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if value == "off" || value == "disabled" { return OpenAIReasoning.Effort.none }
    return OpenAIReasoning.Effort(rawValue: value)
  }

  private static func requestedEffort(
    _ value: OpenAIReasoning
  ) -> OpenAIReasoning.Effort? {
    switch value {
    case .automatic:
      .medium
    case .effort(let effort):
      effort
    case .disabled:
      OpenAIReasoning.Effort.none
    }
  }

  private static func frameworkEffort(
    _ value: FrameworkReasoningLevel
  ) -> OpenAIReasoning.Effort? {
    switch value {
    case .none:
      nil
    case .light:
      .low
    case .moderate:
      .medium
    case .deep:
      .high
    case .custom(let value):
      parseEffort(value)
    }
  }

  static func wire(
    _ effort: OpenAIReasoning.Effort
  ) -> ReasoningConfig.Effort {
    ReasoningConfig.Effort(rawValue: effort.rawValue) ?? .medium
  }
}

// MARK: - One compatibility retry

/// Corrects a request whose reasoning settings OpenAI rejected with a 400,
/// so it can be sent once more.
enum ReasoningCompatibility {
  /// `request` with the rejected reasoning setting corrected, or `nil` when
  /// `error` is not such a rejection (or nothing is left to correct).
  ///
  /// - `reasoning.summary` rejected (e.g. an unverified organization): sent
  ///   without a summary.
  /// - `include` / encrypted reasoning rejected: sent without `include`.
  /// - `reasoning.effort` value rejected: sent with the nearest effort OpenAI
  ///   lists in the error as supported, else the nearest other effort the
  ///   model's ``OpenAIModel/ReasoningSupport`` names, else without one.
  /// - `reasoning` itself rejected ("not supported with this model"): sent
  ///   without `reasoning` and `include`.
  static func adjusted(
    _ request: ResponseRequest,
    after error: any Error,
    model: OpenAIModel
  ) -> ResponseRequest? {
    guard let api = error as? APIError,
      api.statusCode == 400 || (api.statusCode == nil && api.kind == .invalidRequest)
    else { return nil }

    let param = (api.param ?? "").lowercased()
    let code = (api.code ?? "").lowercased()
    let message = api.message.lowercased()
    var adjusted = request

    if param.hasPrefix("reasoning.summary") || message.contains("reasoning.summary")
      || message.contains("reasoning summar")
    {
      guard request.reasoning?.summary != nil else { return nil }
      adjusted.reasoning?.summary = nil
      if adjusted.reasoning?.effort == nil { adjusted.reasoning = nil }
      return adjusted
    }

    if param == "include" || message.contains("encrypted content")
      || message.contains("reasoning.encrypted_content")
    {
      guard request.include != nil else { return nil }
      adjusted.include = nil
      return adjusted
    }

    guard param.hasPrefix("reasoning") || message.contains("reasoning.effort")
      || message.contains("reasoning_effort")
    else { return nil }
    guard let reasoning = request.reasoning else { return nil }

    let isUnsupportedValue = code == "unsupported_value" || message.hasPrefix("unsupported value")
    if isUnsupportedValue, let current = reasoning.effort,
      let effort = OpenAIReasoning.Effort(rawValue: current.rawValue)
    {
      let listed = supportedEfforts(in: api.message)
      var candidates = listed
      if candidates.isEmpty {
        candidates = (model.reasoning?.supportedEfforts ?? OpenAIReasoning.Effort.allCases)
          .filter { $0 != effort }
      }
      guard !candidates.isEmpty else {
        adjusted.reasoning?.effort = nil
        if adjusted.reasoning?.summary == nil { adjusted.reasoning = nil }
        return adjusted
      }
      let replacement = ReasoningPolicy.clamp(effort, supported: candidates)
      guard replacement != effort else { return nil }
      adjusted.reasoning?.effort = ReasoningPolicy.wire(replacement)
      return adjusted
    }

    // The parameter itself is not taken by this model.
    adjusted.reasoning = nil
    adjusted.include = nil
    return adjusted
  }

  /// The efforts quoted after "Supported values are" in OpenAI's message
  /// (`… Supported values are: 'low', 'medium', and 'high'.`).
  static func supportedEfforts(in message: String) -> [OpenAIReasoning.Effort] {
    guard let marker = message.range(of: "supported values", options: [.caseInsensitive]) else {
      return []
    }
    let tail = message[marker.upperBound...]
    var efforts: [OpenAIReasoning.Effort] = []
    var quoted: String?
    for character in tail {
      if character == "'" || character == "\"" {
        if let value = quoted {
          if let effort = OpenAIReasoning.Effort(rawValue: value.lowercased()),
            !efforts.contains(effort)
          {
            efforts.append(effort)
          }
          quoted = nil
        } else {
          quoted = ""
        }
      } else if quoted != nil {
        quoted?.append(character)
      }
    }
    return efforts
  }
}
