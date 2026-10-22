import Foundation
import OpenAIAPI

/// When a failed request is sent again.
///
/// A request is retried only while **nothing has reached the session yet**:
/// no text, reasoning or tool-call event of the failed attempt was delivered.
/// After the first one a failure surfaces unchanged, so output is never
/// duplicated. Retried failures:
/// - HTTP 429 rate limits, honouring `retry-after-ms`, `retry-after` (seconds
///   or an HTTP date) or `x-ratelimit-reset-*` when the server sends one; a
///   longer wait than ``maxServerDelay`` is not waited out, the request fails
///   with `LanguageModelError.rateLimited` and its `resetDate`;
/// - HTTP 408, 500, 502, 503 and 504, and a rate-limit, timeout or server
///   error reported inside a `200` stream before any content;
/// - a connection that cannot be opened, or is lost before any content
///   reached the session.
///
/// "Before any content" is not "before any work": a connection lost after
/// `response.created`, while the model reasons silently (no summary) or runs
/// a hosted web search, is retried, and OpenAI may bill the abandoned
/// attempt's tokens. The step's ``OpenAIUsageMetadata/attempts`` says when
/// that happened.
///
/// Never retried: other 4xx (bad requests, credentials, quota and billing —
/// `insufficient_quota` arrives as a 429 and is not a rate limit — moderation),
/// decoding failures, and cancellation (a cancelled backoff ends at once).
///
/// Waits grow exponentially from ``initialBackoff`` (capped by ``maxBackoff``,
/// reduced by up to ``jitter``), and all waits of one request together stay
/// within ``maxTotalWait``. Every attempt beyond the first is reported as
/// ``OpenAIUsageMetadata/attempts`` on the step's usage and transcript entry,
/// and every mapped error carries ``OpenAIErrorMetadata/attempts``.
///
/// Separately from this policy, a request whose reasoning settings or
/// replayed reasoning items the model rejects (an unsupported
/// `reasoning.effort`, `reasoning.summary`, `include`, or an `rs_` / `fc_` /
/// `msg_` item) is sent again with them corrected, at most two different
/// corrections per request; see ``OpenAIReasoning``. ``disabled`` does not
/// turn that off.
public struct OpenAIRetryPolicy: Hashable, Sendable {
  /// Retries after the first attempt; `0` turns retries off.
  public var maxRetries: Int
  /// The wait before the first retry when the server names none, in seconds.
  /// It doubles for every further retry.
  public var initialBackoff: TimeInterval
  /// The longest single computed wait, in seconds.
  public var maxBackoff: TimeInterval
  /// Fraction (0…1) a computed wait is randomly shortened by, so clients that
  /// failed together do not retry together. Server-named waits are exact.
  public var jitter: Double
  /// The longest wait a server may ask for (`retry-after`,
  /// `x-ratelimit-reset-*`) that is still waited out, in seconds.
  public var maxServerDelay: TimeInterval
  /// The most time all waits of one request may add up to, in seconds.
  public var maxTotalWait: TimeInterval

  /// Test hook: replaces sleeping, randomness and the clock.
  var environment: RetryEnvironment?

  public init(
    maxRetries: Int = 2,
    initialBackoff: TimeInterval = 0.5,
    maxBackoff: TimeInterval = 4,
    jitter: Double = 0.2,
    maxServerDelay: TimeInterval = 10,
    maxTotalWait: TimeInterval = 12
  ) {
    self.maxRetries = maxRetries
    self.initialBackoff = initialBackoff
    self.maxBackoff = maxBackoff
    self.jitter = jitter
    self.maxServerDelay = maxServerDelay
    self.maxTotalWait = maxTotalWait
  }

  /// Two retries, 0.5 s then 1 s (less jitter), server waits up to 10 s,
  /// 12 s of waiting at most.
  public static let `default` = OpenAIRetryPolicy()

  /// Every transient failure surfaces on the first attempt.
  public static let disabled = OpenAIRetryPolicy(maxRetries: 0)
}

// MARK: - Decisions

extension OpenAIRetryPolicy {
  /// The wait before retry number `retry` (1 for the first retry), or `nil`
  /// when `error` must surface.
  ///
  /// - Parameters:
  ///   - waited: Seconds already waited for this request.
  ///   - random: A value in `0..<1` that picks the jitter.
  func delay(
    beforeRetry retry: Int,
    after error: any Error,
    waited: TimeInterval,
    now: Date,
    random: Double
  ) -> TimeInterval? {
    guard retry >= 1, retry <= maxRetries, Self.isRetryable(error) else { return nil }

    let wait: TimeInterval
    if let requested = Self.serverDelay(for: error, now: now) {
      guard requested <= max(0, maxServerDelay) else { return nil }
      wait = requested
    } else {
      let exponential = max(0, initialBackoff) * pow(2, Double(retry - 1))
      let capped = min(exponential, max(0, maxBackoff))
      let spread = min(max(jitter, 0), 1) * min(max(random, 0), 1)
      wait = capped * (1 - spread)
    }
    guard waited + wait <= max(0, maxTotalWait) else { return nil }
    return wait
  }

  /// HTTP statuses worth another attempt.
  static let retryableStatuses: Set<Int> = [408, 429, 500, 502, 503, 504]

  /// Transport failures that happen before a response, where another
  /// connection may succeed.
  static let retryableURLErrors: Set<URLError.Code> = [
    .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
  ]

  static func isRetryable(_ error: any Error) -> Bool {
    switch error {
    case is CancellationError:
      return false
    case let url as URLError:
      return retryableURLErrors.contains(url.code)
    case let api as APIError:
      switch api.kind {
      case .rateLimit, .timeout, .server:
        break
      default:
        // Quota and billing (an `insufficient_quota` 429 included), bad
        // requests, credentials, refusals, filters and decoding failures.
        return false
      }
      if let status = api.statusCode {
        return retryableStatuses.contains(status)
      }
      // A rate-limit, timeout or server error inside a 200 stream.
      return true
    default:
      return false
    }
  }

  /// The wait the server asked for, in seconds from `now`.
  static func serverDelay(for error: any Error, now: Date) -> TimeInterval? {
    guard let api = error as? APIError else { return nil }
    if let seconds = api.retryAfterSeconds { return max(0, seconds) }
    if let reset = api.resetDate { return max(0, reset.timeIntervalSince(now)) }
    return nil
  }
}

// MARK: - Environment

/// Sleeping, randomness and the clock a retry loop uses. Identity-hashed so a
/// policy carrying one still gives the executor configuration a stable key.
final class RetryEnvironment: Hashable, Sendable {
  let sleep: @Sendable (TimeInterval) async throws -> Void
  let random: @Sendable () -> Double
  let now: @Sendable () -> Date

  init(
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.sleep = sleep
    self.random = random
    self.now = now
  }

  /// Real time: `Task.sleep`, which ends early with `CancellationError`.
  static let live = RetryEnvironment(sleep: { seconds in
    guard seconds > 0 else { return try Task.checkCancellation() }
    try await Task.sleep(for: .seconds(seconds))
  })

  static func == (lhs: RetryEnvironment, rhs: RetryEnvironment) -> Bool { lhs === rhs }
  func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A failure after `attempts` HTTP attempts; the executor maps the underlying
/// error and records the attempt count on it.
struct RetriedFailure: Error {
  let underlying: any Error
  let attempts: Int
}
