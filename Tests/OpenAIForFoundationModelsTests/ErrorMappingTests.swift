import Foundation
import FoundationModels
import Testing

@testable import OpenAIAPI
@_spi(Testing) @testable import OpenAIForFoundationModels

/// Item 6: Foundation Models errors where the SDK has a case, every one with
/// OpenAI's details in its metadata; `OpenAIError` for credentials, quota and
/// the rest. Retries are off, so each failure is the first attempt's.
@Suite struct ErrorMappingTests {
  private func failure(_ replies: [ScriptedOpenAITransport.Reply]) async -> (any Error)? {
    let transport = ScriptedOpenAITransport(replies: replies)
    let session = LanguageModelSession(model: Fixture.model(transport: transport))
    do {
      _ = try await session.respond(to: "Fail.")
      return nil
    } catch {
      return error
    }
  }

  private func modelError(_ replies: [ScriptedOpenAITransport.Reply]) async throws -> LanguageModelError {
    let error = await failure(replies)
    return try #require(error as? LanguageModelError, "got \(String(describing: error))")
  }

  @Test func a429WithRetryAfterIsRateLimitedWithItsResetDateAndDetails() async throws {
    let start = Date()
    let error = try await modelError([
      .error(
        status: 429,
        body: Fixture.errorBody("Rate limit reached for requests", type: "requests", code: "rate_limit_exceeded"),
        headers: ["retry-after": "7", "x-request-id": "req_abc"]
      )
    ])
    guard case .rateLimited(let value) = error else {
      Issue.record("expected rateLimited, got \(error)")
      return
    }
    let reset = try #require(value.resetDate)
    #expect(abs(reset.timeIntervalSince(start) - 7) < 3)
    #expect(error.openAIStatusCode == 429)
    let metadata = error.openAIMetadata
    #expect(metadata[OpenAIErrorMetadata.errorCode] as? String == "rate_limit_exceeded")
    #expect(metadata[OpenAIErrorMetadata.errorType] as? String == "requests")
    #expect(metadata[OpenAIErrorMetadata.requestID] as? String == "req_abc")
    #expect(metadata[OpenAIErrorMetadata.retryAfterSeconds] as? Double == 7)
    #expect(metadata[OpenAIErrorMetadata.attempts] as? Int == 1)
    #expect(error.openAIError == .http(status: 429, message: "Rate limit reached for requests"))
  }

  @Test func retryAfterMillisecondsAndRateLimitResetHeadersSetTheResetDate() async throws {
    let start = Date()
    let milliseconds = try await modelError([
      .error(
        status: 429,
        body: Fixture.errorBody("Slow down", code: "rate_limit_exceeded"),
        headers: ["retry-after-ms": "1500"]
      )
    ])
    #expect(milliseconds.openAIMetadata[OpenAIErrorMetadata.retryAfterSeconds] as? Double == 1.5)

    let tokens = try await modelError([
      .error(
        status: 429,
        body: Fixture.errorBody("Slow down", code: "rate_limit_exceeded"),
        headers: [
          "x-ratelimit-reset-requests": "1s",
          "x-ratelimit-remaining-requests": "12",
          "x-ratelimit-reset-tokens": "6m0s",
          "x-ratelimit-remaining-tokens": "0",
        ]
      )
    ])
    guard case .rateLimited(let value) = tokens, let reset = value.resetDate else {
      Issue.record("expected a rate limit with a reset date, got \(tokens)")
      return
    }
    #expect(abs(reset.timeIntervalSince(start) - 360) < 3)
  }

  @Test func quotaAndBillingAreNotRateLimits() async throws {
    let quota = await failure([
      .error(
        status: 429,
        body: Fixture.errorBody("You exceeded your current quota.", type: "insufficient_quota", code: "insufficient_quota")
      )
    ])
    #expect(quota as? OpenAIError == .insufficientCredits)
    let billing = await failure([.error(status: 402, body: Fixture.errorBody("Payment required"))])
    #expect(billing as? OpenAIError == .insufficientCredits)
  }

  @Test(arguments: [408, 504])
  func gatewayAndRequestTimeoutsAreTimeouts(status: Int) async throws {
    let error = try await modelError([
      .error(status: status, body: Fixture.errorBody("Timed out", type: "server_error"))
    ])
    guard case .timeout = error else {
      Issue.record("expected timeout, got \(error)")
      return
    }
    #expect(error.openAIStatusCode == status)
  }

  @Test func credentialsComeFromTheStatusNotFromWordsInTheMessage() async throws {
    let unauthorized = await failure([.error(status: 401, body: Fixture.errorBody("Incorrect API key provided."))])
    #expect(unauthorized as? OpenAIError == .missingOrInvalidCredential)

    // 0.1.0 read "api key" and "quota" anywhere in a message.
    let message = "The api key header is ignored for this quota project parameter."
    let invalid = await failure([.error(status: 400, body: Fixture.errorBody(message))])
    #expect(invalid as? OpenAIError == .http(status: 400, message: message))
  }

