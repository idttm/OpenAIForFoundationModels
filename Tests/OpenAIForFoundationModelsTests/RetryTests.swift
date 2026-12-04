import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Item 8: retries before any content reached the session, through a real `LanguageModelSession`.
@Suite struct RetryTests {
  /// Records the waits a retry loop asks for instead of sleeping.
  actor SleepRecorder {
    private(set) var delays: [TimeInterval] = []
    func record(_ delay: TimeInterval) { delays.append(delay) }
  }

  /// A transport whose attempts can fail before a response or mid-stream.
  actor FlakyTransport: OpenAIHTTPTransport {
    enum Step: Sendable {
      case reply(ScriptedOpenAITransport.Reply)
      /// The connection fails before any response.
      case fail(URLError)
      /// A 200 stream that sends `prefix`, then breaks.
      case drop(after: String, error: URLError)
    }

    private var steps: [Step]
    private(set) var requestCount = 0

    init(_ steps: [Step]) {
      self.steps = steps
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      throw URLError(.unsupportedURL)
    }

    func bytes(
      for request: URLRequest
    ) async throws -> (AsyncThrowingStream<UInt8, Error>, URLResponse) {
      requestCount += 1
      guard !steps.isEmpty else { throw URLError(.resourceUnavailable) }
      let url = request.url ?? OpenAILanguageModel.defaultBaseURL
      switch steps.removeFirst() {
      case .fail(let error):
        throw error
      case .reply(let reply):
        let body = reply.body
        let response = HTTPURLResponse(
          url: url, statusCode: reply.statusCode, httpVersion: "HTTP/1.1",
          headerFields: reply.headers
        )!
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
          for byte in body { continuation.yield(byte) }
          continuation.finish()
        }
        return (stream, response)
      case .drop(let prefix, let error):
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
          for byte in Data(prefix.utf8) { continuation.yield(byte) }
          continuation.finish(throwing: error)
        }
        return (stream, response)
      }
    }
  }

  /// `base` with its sleeps recorded and no jitter.
  private func recording(
    _ base: OpenAIRetryPolicy = .default,
    into sleeps: SleepRecorder
  ) -> OpenAIRetryPolicy {
    var policy = base
    policy.environment = RetryEnvironment(sleep: { await sleeps.record($0) }, random: { 0 })
    return policy
  }

  private func makeSession(
    _ transport: any OpenAIHTTPTransport,
    retry: OpenAIRetryPolicy
  ) -> LanguageModelSession {
    LanguageModelSession(
      model: Fixture.model(transport: transport, options: OpenAIRequestOptions(retry: retry))
    )
  }

  private func failure(of session: LanguageModelSession) async -> (any Error)? {
    do {
      _ = try await session.respond(to: "Fail.")
      return nil
    } catch {
      return error
    }
  }

  private static let rateLimited = Fixture.errorBody(
    "Rate limit reached", type: "requests", code: "rate_limit_exceeded")
  private static let unavailable = Fixture.errorBody(
    "The server is overloaded", type: "server_error")
  private static let created =
    #"data: {"type":"response.created","response":{"id":"resp_drop","model":"gpt-6-luna"}}"#
    + "\n\n"
  private static let delta =
    #"data: {"type":"response.output_text.delta","delta":"partial"}"# + "\n\n"

  // MARK: - Retried

  @Test func rateLimitThenSuccessWaitsTheRetryAfterAndReportsTwoAttempts() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 429, body: Self.rateLimited, headers: ["retry-after": "2"]),
      Fixture.textReply(["after the wait"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))

    let response = try await session.respond(to: "Hello.")

    #expect(response.content == "after the wait")
    #expect((await sleeps.delays) == [2])
    let bodies = await transport.requestBodies
    #expect(bodies.count == 2)
    #expect(bodies.first == bodies.last, "the retry sent a different request")
    #expect(OpenAIUsageMetadata.attempts(from: response.usage) == 2)
    #expect(
      Fixture.responses(in: session.transcript).last?.metadata[OpenAIUsageMetadata.attempts]?.kind
        == .number(2)
    )
  }

  @Test func serverErrorsBackOffExponentially() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 503, body: Self.unavailable),
      .error(status: 500, body: Self.unavailable),
      Fixture.textReply(["third time"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let response = try await session.respond(to: "Hello.")
    #expect(response.content == "third time")
    #expect((await sleeps.delays) == [0.5, 1.0])
    #expect(OpenAIUsageMetadata.attempts(from: response.usage) == 3)
  }

  @Test func aLostConnectionBeforeTheFirstByteIsRetried() async throws {
    let sleeps = SleepRecorder()
    let transport = FlakyTransport([
      .fail(URLError(.networkConnectionLost)),
      .reply(Fixture.textReply(["reconnected"])),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let response = try await session.respond(to: "Hello.")
    #expect(response.content == "reconnected")
    #expect((await transport.requestCount) == 2)
  }

  @Test func aDropAfterTheResponseStartedButBeforeAnyDeltaIsRetried() async throws {
    let sleeps = SleepRecorder()
    let transport = FlakyTransport([
      .drop(after: Self.created, error: URLError(.networkConnectionLost)),
      .reply(Fixture.textReply(["second try"])),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let response = try await session.respond(to: "Hello.")
    #expect(response.content == "second try")
    #expect((await transport.requestCount) == 2)
  }

  @Test func anInStreamRateLimitBeforeAnyContentIsRetried() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .sse([
        #"{"type":"response.created","response":{"id":"resp_rl","model":"gpt-6-luna"}}"#,
        #"{"type":"response.failed","response":{"id":"resp_rl","status":"failed","error":{"code":"rate_limit_exceeded","message":"Too many requests"}}}"#,
      ]),
      Fixture.textReply(["ok"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let response = try await session.respond(to: "Hello.")
    #expect(response.content == "ok")
    #expect((await transport.requestBodies).count == 2)
  }

  // MARK: - Not retried

  @Test func aDropAfterADeltaIsNotRetried() async throws {
    let sleeps = SleepRecorder()
    let transport = FlakyTransport([
      .drop(after: Self.created + Self.delta, error: URLError(.networkConnectionLost)),
      .reply(Fixture.textReply(["must not be used"])),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let error = await failure(of: session)
    #expect(error != nil)
    #expect((await transport.requestCount) == 1)
    #expect((await sleeps.delays).isEmpty)
  }

  @Test func anInStreamFailureAfterADeltaIsNotRetried() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .sse([
        #"{"type":"response.created","response":{"id":"resp_x","model":"gpt-6-luna"}}"#,
        #"{"type":"response.output_text.delta","delta":"Half an ans"}"#,
        #"{"type":"error","code":"server_error","message":"The server had an error"}"#,
      ]),
      Fixture.textReply(["must not be used"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    #expect(await failure(of: session) != nil)
    #expect((await transport.requestBodies).count == 1)
  }

  @Test(arguments: [400, 401, 402, 403, 404])
  func clientErrorsAreNotRetried(status: Int) async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: status, body: Fixture.errorBody("No.")),
      Fixture.textReply(["must not be used"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    #expect(await failure(of: session) != nil)
    #expect((await transport.requestBodies).count == 1)
  }

  @Test func anInsufficientQuota429IsNotRetried() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .error(
        status: 429,
        body: Fixture.errorBody(
          "You exceeded your current quota.", type: "insufficient_quota", code: "insufficient_quota"
        ),
        headers: ["retry-after": "1"]
      ),
      Fixture.textReply(["must not be used"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    #expect(await failure(of: session) as? OpenAIError == .insufficientCredits())
    #expect((await transport.requestBodies).count == 1)
  }

  @Test func aRateLimitBeyondTheServerDelayCapFailsWithItsResetDate() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 429, body: Self.rateLimited, headers: ["retry-after": "60"]),
      Fixture.textReply(["must not be used"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let error = await failure(of: session)
    guard case .rateLimited(let value)? = error as? LanguageModelError else {
      Issue.record("expected rateLimited, got \(String(describing: error))")
      return
    }
    #expect(value.resetDate != nil)
    #expect((await transport.requestBodies).count == 1)
  }

  @Test func exhaustedRetriesReportTheirAttemptsOnTheError() async throws {
    let sleeps = SleepRecorder()
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 429, body: Self.rateLimited, headers: ["retry-after": "0"]),
      .error(status: 429, body: Self.rateLimited, headers: ["retry-after": "0"]),
      .error(status: 429, body: Self.rateLimited, headers: ["retry-after": "0"]),
      Fixture.textReply(["must not be used"]),
    ])
    let session = makeSession(transport, retry: recording(into: sleeps))
    let error = try #require(await failure(of: session) as? LanguageModelError)
    #expect(error.openAIMetadata[OpenAIErrorMetadata.attempts] as? Int == 3)
    #expect((await transport.requestBodies).count == 3)
  }

  @Test func aDisabledPolicyFailsOnTheFirstAttempt() async throws {
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 503, body: Self.unavailable),
      Fixture.textReply(["must not be used"]),
    ])
    let session = makeSession(transport, retry: .disabled)
    #expect(
      await failure(of: session) as? OpenAIError
        == .http(status: 503, message: "The server is overloaded"))
    #expect((await transport.requestBodies).count == 1)
  }

  @Test func cancellationDuringBackoffEndsWithoutAnotherRequest() async throws {
    let (started, signal) = AsyncStream<TimeInterval>.makeStream()
    var policy = OpenAIRetryPolicy(initialBackoff: 30, maxBackoff: 30, maxTotalWait: 60)
    policy.environment = RetryEnvironment(
      sleep: { delay in
        signal.yield(delay)
        try await Task.sleep(for: .seconds(delay))
      },
      random: { 0 }
    )
    let transport = ScriptedOpenAITransport(replies: [
      .error(status: 503, body: Self.unavailable),
      Fixture.textReply(["never reached"]),
    ])
    let session = makeSession(transport, retry: policy)
    let clock = ContinuousClock()
    let start = clock.now

    let task = Task { try await session.respond(to: "Wait for me.").content }
    var waits = started.makeAsyncIterator()
    let delay = await waits.next()
    #expect(delay == 30)
    task.cancel()
    let result = await task.result

    #expect(clock.now - start < .seconds(20), "the backoff was not cancelled")
    switch result {
    case .success:
      Issue.record("a cancelled request succeeded")
    case .failure(let error):
      #expect(error is CancellationError, "cancellation surfaced as \(error)")
    }
    #expect((await transport.requests).count == 1)
    #expect((await transport.remainingReplyCount) == 1)
  }

  // MARK: - Policy arithmetic

  @Test func delaysFollowTheBackoffJitterAndBudget() throws {
    let policy = OpenAIRetryPolicy.default
    let now = Date()
    let server = APIError(kind: .server, message: "x", statusCode: 503)
    #expect(policy.delay(beforeRetry: 1, after: server, waited: 0, now: now, random: 0) == 0.5)
    #expect(policy.delay(beforeRetry: 2, after: server, waited: 0, now: now, random: 0) == 1.0)
    let jittered = try #require(
      policy.delay(beforeRetry: 1, after: server, waited: 0, now: now, random: 1))
    #expect(abs(jittered - 0.4) < 1e-9)
    #expect(policy.delay(beforeRetry: 3, after: server, waited: 0, now: now, random: 0) == nil)
    #expect(policy.delay(beforeRetry: 1, after: server, waited: 11.8, now: now, random: 0) == nil)

    var limited = APIError(kind: .rateLimit, message: "x", statusCode: 429)
    limited.resetDate = now.addingTimeInterval(3)
    let serverWait = try #require(
      policy.delay(beforeRetry: 1, after: limited, waited: 0, now: now, random: 0.9))
    #expect(abs(serverWait - 3) < 1e-6, "a server-named wait is exact, without jitter")
    #expect(
      policy.delay(beforeRetry: 1, after: CancellationError(), waited: 0, now: now, random: 0)
        == nil)
    #expect(
      policy.delay(
        beforeRetry: 1, after: URLError(.networkConnectionLost), waited: 0, now: now, random: 0)
        == 0.5)
    #expect(
      policy.delay(
        beforeRetry: 1, after: URLError(.notConnectedToInternet), waited: 0, now: now, random: 0)
        == nil)
    let notImplemented = APIError(kind: .server, message: "x", statusCode: 501)
    #expect(
      policy.delay(beforeRetry: 1, after: notImplemented, waited: 0, now: now, random: 0) == nil)
  }

  @Test func retriesAreOnByDefaultAndPartOfTheExecutorKey() {
    #expect(OpenAIRequestOptions.default.retry == .default)
    #expect(OpenAIRetryPolicy.default.maxRetries == 2)
    let transport = ScriptedOpenAITransport()
    let on = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("k"), transport: transport)
    #expect(on.executorConfiguration.requestOptions.retry == .default)
    #expect(
      OpenAIRequestOptions(retry: .disabled) != OpenAIRequestOptions(retry: .default)
    )
  }
}
