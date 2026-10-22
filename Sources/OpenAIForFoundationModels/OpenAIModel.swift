import Foundation
import OpenAIAPI

/// OpenAI model identity plus the bridge's capability profile.
///
/// OpenAI's `/v1/models` endpoint does not publish a feature matrix, so
/// capabilities come from the model id:
/// - a documented family (`gpt-6*`, `gpt-5*`, `gpt-4.1*`, `gpt-4o*`,
///   `gpt-4`, `o1`/`o3`/`o4*`) gets that family's capabilities;
/// - an id for a non-chat surface (embeddings, audio, images, moderation,
///   realtime, …) gets ``Capabilities/unknown``;
/// - any other id gets ``Capabilities/permissiveUnknown``: tools, structured
///   output, images, reasoning and web search are sent and OpenAI decides, so
///   a model newer than this table works without a package update.
///
/// Capabilities you pass explicitly are authoritative: with
/// `strictCapabilities`, a request that needs one they lack throws before any
/// network call.
public struct OpenAIModel: Sendable, Hashable, Identifiable {
  public let id: String
  public let name: String
  public let owner: String?
  public let createdAt: Date?
  public let capabilities: Capabilities
  public let reasoning: ReasoningSupport?
  public let isCatalogBacked: Bool

  public init(
    id: String,
    name: String? = nil,
    owner: String? = nil,
    createdAt: Date? = nil,
    capabilities: Capabilities? = nil,
    reasoning: ReasoningSupport? = nil,
    isCatalogBacked: Bool = false
  ) {
    let inferred = capabilities ?? Capabilities.inferred(for: id)
    self.id = id
    self.name = name ?? id
    self.owner = owner
    self.createdAt = createdAt
    self.capabilities = inferred
    self.reasoning =
      reasoning
      ?? (inferred.reasoning ? ReasoningSupport.inferred(for: id) : nil)
    self.isCatalogBacked = isCatalogBacked
  }

  package init(descriptor: ModelDescriptor) {
    self.init(
      id: descriptor.id,
      owner: descriptor.ownedBy,
      createdAt: descriptor.created.map {
        Date(timeIntervalSince1970: TimeInterval($0))
      },
      isCatalogBacked: true
    )
  }

  public var features: Set<ModelFeature> {
    var result: Set<ModelFeature> = []
    if capabilities.toolCalling { result.insert(.toolCalling) }
    if capabilities.guidedGeneration { result.insert(.guidedGeneration) }
    if capabilities.vision { result.insert(.vision) }
    if capabilities.reasoning { result.insert(.reasoning) }
    if capabilities.sampling { result.insert(.sampling) }
    if capabilities.webSearch { result.insert(.webSearch) }
    return result
  }

  public func supports(_ feature: ModelFeature) -> Bool {
    features.contains(feature)
  }

  public var suggestedReasoning: OpenAIReasoning? {
    guard capabilities.reasoning else { return nil }
    return .effort(reasoning?.defaultEffort ?? .medium)
  }

  public var uiConfiguration: ModelUIConfiguration {
    let available = features
    return ModelUIConfiguration(
      modelID: id,
      displayName: name,
      owner: owner,
      available: available,
      unavailable: Set(ModelFeature.allCases).subtracting(available),
      showReasoningControls: capabilities.reasoning,
      effortOptions: reasoning?.supportedEfforts ?? [],
      defaultEffort: reasoning?.defaultEffort,
      supportsTools: capabilities.toolCalling,
      supportsVision: capabilities.vision,
      supportsGuidedGeneration: capabilities.guidedGeneration,
      supportsWebSearch: capabilities.webSearch,
      suggestedReasoning: suggestedReasoning
    )
  }

  /// Current documented default used by the sample. Apps should make model
  /// selection configurable because model availability is account-dependent.
  public static let `default` = OpenAIModel(
    id: "gpt-5.6",
    name: "GPT-5.6"
  )

  public static let gpt5Mini = OpenAIModel(
    id: "gpt-5-mini",
    name: "GPT-5 mini"
  )

  public struct Capabilities: Sendable, Hashable {
    public var toolCalling: Bool
    public var guidedGeneration: Bool
    public var vision: Bool
    public var reasoning: Bool
    public var sampling: Bool
    public var webSearch: Bool

    public init(
      toolCalling: Bool = false,
      guidedGeneration: Bool = false,
      vision: Bool = false,
      reasoning: Bool = false,
      sampling: Bool = false,
      webSearch: Bool = false
    ) {
      self.toolCalling = toolCalling
      self.guidedGeneration = guidedGeneration
      self.vision = vision
      self.reasoning = reasoning
      self.sampling = sampling
      self.webSearch = webSearch
    }

    /// Nothing advertised. Passed explicitly it is authoritative: with
    /// `strictCapabilities`, tools / reasoning / schemas / images throw.
    /// Inferred only for non-chat surfaces (embeddings, audio, images, …).
    public static let unknown = Capabilities()

