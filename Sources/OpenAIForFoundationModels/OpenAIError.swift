import Foundation

/// OpenAI-specific errors that do not map cleanly onto Foundation Models
/// `LanguageModelError` cases. A session throws only this type or
/// `LanguageModelError`, never the low-level client's `OpenAIAPIError`.
///
/// Thrown directly for credentials, quota and billing, endpoint policy, other
/// HTTP and network failures, empty streams and incomplete responses. Rate
/// limits, timeouts, context overflow, refusals, content filtering and
/// capability gates are thrown as `LanguageModelError`, with the matching
/// value of this type under ``OpenAIErrorMetadata/underlyingError``
/// (`LanguageModelError.openAIError`).
///
/// ## Diagnostics
///
/// Every case that comes from a request carries ``Details`` as its last
/// associated value (status, `code`, `type`, `param`, `x-request-id`, the
/// response id, the attempt count, and the tokens and cost of a response that
/// still used them). Read them with ``details`` or, keyed like a
/// `LanguageModelError`'s, with ``metadata``. Matching a case needs no
/// payload, and equality ignores the details:
///
/// ```swift
/// do { … }
/// catch OpenAIError.insufficientCredits { showBilling() }
/// catch let error as OpenAIError {
///   log(error.details?.requestID)
///   if case .http(let status, _, _) = error, status >= 500 { retryLater() }
/// }
/// ```
public enum OpenAIError: Error, Sendable {
  /// API key missing or rejected (HTTP 401).
  case missingOrInvalidCredential(details: Details = Details())
  /// The project has no remaining quota or billing is required
  /// (`insufficient_quota`, which OpenAI sends with HTTP 429, or HTTP 402).
  /// Not a rate limit: waiting does not help.
  case insufficientCredits(details: Details = Details())
  /// Requested capability (reasoning, structured output, tools, vision, …) is
  /// not supported. Thrown as `LanguageModelError.unsupportedCapability`
  /// since 0.2.0; this value is in its metadata.
  case unsupportedCapability(String)
  /// Base URL / auth combination is not allowed.
  case invalidEndpoint(String)
  /// HTTP failure with status (user-safe message; no raw secrets).
  case http(status: Int, message: String, details: Details = Details())
  /// Stream finished without usable content (malformed SSE / empty body).
  case emptyStream(details: Details = Details())
  /// Resource missing (404).
  case notFound(message: String, details: Details = Details())
  /// Permission denied (403).
  case permission(message: String, details: Details = Details())
  /// Generic upstream or network failure with a message.
  case upstream(message: String, details: Details = Details())
  /// The model refused to fulfill the request. Thrown as
  /// `LanguageModelError.refusal` since 0.2.0; this value is in its metadata.
  case refusal(message: String, details: Details = Details())
  /// The model stopped before completing the response (for example
  /// `max_output_tokens`). A content-filter stop is thrown as
  /// `LanguageModelError.guardrailViolation` instead.
  case incomplete(reason: String, details: Details = Details())

  /// What OpenAI reported about a failed request. Never headers, keys or
  /// message text beyond the case's own message.
  public struct Details: Hashable, Sendable {
    /// HTTP status, when the failure came from an HTTP response.
    public var statusCode: Int?
    /// OpenAI's `error.code`.
    public var code: String?
    /// OpenAI's `error.type`.
    public var type: String?
    /// OpenAI's `error.param`.
    public var param: String?
    /// The `x-request-id` response header.
    public var requestID: String?
    /// The Responses API id, when the failure happened inside a response.
    public var responseID: String?
    /// HTTP attempts made (0 when no request was sent).
    public var attempts: Int
    /// Tokens a failed response still used (an incomplete response).
    public var usage: OpenAIUsage?
    /// The host's price for ``usage`` (``OpenAIRequestOptions/pricing``).
    public var cost: Double?

    public init(
      statusCode: Int? = nil,
      code: String? = nil,
      type: String? = nil,
      param: String? = nil,
      requestID: String? = nil,
      responseID: String? = nil,
      attempts: Int = 0,
      usage: OpenAIUsage? = nil,
      cost: Double? = nil
    ) {
      self.statusCode = statusCode
      self.code = code
      self.type = type
      self.param = param
      self.requestID = requestID
      self.responseID = responseID
      self.attempts = attempts
      self.usage = usage
      self.cost = cost
    }
  }

