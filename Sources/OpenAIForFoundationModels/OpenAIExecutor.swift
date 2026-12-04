import Foundation
import FoundationModels
import OpenAIAPI

/// Executes Foundation Models generation requests against OpenAI Responses.
///
/// One executor is created per unique ``Configuration`` and reused. Heavy
/// resources (the HTTP client and its `URLSession`) live here, not on
/// ``OpenAILanguageModel``; keep values that change per request in
/// ``OpenAIRequestMetadata`` so they do not create new executors.
public struct OpenAIExecutor: LanguageModelExecutor {
  public typealias Model = OpenAILanguageModel

  public struct Configuration: Hashable, Sendable {
    public let model: OpenAIModel
    public let baseURL: URL
    public let authMode: AuthMode
    public let fixedReasoning: OpenAIReasoning?
    public let builtInTools: Set<OpenAIBuiltInTool>
    public let accountScope: OpenAIAccountScope?
    public let strictCapabilities: Bool
    public let storeResponses: Bool
    public let safetyIdentifier: String?
    public let promptCacheKey: String?
    public let timeout: TimeInterval
    /// Reasoning used when neither the request nor a fixed `reasoning:` nor
    /// a framework hint asks for one (the catalog suggestion of
    /// `OpenAILanguageModel(catalogModel:)`).
    public let defaultReasoning: OpenAIReasoning?
    /// Custom HTTP transport; `nil` uses `URLSession`. Part of the executor's
    /// identity, so a model with its own transport gets its own executor.
    public let transport: OpenAITransportHandle?
    /// Retries, step policy, pricing and reasoning summaries.
    public let requestOptions: OpenAIRequestOptions

    public init(
      model: OpenAIModel,
      baseURL: URL,
      authMode: AuthMode,
      fixedReasoning: OpenAIReasoning? = nil,
      builtInTools: Set<OpenAIBuiltInTool> = [],
      accountScope: OpenAIAccountScope? = nil,
      strictCapabilities: Bool = true,
      storeResponses: Bool = false,
      safetyIdentifier: String? = nil,
      promptCacheKey: String? = nil,
      timeout: TimeInterval,
      defaultReasoning: OpenAIReasoning? = nil,
      transport: OpenAITransportHandle? = nil,
      requestOptions: OpenAIRequestOptions = .default
    ) {
      self.model = model
      self.baseURL = baseURL
      self.authMode = authMode
      self.fixedReasoning = fixedReasoning
      self.builtInTools = builtInTools
      self.accountScope = accountScope
      self.strictCapabilities = strictCapabilities
      self.storeResponses = storeResponses
      self.safetyIdentifier = safetyIdentifier
      self.promptCacheKey = promptCacheKey
      self.timeout = timeout
      self.defaultReasoning = defaultReasoning
      self.transport = transport
      self.requestOptions = requestOptions
    }
  }

  private let configuration: Configuration
  private let client: OpenAIClient
  /// Reasoning settings this model rejected; later requests leave them out.
  private let learned = LearnedReasoningLimits()

  public init(configuration: Configuration) throws {
    try EndpointPolicy.validateBaseURL(
      configuration.baseURL,
      for: configuration.authMode
    )
    if let handle = configuration.transport {
      self.init(
        configuration: configuration,
        transport: HostTransportAdapter(base: handle.transport)
      )
      return
    }
    let sessionConfiguration = URLSessionConfiguration.default
    sessionConfiguration.timeoutIntervalForRequest = configuration.timeout
    self.init(
      configuration: configuration,
      transport: URLSessionTransport(
        session: URLSession(configuration: sessionConfiguration)
      )
    )
  }

  /// Injects the transport so the executor can be exercised without a network.
  init(configuration: Configuration, transport: any HTTPTransport) {
    self.configuration = configuration

    let auth: OpenAIAPI.Configuration.Auth
    switch configuration.authMode {
    case .apiKey(let key) where !key.isEmpty:
      auth = .apiKey(key)
    case .apiKey, .proxied:
      auth = .relay(headers: [:])
    }

    self.client = OpenAIClient(
      configuration: .init(
        auth: auth,
        baseURL: configuration.baseURL,
        organizationID: configuration.accountScope?.organizationID,
        projectID: configuration.accountScope?.projectID
      ),
      transport: transport
    )
  }