  @Test func aRefusalIsTheNativeRefusal() async throws {
    let error = try await modelError([
      .sse([
        #"{"type":"response.created","response":{"id":"resp_ref","model":"gpt-6-luna"}}"#,
        #"{"type":"response.completed","response":{"id":"resp_ref","status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"I can't help with that."}]}]}}"#,
      ])
    ])
    guard case .refusal = error else {
      Issue.record("expected refusal, got \(error)")
      return
    }
    #expect(error.openAIMetadata[OpenAIErrorMetadata.refusal] as? String == "I can't help with that.")
    #expect(error.openAIMetadata[OpenAIErrorMetadata.responseID] as? String == "resp_ref")
    #expect(error.openAIError == .refusal(message: "I can't help with that."))
  }

  @Test func aContentFilterStopIsAGuardrailViolation() async throws {
    let error = try await modelError([
      .sse([
        #"{"type":"response.incomplete","response":{"id":"resp_cf","status":"incomplete","incomplete_details":{"reason":"content_filter"}}}"#
      ])
    ])
    guard case .guardrailViolation = error else {
      Issue.record("expected guardrailViolation, got \(error)")
      return
    }
    #expect(error.openAIMetadata[OpenAIErrorMetadata.responseID] as? String == "resp_cf")
    #expect(error.openAIMetadata[OpenAIErrorMetadata.incompleteReason] as? String == "content_filter")

    // A length stop stays an incomplete response.
    let length = await failure([
      .sse([
        #"{"type":"response.incomplete","response":{"id":"resp_len","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}}"#
      ])
    ])
    #expect(length as? OpenAIError == .incomplete(reason: "max_output_tokens"))
  }

  @Test func aFlaggedPromptIsAGuardrailViolation() async throws {
    let error = try await modelError([
      .error(
        status: 400,
        body: Fixture.errorBody(
          "Invalid prompt: your prompt was flagged as potentially violating our usage policy.",
          code: "invalid_prompt"
        )
      )
    ])
    guard case .guardrailViolation = error else {
      Issue.record("expected guardrailViolation, got \(error)")
      return
    }
    #expect(error.openAIMetadata[OpenAIErrorMetadata.errorCode] as? String == "invalid_prompt")
  }

  @Test func contextOverflowCarriesTheSizesOpenAIStates() async throws {
    let error = try await modelError([
      .error(
        status: 400,
        body: Fixture.errorBody(
          "This model's maximum context length is 128000 tokens. However, your messages resulted in 130500 tokens.",
          code: "context_length_exceeded",
          param: "input"
        ),
        headers: ["x-request-id": "req_ctx"]
      )
    ])
    guard case .contextSizeExceeded(let value) = error else {
      Issue.record("expected contextSizeExceeded, got \(error)")
      return
    }
    #expect(value.contextSize == 128_000)
    #expect(value.tokenCount == 130_500)
    #expect(error.openAIMetadata[OpenAIErrorMetadata.param] as? String == "input")
    #expect(error.openAIMetadata[OpenAIErrorMetadata.requestID] as? String == "req_ctx")
  }

  @Test func anInStreamFailureKeepsTheRequestAndResponseIDs() async throws {
    let error = try await modelError([
      .sse(
        [
          #"{"type":"response.created","response":{"id":"resp_fail","model":"gpt-6-luna"}}"#,
          #"{"type":"response.failed","response":{"id":"resp_fail","status":"failed","error":{"code":"rate_limit_exceeded","message":"Too many requests"}}}"#,
        ],
        headers: ["x-request-id": "req_stream"]
      )
    ])
    guard case .rateLimited = error else {
      Issue.record("expected rateLimited, got \(error)")
      return
    }
    #expect(error.openAIMetadata[OpenAIErrorMetadata.requestID] as? String == "req_stream")
    #expect(error.openAIMetadata[OpenAIErrorMetadata.responseID] as? String == "resp_fail")
    #expect(error.openAIStatusCode == nil)
  }

  @Test func capabilityGatesUseTheNativeErrorForEveryCapability() throws {
    let plain = OpenAIModel(id: "plain", capabilities: .unknown)
    let schema = try GenerationSchema(
      root: DynamicGenerationSchema(name: "Result", properties: []),
      dependencies: []
    )
    let cases: [(LanguageModelExecutorGenerationRequest, LanguageModelCapabilities.Capability)] = [
      (Fixture.request([Fixture.prompt("x")], tools: [try Fixture.toolDefinition("echo")]), .toolCalling),
      (Fixture.request([Fixture.prompt("x")], schema: schema), .guidedGeneration),
    ]
    for (request, capability) in cases {
      do {
        _ = try RequestBuilder.build(from: request, model: plain, strictCapabilities: true)
        Issue.record("\(capability) was not gated")
      } catch LanguageModelError.unsupportedCapability(let value) {
        #expect(value.capability == capability)
      }
    }
  }
}
