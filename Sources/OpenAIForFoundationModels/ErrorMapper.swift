import Foundation
import FoundationModels
import OpenAIAPI

// MARK: - Public metadata on mapped errors

/// Keys of the `metadata` this package attaches to every `LanguageModelError`
/// it throws, so hosts can still classify a failure by its OpenAI details.
///
/// ```swift
/// catch let error as LanguageModelError {
///   if error.openAIStatusCode == 429 { … }
///   let requestID = error.openAIMetadata[OpenAIErrorMetadata.requestID] as? String
/// }
/// ```
public enum OpenAIErrorMetadata {
  /// The ``OpenAIError`` the failure corresponds to (value type
  /// `OpenAIError`). Credentials, quota and billing, endpoint, 5xx and
  /// network failures are still thrown as `OpenAIError` directly; this key
  /// covers the cases that became a `LanguageModelError`.
  public static let underlyingError = "openai.error"
  /// HTTP status (`Int`) when the failure came from an HTTP response.
  public static let statusCode = "openai.status_code"
  /// OpenAI's `error.code` (`String`), e.g. `"rate_limit_exceeded"`.
  public static let errorCode = "openai.error_code"
  /// OpenAI's `error.type` (`String`), e.g. `"invalid_request_error"`.
  public static let errorType = "openai.error_type"
  /// OpenAI's `error.param` (`String`), e.g. `"reasoning.effort"`.
  public static let param = "openai.param"
  /// The `x-request-id` response header (`String`), for OpenAI support.
  public static let requestID = "openai.request_id"
  /// The Responses API id (`String`) when the failure happened inside a
  /// response (refusal, incomplete, `response.failed`).
  public static let responseID = "openai.response_id"
  /// `retry-after(-ms)` in seconds (`Double`) when the server sent a number.
  public static let retryAfterSeconds = "openai.retry_after_seconds"
  /// HTTP attempts made before the failure surfaced (`Int`, 1 when the
  /// request was not retried; see ``OpenAIRetryPolicy``).
  public static let attempts = "openai.attempts"
  /// The model's refusal text (`String`) on a refusal.
  public static let refusal = "openai.refusal"
  /// `incomplete_details.reason` (`String`) when a response stopped early.
  public static let incompleteReason = "openai.incomplete_reason"
}

extension LanguageModelError {
  /// The ``OpenAIError`` behind this error, when this package threw it.
  public var openAIError: OpenAIError? {
    openAIMetadata[OpenAIErrorMetadata.underlyingError] as? OpenAIError
  }

  /// The HTTP status behind this error, when this package threw it.
  public var openAIStatusCode: Int? {
    openAIMetadata[OpenAIErrorMetadata.statusCode] as? Int
  }

  /// The metadata dictionary carried by whichever case this is (keys in
  /// ``OpenAIErrorMetadata`` when this package threw it).
  public var openAIMetadata: [String: any Sendable] {
    switch self {
    case .contextSizeExceeded(let value): value.metadata
    case .rateLimited(let value): value.metadata
    case .guardrailViolation(let value): value.metadata
    case .refusal(let value): value.metadata
    case .unsupportedCapability(let value): value.metadata
    case .unsupportedTranscriptContent(let value): value.metadata
    case .unsupportedGenerationGuide(let value): value.metadata
    case .unsupportedLanguageOrLocale(let value): value.metadata
    case .timeout(let value): value.metadata
    @unknown default: [:]
    }
  }
}

// MARK: - Mapping

