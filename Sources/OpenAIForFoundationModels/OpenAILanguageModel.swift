import Foundation
import FoundationModels
import OpenAIAPI

/// Makes an OpenAI model available through Foundation Models'
/// `LanguageModelSession`.
///
/// ```swift
/// let model = OpenAILanguageModel(
///   name: "gpt-6-luna",
///   auth: .apiKey(apiKey),
///   reasoning: .effort(.medium)
/// )
/// let session = LanguageModelSession(model: model)
/// let response = try await session.respond(to: "Plan a weekend in Kyoto.")
/// ```
///
/// Foundation Models keeps one executor (with its `URLSession`) per distinct
/// ``OpenAIExecutor/Configuration``. Build the model once per configuration
/// and reuse it, or reuse the values that have an identity: a new
/// ``OpenAITransportHandle``, ``OpenAIStepPolicy`` or ``OpenAIPricing`` value
/// means a new executor. Per-conversation values belong in
/// ``OpenAIRequestMetadata``.
public struct OpenAILanguageModel: Sendable {
  public let model: OpenAIModel
  public let baseURL: URL
  public let timeout: TimeInterval
  /// Reasoning sent with every request unless the request's
  /// ``OpenAIRequestMetadata/reasoningEffort`` names another.
  public let fixedReasoning: OpenAIReasoning?
  /// Reasoning used when nothing else asks for one; a framework
  /// `reasoningLevel` hint or a request effort overrides it. Set by
  /// ``init(catalogModel:auth:reasoning:applySuggestedReasoning:builtInTools:accountScope:strictCapabilities:storeResponses:safetyIdentifier:promptCacheKey:baseURL:timeout:transport:requestOptions:)``.
  public let defaultReasoning: OpenAIReasoning?
  public let builtInTools: Set<OpenAIBuiltInTool>
  public let accountScope: OpenAIAccountScope?
  public let strictCapabilities: Bool
  public let storeResponses: Bool
  public let safetyIdentifier: String?
  public let promptCacheKey: String?
  /// Custom HTTP transport (scripted tests, host networking); `nil` uses `URLSession`.
  public let transport: OpenAITransportHandle?
  /// Retries, per-step policy, pricing and reasoning summaries.
  public let requestOptions: OpenAIRequestOptions
  let authMode: AuthMode

  public static let defaultBaseURL = URL(string: "https://api.openai.com/v1")!

  /// - Parameters:
  ///   - name: Model identity. An id outside the documented families gets
  ///     ``OpenAIModel/Capabilities/permissiveUnknown``; pass an
  ///     ``OpenAIModel`` with explicit capabilities to restrict it.
  ///   - auth: `.apiKey` for development; `.proxied` for production relays.
  ///   - reasoning: Fixed reasoning for every request (wins over framework
  ///     hints; a request's ``OpenAIRequestMetadata/reasoningEffort`` wins
  ///     over it).
  ///   - builtInTools: OpenAI-hosted tools (web search).
  ///   - accountScope: `OpenAI-Organization` / `OpenAI-Project`.
  ///   - strictCapabilities: When true, a request that needs a capability the
  ///     model's capabilities lack (tools, images, structured output, a fixed
  ///     `reasoning:`) throws `LanguageModelError.unsupportedCapability`
  ///     instead of silently dropping it. Framework reasoning *hints* are
  ///     always dropped quietly.
  ///   - storeResponses: OpenAI's `store`. Default `false`.
  ///   - safetyIdentifier: `safety_identifier` for every request
  ///     (``OpenAIRequestMetadata/safetyIdentifier`` wins).
  ///   - promptCacheKey: `prompt_cache_key` for every request
  ///     (``OpenAIRequestMetadata/promptCacheKey`` wins). Prefer the metadata
  ///     key for per-conversation values: this one is part of the executor
  ///     identity.
  ///   - baseURL: Override for proxies (use with ``AuthMode/proxied``).
  ///   - timeout: `URLSession` request timeout, in seconds.
  ///   - transport: Custom HTTP transport. `nil` (default) uses `URLSession`.
  ///     Pass a scripted transport to run sessions in tests without a network.
  ///     An ``OpenAITransportHandle`` is used as is, so model values built
  ///     with one handle share one executor; any other transport gets a new
  ///     handle.
  ///   - requestOptions: Retries (on by default), a per-step policy, a host
  ///     price for usage, reasoning summaries.
  public init(
    name: OpenAIModel,
    auth: AuthMode,
    reasoning: OpenAIReasoning? = nil,
    builtInTools: Set<OpenAIBuiltInTool> = [],
    accountScope: OpenAIAccountScope? = nil,
    strictCapabilities: Bool = true,
    storeResponses: Bool = false,
    safetyIdentifier: String? = nil,
    promptCacheKey: String? = nil,
    baseURL: URL = OpenAILanguageModel.defaultBaseURL,
    timeout: TimeInterval = 120,
    transport: (any OpenAIHTTPTransport)? = nil,
    requestOptions: OpenAIRequestOptions = .default
  ) {
    self.init(
      model: name,
      auth: auth,
      fixedReasoning: reasoning,
      defaultReasoning: nil,
      builtInTools: builtInTools,
      accountScope: accountScope,
      strictCapabilities: strictCapabilities,
      storeResponses: storeResponses,
      safetyIdentifier: safetyIdentifier,
      promptCacheKey: promptCacheKey,
      baseURL: baseURL,
      timeout: timeout,
      transport: transport.map(OpenAITransportHandle.reusing),
      requestOptions: requestOptions
    )
  }

