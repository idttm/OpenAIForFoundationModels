import Foundation

extension OpenAIClient {
  /// Where an ``OpenAIClient`` sends requests and how it authenticates them.
  ///
  /// The client checks the pairing of ``auth`` and ``baseURL`` before it
  /// builds or sends anything, with the same rule as a session's
  /// `EndpointPolicy`: an API key goes only to `https://api.openai.com`; a
  /// relay is any HTTPS host (or plain HTTP to a loopback address). A request
  /// that breaks it throws ``OpenAIEndpointError``.
  public struct Configuration: Sendable, Hashable {
    public enum Auth: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
      /// `Authorization: Bearer <key>`. Sent only to OpenAI's API host over
      /// HTTPS; any other ``Configuration/baseURL`` is refused.
      case apiKey(String)
      /// A relay that adds the real credential itself. The package sends no
      /// key: `headers` (the relay's own, a session token for example) go on
      /// every request, with control characters removed and without the
      /// names the package manages (`Authorization`, `Cookie`, `Host`,
      /// `Content-Type`, `User-Agent`, the account headers, hop-by-hop
      /// fields). The base URL must be HTTPS, or plain HTTP to `localhost`,
      /// `127.0.0.1` or `::1`.
      case relay(headers: [String: String])

      /// No credential and no headers: ``relay(headers:)`` with none, under
      /// the same base-URL rule.
      public static var none: Auth { .relay(headers: [:]) }

      /// Never contains the key or a relay header's value.
      public var description: String {
        switch self {
        case .apiKey: "apiKey(<redacted>)"
        case .relay(let headers):
          "relay(headerNames: [\(headers.keys.sorted().joined(separator: ", "))])"
        }
      }

      public var debugDescription: String { description }

      /// Whether requests carry an API key from the package.
      var sendsKey: Bool {
        if case .apiKey = self { return true }
        return false
      }
    }

    public var auth: Auth
    /// The API root: requests go to `<baseURL>/responses` and
    /// `<baseURL>/models`.
    public var baseURL: URL
    /// Optional OpenAI account scoping headers. These are configuration values,
    /// never accepted through untrusted per-request header maps.
    public var organizationID: String?
    public var projectID: String?
    /// Retries for ``OpenAIClient/send(_:headers:deadline:)`` and
    /// ``OpenAIClient/sendWithHTTPDetails(_:headers:deadline:)``: the same
    /// rule as a session's (retryable statuses, `retry-after`, backoff,
    /// attempt cap). ``OpenAIRetryPolicy/disabled`` (the default) sends once.
    /// Streams are never retried.
    public var retryPolicy: OpenAIRetryPolicy

    public init(
      auth: Auth,
      baseURL: URL = URL(string: "https://api.openai.com/v1")!,
      organizationID: String? = nil,
      projectID: String? = nil,
      retryPolicy: OpenAIRetryPolicy = .disabled
    ) {
      self.auth = auth
      self.baseURL = baseURL
      self.organizationID = organizationID
      self.projectID = projectID
      self.retryPolicy = retryPolicy
    }

    /// Throws ``OpenAIEndpointError`` when ``auth`` may not be sent to
    /// ``baseURL``. Every request path calls it first.
    public func validate() throws {
      if let violation = EndpointRule.violation(of: baseURL, sendsKey: auth.sendsKey) {
        throw OpenAIEndpointError(violation)
      }
    }
  }
}