/// Maps transport / OpenAI failures onto public error types
/// (`LanguageModelError` / ``OpenAIError``). Never surfaces package-internal
/// `APIError`.
///
/// Foundation Models cases are used wherever the SDK has one:
/// - capability gates → `.unsupportedCapability` (thrown by the request builder);
/// - refusals → `.refusal`;
/// - `incomplete_details.reason: content_filter`, content-policy codes →
///   `.guardrailViolation`;
/// - 429 rate limits → `.rateLimited` with `resetDate` from `retry-after(-ms)`
///   or `x-ratelimit-reset-*`;
/// - 408 / 504 / timeouts → `.timeout`;
/// - context overflow → `.contextSizeExceeded` with the sizes from OpenAI's
///   message when it states them.
///
/// Everything else stays an ``OpenAIError``: credentials, quota and billing
/// (`insufficient_quota`, HTTP 402 → ``OpenAIError/insufficientCredits``),
/// endpoint policy, other HTTP and network failures, and an incomplete
/// response. Mapped errors carry the corresponding ``OpenAIError`` and the
/// OpenAI details in their metadata (``OpenAIErrorMetadata``).
enum ErrorMapper {
  /// Map any thrown error from the executor path into a public type.
  static func map(_ error: any Error) -> any Error {
    map(error, attempts: 1)
  }

  /// Maps a failure that surfaced after `attempts` HTTP attempts; a mapped
  /// `LanguageModelError` records the count under ``OpenAIErrorMetadata/attempts``.
  static func map(_ error: any Error, attempts: Int) -> any Error {
    switch error {
    case is CancellationError:
      return error
    case let model as LanguageModelError:
      // Already public (e.g. unsupportedCapability from RequestBuilder).
      return model
    case let openAI as OpenAIError:
      return openAI
    case let api as APIError:
      return map(api, attempts: attempts)
    case let url as URLError:
      return map(url, attempts: attempts)
    default:
      return OpenAIError.upstream(
        message: OpenAIError.sanitize(error.localizedDescription)
      )
    }
  }

  /// A capability gate failure, as the SDK's own error.
  static func unsupported(
    _ capability: LanguageModelCapabilities.Capability,
    _ detail: String
  ) -> LanguageModelError {
    .unsupportedCapability(
      .init(
        capability: capability,
        debugDescription: detail,
        metadata: [
          OpenAIErrorMetadata.underlyingError: OpenAIError.unsupportedCapability(detail)
        ]
      )
    )
  }

  /// Map a classified OpenAI / HTTP `APIError`.
  static func map(_ error: APIError, attempts: Int = 1) -> any Error {
    let detail = OpenAIError.sanitize(error.message)
    let safeDetail = detail.isEmpty ? "Request failed" : detail
    let legacy = legacyError(for: error, detail: detail, safeDetail: safeDetail)
    var metadata = baseMetadata(error, legacy: legacy, attempts: attempts)

    switch error.kind {
    case .rateLimit:
      if let seconds = error.retryAfterSeconds {
        metadata[OpenAIErrorMetadata.retryAfterSeconds] = seconds
      }
      return LanguageModelError.rateLimited(
        .init(resetDate: error.resetDate, debugDescription: safeDetail, metadata: metadata)
      )

    case .contextLength:
      let numbers = error.contextNumbers
      var exceeded = LanguageModelError.ContextSizeExceeded(
        contextSize: numbers?.contextSize ?? 0,
        tokenCount: numbers?.tokenCount ?? 0,
        debugDescription: safeDetail
      )
      // The 27.x SDK initializer drops its `metadata:` argument (measured in
      // the OpenRouter package); assigning the property afterwards keeps it.
      exceeded.metadata = metadata
      return LanguageModelError.contextSizeExceeded(exceeded)

    case .refusal:
      let text = detail.trimmingCharacters(in: .whitespacesAndNewlines)
      let explanation = text.isEmpty ? "The model refused the request." : text
      metadata[OpenAIErrorMetadata.refusal] = explanation
      return LanguageModelError.refusal(
        .init(
          explanation: explanation,
          debugDescription: "The model refused the request.",
          metadata: metadata
        )
      )

    case .contentFilter:
      return LanguageModelError.guardrailViolation(
        .init(debugDescription: safeDetail, metadata: metadata)
      )

    case .timeout:
      return LanguageModelError.timeout(
        .init(debugDescription: safeDetail, metadata: metadata)
      )

    case .invalidRequest where isFlaggedPrompt(error):
      return LanguageModelError.guardrailViolation(
        .init(debugDescription: safeDetail, metadata: metadata)
      )

    case .authentication, .insufficientCredits, .paymentRequired, .notFound,
      .permission, .invalidRequest, .incomplete, .api, .server, .other:
      return legacy
    }
  }