  /// The diagnostics of a case that came from a request; `nil` for
  /// ``unsupportedCapability(_:)`` and ``invalidEndpoint(_:)``.
  public var details: Details? {
    switch self {
    case .missingOrInvalidCredential(let details), .insufficientCredits(let details),
      .emptyStream(let details):
      return details
    case .http(_, _, let details), .notFound(_, let details), .permission(_, let details),
      .upstream(_, let details), .refusal(_, let details), .incomplete(_, let details):
      return details
    case .unsupportedCapability, .invalidEndpoint:
      return nil
    }
  }

  /// ``details`` keyed by ``OpenAIErrorMetadata`` (and, for tokens and cost,
  /// ``OpenAIUsageMetadata``), the same keys a `LanguageModelError` from this
  /// package carries.
  public var metadata: [String: any Sendable] {
    guard let details else { return [:] }
    return details.metadata
  }
}

extension OpenAIError.Details {
  var metadata: [String: any Sendable] {
    var values: [String: any Sendable] = [OpenAIErrorMetadata.attempts: attempts]
    if let statusCode { values[OpenAIErrorMetadata.statusCode] = statusCode }
    if let code { values[OpenAIErrorMetadata.errorCode] = code }
    if let type { values[OpenAIErrorMetadata.errorType] = type }
    if let param { values[OpenAIErrorMetadata.param] = param }
    if let requestID { values[OpenAIErrorMetadata.requestID] = requestID }
    if let responseID { values[OpenAIErrorMetadata.responseID] = responseID }
    if let usage {
      values[OpenAIUsageMetadata.inputTokens] = usage.inputTokens
      values[OpenAIUsageMetadata.cachedTokens] = usage.cachedInputTokens
      values[OpenAIUsageMetadata.outputTokens] = usage.outputTokens
      values[OpenAIUsageMetadata.reasoningTokens] = usage.reasoningTokens
    }
    if let cost { values[OpenAIUsageMetadata.cost] = cost }
    return values
  }
}

extension OpenAIError: Equatable {
  /// Equal when the case and its message, status or reason are; ``details``
  /// are diagnostics and do not take part.
  public static func == (lhs: OpenAIError, rhs: OpenAIError) -> Bool {
    switch (lhs, rhs) {
    case (.missingOrInvalidCredential, .missingOrInvalidCredential),
      (.insufficientCredits, .insufficientCredits),
      (.emptyStream, .emptyStream):
      return true
    case (.unsupportedCapability(let a), .unsupportedCapability(let b)),
      (.invalidEndpoint(let a), .invalidEndpoint(let b)):
      return a == b
    case (.http(let statusA, let a, _), .http(let statusB, let b, _)):
      return statusA == statusB && a == b
    case (.notFound(let a, _), .notFound(let b, _)),
      (.permission(let a, _), .permission(let b, _)),
      (.upstream(let a, _), .upstream(let b, _)),
      (.refusal(let a, _), .refusal(let b, _)),
      (.incomplete(let a, _), .incomplete(let b, _)):
      return a == b
    default:
      return false
    }
  }
}

extension OpenAIError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .missingOrInvalidCredential:
      return "OpenAI API key is missing or invalid."
    case .insufficientCredits:
      return "The OpenAI project has insufficient quota or requires billing."
    case .unsupportedCapability(let detail):
      return "Unsupported capability: \(detail)"
    case .invalidEndpoint(let detail):
      return "Invalid endpoint: \(detail)"
    case .http(let status, let message, _):
      return "\(Self.sanitize(message)) (HTTP \(status))"
    case .emptyStream:
      return "Model stream ended without content (empty or undecodable response)."
    case .notFound(let message, _):
      return Self.sanitize(message)
    case .permission(let message, _):
      return Self.sanitize(message)
    case .upstream(let message, _):
      return Self.sanitize(message)
    case .refusal(let message, _):
      let safe = Self.sanitize(message)
      return safe.isEmpty
        ? "The model refused the request."
        : "The model refused the request: \(safe)"
    case .incomplete(let reason, _):
      let safe = Self.sanitize(reason)
      return safe.isEmpty
        ? "The model response was incomplete (unknown reason)."
        : "The model response was incomplete (\(safe))."
    }
  }

  /// Strip credential-shaped substrings from upstream text.
  public static func sanitize(_ message: String) -> String {
    var s = message
    let patterns = [
      #"(?i)sk-[a-z0-9_-]{10,}"#,
      #"(?i)bearer\s+[a-z0-9._\-]+"#,
      #"(?i)x-app-token\s*[:=]\s*\S+"#,
    ]
    for p in patterns {
      if let re = try? NSRegularExpression(pattern: p) {
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        s = re.stringByReplacingMatches(in: s, range: range, withTemplate: "<redacted>")
      }
    }
    return s
  }
}