    /// What an id outside the documented families gets: tools, structured
    /// output, images, reasoning and web search are sent, and OpenAI decides.
    /// Sampling stays off (`temperature` / `top_p` are not sent), because
    /// OpenAI's reasoning models reject them. A reasoning setting the model
    /// does not take is adjusted once and resent (see ``OpenAIReasoning``).
    public static let permissiveUnknown = Capabilities(
      toolCalling: true,
      guidedGeneration: true,
      vision: true,
      reasoning: true,
      sampling: false,
      webSearch: true
    )

    /// Markers of ids that are not Responses chat models.
    static let nonChatMarkers = [
      "audio", "babbage", "dall-e", "davinci", "embedding", "image", "moderation",
      "realtime", "search-preview", "sora", "speech", "transcribe", "transcription",
      "tts", "whisper",
    ]

    public static func inferred(for id: String) -> Capabilities {
      let value = OpenAIModel.familyID(id)
      guard !nonChatMarkers.contains(where: value.contains) else {
        return .unknown
      }

      let isGPT6 = value.hasPrefix("gpt-6")
      let isGPT5 = value.hasPrefix("gpt-5")
      let isGPT41 = value.hasPrefix("gpt-4.1")
      let isGPT4o = value.hasPrefix("gpt-4o")
      let isGPT4 = value == "gpt-4" || value.hasPrefix("gpt-4-")
      let isOFamily =
        value.hasPrefix("o1")
        || value.hasPrefix("o3")
        || value.hasPrefix("o4")
      guard isGPT6 || isGPT5 || isGPT41 || isGPT4o || isGPT4 || isOFamily else {
        return .permissiveUnknown
      }

      let isReasoning = isOFamily || isGPT5 || isGPT6
      let hasVision =
        isGPT4o
        || isGPT41
        || isGPT5
        || isGPT6
        || value.hasPrefix("o3")
        || value.hasPrefix("o4")

      return Capabilities(
        toolCalling: true,
        guidedGeneration: true,
        vision: hasVision,
        reasoning: isReasoning,
        sampling: !isReasoning,
        webSearch: true
      )
    }
  }

  public struct ReasoningSupport: Sendable, Hashable {
    public var supportedEfforts: [OpenAIReasoning.Effort]
    public var defaultEffort: OpenAIReasoning.Effort

    public init(
      supportedEfforts: [OpenAIReasoning.Effort],
      defaultEffort: OpenAIReasoning.Effort = .medium
    ) {
      self.supportedEfforts = supportedEfforts
      self.defaultEffort = defaultEffort
    }

    /// Every effort; used where a family's set is not documented. A value
    /// the model rejects is corrected once from OpenAI's error and resent.
    public static let defaultForOpenAI = ReasoningSupport(
      supportedEfforts: [.max, .xhigh, .high, .medium, .low, .minimal, .none],
      defaultEffort: .medium
    )

    /// The efforts each model family takes (as OpenAI lists them, October
    /// 2026; a value the model rejects is still corrected once from the
    /// error):
    /// - `gpt-6-astra*`: no `none` and no `minimal`;
    /// - `gpt-6.1-sol*`: no `none` and no `minimal`;
    /// - other `gpt-6*`: no `minimal`;
    /// - `gpt-5`, `gpt-5-mini`, `gpt-5-nano`: `minimal` … `high`;
    /// - `o1` / `o3` / `o4` models: `low` … `high`;
    /// - anything else: ``defaultForOpenAI``.
    public static func inferred(for id: String) -> ReasoningSupport {
      let value = OpenAIModel.familyID(id)
      if value.hasPrefix("gpt-6-astra") || value.hasPrefix("gpt-6.1-sol") {
        return ReasoningSupport(supportedEfforts: [.max, .xhigh, .high, .medium, .low])
      }
      if value.hasPrefix("gpt-6") {
        return ReasoningSupport(supportedEfforts: [.max, .xhigh, .high, .medium, .low, .none])
      }
      if value == "gpt-5" || value.hasPrefix("gpt-5-mini") || value.hasPrefix("gpt-5-nano")
        || value.hasPrefix("gpt-5-20")
      {
        return ReasoningSupport(supportedEfforts: [.high, .medium, .low, .minimal])
      }
      if value.hasPrefix("o1") || value.hasPrefix("o3") || value.hasPrefix("o4") {
        return ReasoningSupport(supportedEfforts: [.high, .medium, .low])
      }
      return .defaultForOpenAI
    }
  }

  /// The lowercased base model of `id`: a fine-tune (`ft:gpt-4o-mini:org::x`)
  /// is inferred as its base model.
  static func familyID(_ id: String) -> String {
    let value = id.lowercased()
    guard value.hasPrefix("ft:") else { return value }
    let base = value.dropFirst(3).split(separator: ":", maxSplits: 1).first
    return base.map(String.init) ?? value
  }
}

extension OpenAIModel: ExpressibleByStringLiteral {
  public init(stringLiteral value: String) {
    self.init(id: value)
  }
}