  public init(
    name: String,
    auth: AuthMode,
    reasoning: OpenAIReasoning? = nil,
    builtInTools: Set<OpenAIBuiltInTool> = [],
    accountScope: OpenAIAccountScope? = nil,
    strictCapabilities: Bool = true,
    storeResponses: Bool = false,
    safetyIdentifier: String? = nil,
    promptCacheKey: String? = nil,
    baseURL: URL = OpenAILanguageModel.defaultBaseURL,
    timeout: TimeInterval = 120,
    transport: (any OpenAIHTTPTransport)? = nil,
    requestOptions: OpenAIRequestOptions = .default
  ) {
    self.init(
      name: OpenAIModel(id: name),
      auth: auth,
      reasoning: reasoning,
      builtInTools: builtInTools,
      accountScope: accountScope,
      strictCapabilities: strictCapabilities,
      storeResponses: storeResponses,
      safetyIdentifier: safetyIdentifier,
      promptCacheKey: promptCacheKey,
      baseURL: baseURL,
      timeout: timeout,
      transport: transport,
      requestOptions: requestOptions
    )
  }

  /// A model from ``OpenAIModelCatalog``.
  ///
  /// - Parameters:
  ///   - reasoning: Fixed reasoning for every request, as in
  ///     ``init(name:auth:reasoning:builtInTools:accountScope:strictCapabilities:storeResponses:safetyIdentifier:promptCacheKey:baseURL:timeout:transport:requestOptions:)``.
  ///   - applySuggestedReasoning: Without `reasoning:`, use the model's
  ///     ``OpenAIModel/suggestedReasoning`` as a *default*: a framework
  ///     `reasoningLevel` hint or a request effort still overrides it.
  public init(
    catalogModel: OpenAIModel,
    auth: AuthMode,
    reasoning: OpenAIReasoning? = nil,
    applySuggestedReasoning: Bool = true,
    builtInTools: Set<OpenAIBuiltInTool> = [],
    accountScope: OpenAIAccountScope? = nil,
    strictCapabilities: Bool = true,
    storeResponses: Bool = false,
    safetyIdentifier: String? = nil,
    promptCacheKey: String? = nil,
    baseURL: URL = OpenAILanguageModel.defaultBaseURL,
    timeout: TimeInterval = 120,
    transport: (any OpenAIHTTPTransport)? = nil,
    requestOptions: OpenAIRequestOptions = .default
  ) {
    self.init(
      model: catalogModel,
      auth: auth,
      fixedReasoning: reasoning,
      defaultReasoning: reasoning == nil && applySuggestedReasoning
        ? catalogModel.suggestedReasoning : nil,
      builtInTools: builtInTools,
      accountScope: accountScope,
      strictCapabilities: strictCapabilities,
      storeResponses: storeResponses,
      safetyIdentifier: safetyIdentifier,
      promptCacheKey: promptCacheKey,
      baseURL: baseURL,
      timeout: timeout,
      transport: transport.map(OpenAITransportHandle.reusing),
      requestOptions: requestOptions
    )
  }

  private init(
    model: OpenAIModel,
    auth: AuthMode,
    fixedReasoning: OpenAIReasoning?,
    defaultReasoning: OpenAIReasoning?,
    builtInTools: Set<OpenAIBuiltInTool>,
    accountScope: OpenAIAccountScope?,
    strictCapabilities: Bool,
    storeResponses: Bool,
    safetyIdentifier: String?,
    promptCacheKey: String?,
    baseURL: URL,
    timeout: TimeInterval,
    transport: OpenAITransportHandle?,
    requestOptions: OpenAIRequestOptions
  ) {
    self.model = model
    self.authMode = auth
    self.fixedReasoning = fixedReasoning
    self.defaultReasoning = defaultReasoning
    self.builtInTools = builtInTools
    self.accountScope = accountScope
    self.strictCapabilities = strictCapabilities
    self.storeResponses = storeResponses
    self.safetyIdentifier = safetyIdentifier
    self.promptCacheKey = promptCacheKey
    self.baseURL = baseURL
    self.timeout = timeout
    self.transport = transport
    self.requestOptions = requestOptions
  }

  public func authenticateIfNeeded() async throws {}

  public var uiConfiguration: ModelUIConfiguration {
    model.uiConfiguration
  }
}

extension OpenAILanguageModel: LanguageModel {
  public typealias Executor = OpenAIExecutor

  public var capabilities: LanguageModelCapabilities {
    var result: [LanguageModelCapabilities.Capability] = []
    if model.capabilities.toolCalling { result.append(.toolCalling) }
    if model.capabilities.vision { result.append(.vision) }
    if model.capabilities.reasoning { result.append(.reasoning) }
    if model.capabilities.guidedGeneration { result.append(.guidedGeneration) }
    return LanguageModelCapabilities(result)
  }

  public var executorConfiguration: OpenAIExecutor.Configuration {
    .init(
      model: model,
      baseURL: baseURL,
      authMode: authMode,
      fixedReasoning: fixedReasoning,
      builtInTools: builtInTools,
      accountScope: accountScope,
      strictCapabilities: strictCapabilities,
      storeResponses: storeResponses,
      safetyIdentifier: safetyIdentifier,
      promptCacheKey: promptCacheKey,
      timeout: timeout,
      defaultReasoning: defaultReasoning,
      transport: transport,
      requestOptions: requestOptions
    )
  }
}
