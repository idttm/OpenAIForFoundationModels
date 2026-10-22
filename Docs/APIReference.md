# API reference

## `OpenAILanguageModel`

The public Foundation Models adapter.

```swift
OpenAILanguageModel(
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
)
```

There are convenience initializers for a model ID string and a catalog-backed
model (`catalogModel:`, whose suggested effort is a default a request can
override).

## `OpenAIRequestOptions`

- `retry: OpenAIRetryPolicy` — retries before any content reached the session (`.default`:
  two; `.disabled`).
- `stepPolicy: OpenAIStepPolicy?` — per-request tools, `tool_choice`,
  `parallel_tool_calls` and instruction (`OpenAIStepContext` →
  `OpenAIStepDecision`).
- `pricing: OpenAIPricing?` — `(model, OpenAIUsage) -> Double?`; cost per step
  and per turn in `OpenAIUsageMetadata`.
- `reasoningSummary: OpenAIReasoning.Summary?` — `reasoning.summary`, opt-in.

## `OpenAIRequestMetadata`

Keys for the `metadata:` of `respond` / `streamResponse`:
`promptCacheKey` (`prompt_cache_key`), `safetyIdentifier`
(`safety_identifier`), `reasoningEffort` (`reasoning.effort`).

## `OpenAIHTTPTransport`

The HTTP seam (`data(for:)`, `bytes(for:)`), carried in the executor
configuration as an identity-hashed `OpenAITransportHandle`.
`@_spi(Testing) ScriptedOpenAITransport` replays scripted replies and records
request bodies.

## `AuthMode`

- `.apiKey(String)`: development credential; exact official HTTPS host only
- `.proxied(headers:)`: relay-managed credential; protected headers stripped

Descriptions redact credential values.

## `OpenAIModel`

Model identity and `Capabilities`:

- `toolCalling`
- `guidedGeneration`
- `vision`
- `reasoning`
- `sampling`
- `webSearch`

`uiConfiguration` provides display-ready feature state and reasoning effort
options.

## `OpenAIModelCatalog`

- `refresh(force:)`
- `models()`
- `models(for:)`
- `models(matching:)`
- `model(id:)`
- `resolve(id:refreshIfNeeded:)`
- `resolveIfPresent(id:refreshIfNeeded:)`

`ModelUseCase` presets: chat, agent, reasoning, multimodal, and structured.

## `OpenAIReasoning`

- `.automatic`
- `.effort(.max | .xhigh | .high | .medium | .low | .minimal | .none)`
- `.disabled`

A fixed value on the model takes priority over a Foundation Models request
hint. Unsupported efforts clamp to the nearest advertised effort.

## `OpenAIBuiltInTool`

`.webSearch` adds the OpenAI-hosted `web_search` tool. Foundation Models `Tool`
values remain client-side function tools.

## Errors

Failures are `LanguageModelError` wherever the SDK has a case: rate limits
(`.rateLimited` with `resetDate`), timeouts (408, 504), context overflow
(`.contextSizeExceeded` with OpenAI's stated sizes), refusals (`.refusal`),
content filtering and flagged prompts (`.guardrailViolation`), and capability
gates (`.unsupportedCapability`). Each carries `OpenAIErrorMetadata` values:
status, `code`, `type`, `param`, `x-request-id`, the response id, the attempt
count, and the corresponding `OpenAIError`.

`OpenAIError` remains for credentials (401), quota and billing
(`insufficient_quota`, 402 → `.insufficientCredits`), endpoint policy, other
HTTP and network failures, empty streams and incomplete responses
(`.incomplete(reason:)`). Each case that comes from a request carries
`OpenAIError.Details` as its last associated value (defaulted, so cases
match without it and equality ignores it): status, `code`, `type`, `param`,
`x-request-id`, response id, attempts, and the tokens and cost of a response
that still used them; `error.details`, `error.metadata`.

## Compatibility notes

Conversation state is reconstructed from the Foundation Models transcript.
Responses reasoning items are stored on the transcript's reasoning entries
(`id`, `encrypted_content`, summary) and sent back before the function calls
of their step, with `include: ["reasoning.encrypted_content"]` when `store`
is false. Foundation Models per-delta token counts are placeholders; exact
Responses totals arrive once per step through `updateUsage` (and stay on the
entry as `openai.usage.*` metadata).

Instruction entries retain their position in the conversation. Image input
applies its EXIF orientation, including mirrored orientations, to the encoded
pixels. Strict schemas reject unsupported compositions such as `allOf`
locally with `LanguageModelError.unsupportedGenerationGuide`, following the
[Structured Outputs subset](https://developers.openai.com/api/docs/guides/structured-outputs).

## `JSONValue`

Public, Sendable, Hashable, and Codable loose JSON used by tool and schema
surfaces.