  // MARK: - Private

  /// The `OpenAIError` a failure maps to when it is not a Foundation Models
  /// case (and the value carried in a mapped error's metadata when it is).
  private static func legacyError(
    for error: APIError,
    detail: String,
    safeDetail: String
  ) -> OpenAIError {
    let status = error.statusCode ?? 0
    switch error.kind {
    case .authentication:
      return .missingOrInvalidCredential
    case .insufficientCredits, .paymentRequired:
      return .insufficientCredits
    case .notFound:
      return .notFound(message: detail)
    case .permission:
      return .permission(message: detail)
    case .refusal:
      let text = detail.trimmingCharacters(in: .whitespacesAndNewlines)
      return .refusal(message: text.isEmpty ? "The model refused the request." : text)
    case .incomplete, .contentFilter:
      let reason = (error.metadata?["incomplete_reason"] ?? error.metadata?["reason"] ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if error.kind == .incomplete || !reason.isEmpty {
        return .incomplete(reason: reason.isEmpty ? "unknown" : OpenAIError.sanitize(reason))
      }
      return generic(detail: safeDetail, status: status)
    case .invalidRequest, .rateLimit, .contextLength, .timeout, .api, .server, .other:
      return generic(detail: safeDetail, status: status)
    }
  }

  private static func generic(detail: String, status: Int) -> OpenAIError {
    if isEmptyStreamMessage(detail.lowercased()) {
      return .emptyStream
    }
    if status > 0 {
      return .http(status: status, message: detail)
    }
    return .upstream(message: detail)
  }

  private static func baseMetadata(
    _ error: APIError,
    legacy: OpenAIError,
    attempts: Int
  ) -> [String: any Sendable] {
    var metadata: [String: any Sendable] = [
      OpenAIErrorMetadata.underlyingError: legacy,
      OpenAIErrorMetadata.attempts: max(1, attempts),
    ]
    if let status = error.statusCode {
      metadata[OpenAIErrorMetadata.statusCode] = status
    }
    if let code = error.code, !code.isEmpty {
      metadata[OpenAIErrorMetadata.errorCode] = code
    }
    if let type = error.type, !type.isEmpty {
      metadata[OpenAIErrorMetadata.errorType] = type
    }
    if let param = error.param, !param.isEmpty {
      metadata[OpenAIErrorMetadata.param] = param
    }
    if let requestID = error.requestID, !requestID.isEmpty {
      metadata[OpenAIErrorMetadata.requestID] = requestID
    }
    if let responseID = error.metadata?["response_id"], !responseID.isEmpty {
      metadata[OpenAIErrorMetadata.responseID] = responseID
    }
    if let reason = error.metadata?["incomplete_reason"], !reason.isEmpty {
      metadata[OpenAIErrorMetadata.incompleteReason] = reason
    }
    return metadata
  }

  /// A prompt OpenAI flagged under its usage policies (`invalid_prompt`).
  private static func isFlaggedPrompt(_ error: APIError) -> Bool {
    guard error.code == "invalid_prompt" else { return false }
    let lower = error.message.lowercased()
    return lower.contains("usage polic") || lower.contains("flagged")
  }

  private static func map(_ error: URLError, attempts: Int) -> any Error {
    switch error.code {
    case .timedOut:
      let detail = OpenAIError.sanitize(error.localizedDescription)
      return LanguageModelError.timeout(
        .init(
          debugDescription: detail,
          metadata: [
            OpenAIErrorMetadata.underlyingError: OpenAIError.upstream(message: detail),
            OpenAIErrorMetadata.attempts: max(1, attempts),
          ]
        )
      )
    case .cancelled:
      return CancellationError()
    default:
      return OpenAIError.upstream(
        message: OpenAIError.sanitize(error.localizedDescription)
      )
    }
  }

  private static func isEmptyStreamMessage(_ lower: String) -> Bool {
    lower.contains("without any decodable")
      || lower.contains("empty stream")
      || lower.contains("too many consecutive malformed")
      || lower.contains("too many undecodable")
  }
}
