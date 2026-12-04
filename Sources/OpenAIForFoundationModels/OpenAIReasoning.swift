import Foundation
import OpenAIAPI
import Synchronization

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
/// reasoning) or a replayed reasoning item, the request is sent again with
/// them corrected from the error (the nearest effort OpenAI lists as
/// supported, or without the rejected setting or items), at most two
/// different corrections per request; the executor remembers the rejected
/// settings for later requests.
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

// MARK: - Corrections of rejected reasoning settings

/// Corrects a request whose reasoning settings, or replayed reasoning items,
/// OpenAI rejected with a 400, so it can be sent again. The executor applies
/// at most two corrections per request, each of a different ``Kind``, and
/// remembers what the model rejected (``LearnedReasoningLimits``).
enum ReasoningCompatibility {
  enum Kind: Hashable, Sendable {
    /// `reasoning.summary` rejected (e.g. an unverified organization).
    case summary
    /// `include` / encrypted reasoning not supported by the model: sent
    /// without `include` and without `reasoning`.
    case include
    /// A `reasoning.effort` value rejected.
    case effort
    /// `reasoning` itself not supported by the model.
    case reasoning
    /// A replayed reasoning item or item id rejected: every reasoning item
    /// is removed and `fc_` / `msg_` ids are stripped.
    case replay
  }

  struct Correction {
    var kind: Kind
    var request: ResponseRequest
    /// For ``Kind/effort``: the efforts OpenAI listed as supported.
    var supportedEfforts: [OpenAIReasoning.Effort] = []
    /// For ``Kind/effort``: the effort OpenAI rejected.
    var rejectedEffort: OpenAIReasoning.Effort?
  }

  /// `request` with the rejected setting corrected, or `nil` when `error` is
  /// not such a rejection (or nothing is left to correct).
  static func adjusted(
    _ request: ResponseRequest,
    after error: any Error,
    model: OpenAIModel
  ) -> ResponseRequest? {
    correction(for: request, after: error, model: model)?.request
  }