  public func prewarm(
    model: OpenAILanguageModel,
    transcript: Transcript
  ) {}

  public func respond(
    to request: LanguageModelExecutorGenerationRequest,
    model: OpenAILanguageModel,
    streamingInto channel: LanguageModelExecutorGenerationChannel
  ) async throws {
    do {
      try EndpointPolicy.validateBaseURL(
        configuration.baseURL,
        for: configuration.authMode
      )

      // The step policy, if any, decides here, once: retries resend this body.
      let built = try RequestBuilder.build(
        from: request,
        model: configuration.model,
        fixedReasoning: configuration.fixedReasoning,
        defaultReasoning: configuration.defaultReasoning,
        builtInTools: configuration.builtInTools,
        storeResponses: configuration.storeResponses,
        safetyIdentifier: configuration.safetyIdentifier,
        promptCacheKey: configuration.promptCacheKey,
        strictCapabilities: configuration.strictCapabilities,
        options: configuration.requestOptions
      )

      // Earlier tool rounds of this turn recorded their cost on the
      // transcript; the translator adds this step's cost for the turn total.
      let translator = EventTranslator(
        requestedModel: configuration.model.id,
        pricing: configuration.requestOptions.pricing,
        priorTurnCost: OpenAIUsageMetadata.priorTurnCost(in: request.transcript)
      )
      try await stream(built.request, with: translator, into: channel)
    } catch let failure as RetriedFailure {
      // Never surface package-internal APIError to callers.
      throw ErrorMapper.map(failure.underlying, attempts: failure.attempts)
    } catch {
      throw ErrorMapper.map(error)
    }
  }

  // MARK: - Private

  /// Streams one model step, retrying per ``OpenAIRetryPolicy`` while no
  /// event of the failed attempt has reached the channel, and correcting up
  /// to two rejected reasoning settings (``ReasoningCompatibility``).
  private func stream(
    _ firstRequest: ResponseRequest,
    with translator: EventTranslator,
    into channel: LanguageModelExecutorGenerationChannel
  ) async throws {
    let headers = try authHeaders()
    let policy = configuration.requestOptions.retry
    let environment = policy.environment ?? .live
    var request = firstRequest
    learned.apply(to: &request, model: configuration.model)
    var attempt = 1
    var transientRetries = 0
    var waited: TimeInterval = 0
    var corrections = Set<ReasoningCompatibility.Kind>()

    while true {
      let sink = DeliveryTrackingSink(base: channel)
      do {
        try await translator.translate(
          client.stream(
            request, headers: headers, readsRateLimitHeadersOnStreamErrors: false),
          into: sink,
          attempt: attempt
        )
        return
      } catch {
        let undelivered = !sink.delivered && !Task.isCancelled
        // Up to two corrections per request, each of a different kind.
        if undelivered, corrections.count < 2,
          let correction = ReasoningCompatibility.correction(
            for: request,
            after: error,
            model: configuration.model
          ),
          corrections.insert(correction.kind).inserted
        {
          learned.record(correction)
          request = correction.request
          attempt += 1
          continue
        }
        guard undelivered,
          let delay = policy.delay(
            beforeRetry: transientRetries + 1,
            after: error,
            waited: waited,
            now: environment.now(),
            random: environment.random()
          )
        else {
          throw RetriedFailure(underlying: error, attempts: attempt)
        }
        // Cancellation ends the wait with CancellationError, never a retry.
        try await environment.sleep(delay)
        waited += delay
        transientRetries += 1
        attempt += 1
      }
    }
  }

  private func authHeaders() throws -> [String: String] {
    switch configuration.authMode {
    case .apiKey(let key):
      guard !key.isEmpty else {
        throw OpenAIError.missingOrInvalidCredential()
      }
      return [:]
    case .proxied:
      return configuration.authMode.sanitizedProxyHeaders
    }
  }
}

/// A failure after `attempts` HTTP attempts; the executor maps the underlying
/// error and records the attempt count on it.
struct RetriedFailure: Error {
  let underlying: any Error
  let attempts: Int
}