  static func correction(
    for request: ResponseRequest,
    after error: any Error,
    model: OpenAIModel
  ) -> Correction? {
    guard let api = error as? APIError,
      api.statusCode == 400 || (api.statusCode == nil && api.kind == .invalidRequest)
    else { return nil }

    let param = (api.param ?? "").lowercased()
    let code = (api.code ?? "").lowercased()
    let message = api.message.lowercased()
    let mentionsEncrypted =
      message.contains("encrypted content") || message.contains("encrypted_content")
    let modelRejects =
      message.contains("not supported with this model")
      || message.contains("not supported for this model")
      || message.contains("is not supported with")
    var adjusted = request

    // The model takes no encrypted reasoning: it is not a reasoning model.
    if param == "include" || (mentionsEncrypted && modelRejects) {
      guard request.include != nil || request.reasoning != nil else { return nil }
      adjusted.include = nil
      adjusted.reasoning = nil
      return Correction(kind: .include, request: adjusted)
    }

    // A replayed reasoning item or item id OpenAI cannot use.
    if namesReplayItem(api.message) || param.hasPrefix("input") || mentionsEncrypted {
      guard hasReplay(request.input) else { return nil }
      adjusted.input = strippingReplay(request.input)
      return Correction(kind: .replay, request: adjusted)
    }

    if param.hasPrefix("reasoning.summary") || message.contains("reasoning.summary")
      || message.contains("reasoning summar")
    {
      guard request.reasoning?.summary != nil else { return nil }
      adjusted.reasoning?.summary = nil
      if adjusted.reasoning?.effort == nil { adjusted.reasoning = nil }
      return Correction(kind: .summary, request: adjusted)
    }

    guard
      param.hasPrefix("reasoning") || message.contains("reasoning.effort")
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
        return Correction(kind: .effort, request: adjusted, rejectedEffort: effort)
      }
      let replacement = ReasoningPolicy.clamp(effort, supported: candidates)
      guard replacement != effort else { return nil }
      adjusted.reasoning?.effort = ReasoningPolicy.wire(replacement)
      return Correction(
        kind: .effort,
        request: adjusted,
        supportedEfforts: listed,
        rejectedEffort: effort
      )
    }

    // The parameter itself is not taken by this model.
    adjusted.reasoning = nil
    adjusted.include = nil
    return Correction(kind: .reasoning, request: adjusted)
  }

  /// Whether OpenAI's message names a Responses item id (`rs_…`, `fc_…`,
  /// `msg_…`).
  static func namesReplayItem(_ message: String) -> Bool {
    message.range(of: #"\b(rs|fc|msg)_[A-Za-z0-9]"#, options: .regularExpression) != nil
  }

  private static func hasReplay(_ input: [ResponseInputItem]) -> Bool {
    input.contains { item in
      switch item {
      case .reasoning, .outputMessage: return true
      case .functionCall(let id, _, _, _): return id != nil
      default: return false
      }
    }
  }

  /// `input` with every reasoning item removed and `fc_` / `msg_` ids
  /// stripped: the plain form OpenAI always accepts.
  static func strippingReplay(_ input: [ResponseInputItem]) -> [ResponseInputItem] {
    input.compactMap { item in
      switch item {
      case .reasoning:
        return nil
      case .functionCall(_, let callID, let name, let arguments):
        return .functionCall(id: nil, callID: callID, name: name, arguments: arguments)
      case .outputMessage(_, let text):
        return .assistant(text)
      default:
        return item
      }
    }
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

// MARK: - What the model rejected

/// The reasoning settings this executor's model rejected, so later requests
/// (the next tool round, the next turn) are built without them instead of
/// paying a 400 each time.
final class LearnedReasoningLimits: Sendable {
  private struct State: Sendable {
    var dropsReasoning = false
    var dropsInclude = false
    var dropsSummary = false
    var supportedEfforts: [OpenAIReasoning.Effort]?
    var rejectedEfforts: Set<OpenAIReasoning.Effort> = []
  }

  private let state = Mutex(State())

  func record(_ correction: ReasoningCompatibility.Correction) {
    state.withLock { state in
      switch correction.kind {
      case .summary:
        state.dropsSummary = true
      case .include:
        state.dropsInclude = true
        state.dropsReasoning = true
      case .reasoning:
        state.dropsReasoning = true
      case .effort:
        if !correction.supportedEfforts.isEmpty {
          state.supportedEfforts = correction.supportedEfforts
        }
        if let rejected = correction.rejectedEffort {
          state.rejectedEfforts.insert(rejected)
        }
      case .replay:
        break
      }
    }
  }

  /// `request` without the settings the model rejected before.
  func apply(to request: inout ResponseRequest, model: OpenAIModel) {
    let learned = state.withLock { $0 }
    if learned.dropsReasoning {
      request.reasoning = nil
      request.include = nil
    }
    if learned.dropsInclude { request.include = nil }
    if learned.dropsSummary, request.reasoning != nil {
      request.reasoning?.summary = nil
      if request.reasoning?.effort == nil { request.reasoning = nil }
    }
    guard let current = request.reasoning?.effort,
      let effort = OpenAIReasoning.Effort(rawValue: current.rawValue)
    else { return }
    var allowed =
      learned.supportedEfforts ?? model.reasoning?.supportedEfforts
      ?? OpenAIReasoning.Effort.allCases
    allowed.removeAll { learned.rejectedEfforts.contains($0) }
    guard !allowed.contains(effort) else { return }
    if allowed.isEmpty {
      request.reasoning?.effort = nil
      if request.reasoning?.summary == nil { request.reasoning = nil }
    } else {
      request.reasoning?.effort = ReasoningPolicy.wire(
        ReasoningPolicy.clamp(effort, supported: allowed))
    }
  }
}
