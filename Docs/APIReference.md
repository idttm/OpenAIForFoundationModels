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
- `strictFunctionTools: Bool` — strict function tools (default `true`).
- `listsToolsOnToolFreeSteps: Bool` — a step that may call no tool still
  lists the tools, with `tool_choice: "none"` (default `false`).
- `removesUncallableTools: Bool` — a narrowed step lists only its callable
  tools instead of using `allowed_tools` (default `false`).
- `images: OpenAIImageEncoding` — image size, format and `detail` (default
  `.default`: long edge at most 1568 px, JPEG at 0.8 for photos and images
  over 768 px, PNG for small non-photo images, no `detail`; `.original` sends
  full-size PNG). Each image is encoded once and cached, so a turn's steps do
  not encode it again.
  `maxRequestBytes` bounds one request's JSON body: over it, images are left
  out oldest first, each replaced by its attachment label (or
  `omittedImageText`).

### Tool listing options

All three are off by default; with the defaults every request is the same as
in 0.2.0. Each one trades something, so turn one on when you measured the
problem it solves. [Benchmarks.md](Benchmarks.md) has what each did in one
production agent.

```swift
let options = OpenAIRequestOptions(
  stepPolicy: policy,
  strictFunctionTools: false,
  listsToolsOnToolFreeSteps: true,
  removesUncallableTools: true
)
```

**`strictFunctionTools`**

- `true` (default) sends every function tool with `"strict": true` and its
  parameter schema rewritten for strict mode: every optional property becomes
  `anyOf: [<schema>, {"type": "null"}]` and is listed in `required`, and every
  object gets `"additionalProperties": false`. OpenAI guarantees that the
  arguments match the schema, and the model writes every optional argument,
  as `null` when it has no value.
- `false` sends `"strict": false` and the schema as the tool declares it:
  optional properties are neither nullable nor `required`, and
  `additionalProperties` appears only where the declaration has it.
- When to use it: tools with many optional parameters, where the strict
  rewrite makes every request larger and the model spends output on `null`
  arguments. The arguments are no longer guaranteed to match the schema; they
  are still decoded into the tool's `Arguments`, and one that does not decode
  fails that tool call. Whether an optional argument is omitted or `null`, it
  decodes as `nil`.
- Cache: the tools are part of the prompt prefix either way; the option
  changes their size, not their stability.
- Structured Outputs (`text.format`) are always strict.

**`listsToolsOnToolFreeSteps`**

- `false` (default): a step decided as `.none`, or `.only` with nothing
  callable left, sends neither `tools` nor `tool_choice`.
- `true`: such a step sends the same `tools` as a step with every tool
  callable (built-in tools included), the same `parallel_tool_calls`, and
  `tool_choice: "none"`. The step's own `toolChoice` is ignored. A model that
  cannot take function tools still gets no tools.
- When to use it: a closing step that answers without tools (a step limit, a
  final summary) after tool rounds. Without tools the request's prefix differs
  from every earlier step's, so it can miss OpenAI's prompt cache and send
  its input uncached; with the tools listed it can reuse the cached prefix.
- Cost: the tool definitions stay in that request's input (cached when the
  earlier steps were).

**`removesUncallableTools`**

- `false` (default): `.only(names)` lists every enabled tool and restricts
  calls with `tool_choice: {"type": "allowed_tools", …}`. The prefix is the
  same from step to step, so the prompt cache keeps working, but the model
  still sees tools it may not call.
- `true`: `.only(names)` lists only the callable function tools (and built-in
  tools) and sends no `allowed_tools`. `tool_choice` is sent as with every
  tool callable: `.fromGenerationOptions` follows `toolCallingMode`, and a
  named function that is not callable falls back to it.
- When to use it: a small model that keeps re-reading or reaching for a tool
  it can see but may not call, instead of answering.
- Cost: every change of the callable set changes the prompt prefix, so those
  requests reuse less of the cache. `.all` and `.none` steps are unchanged.

With both `listsToolsOnToolFreeSteps` and `removesUncallableTools`, a
tool-free step lists every enabled tool, as a `.all` step does.

## `OpenAIRequestMetadata`

Keys for the `metadata:` of `respond` / `streamResponse`:
`promptCacheKey` (`prompt_cache_key`), `safetyIdentifier`
(`safety_identifier`), `reasoningEffort` (`reasoning.effort`).

## `OpenAIHTTPTransport`

The HTTP seam (`data(for:)`, `bytes(for:)`), declared in `OpenAIAPI` and
shared by `OpenAIClient`, the executor and the catalog. The executor
configuration carries it as an identity-hashed `OpenAITransportHandle`.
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
pixels, then is sized and encoded by `OpenAIRequestOptions.images`. Strict schemas reject unsupported compositions such as `allOf`
locally with `LanguageModelError.unsupportedGenerationGuide`, following the
[Structured Outputs subset](https://developers.openai.com/api/docs/guides/structured-outputs).

## `OpenAIClient` (module `OpenAIAPI`)

The Responses client, without Foundation Models (product `OpenAIAPI`; also
re-exported by `OpenAIForFoundationModels`).

```swift
OpenAIClient(configuration: OpenAIClient.Configuration, session: URLSession = .shared)
OpenAIClient(configuration: OpenAIClient.Configuration, transport: any OpenAIHTTPTransport)

func send(_: OpenAIResponseRequest, headers: [String: String] = [:], deadline: Date? = nil)
  async throws -> OpenAIResponse
func sendWithHTTPDetails(_: OpenAIResponseRequest, headers: [String: String] = [:],
  deadline: Date? = nil)
  async throws -> OpenAIHTTPReply<OpenAIResponse>          // body, statusCode, headers, requestID
func stream(_: OpenAIResponseRequest, headers: [String: String] = [:])
  -> AsyncThrowingStream<OpenAIResponseStreamEvent, Error>
func listModels(headers: [String: String] = [:]) async throws -> [OpenAIModelDescriptor]

// Send it yourself (a background URLSession upload):
func urlRequest(for: OpenAIResponseRequest, streaming: Bool = false,
  headers: [String: String] = [:]) throws -> URLRequest
static func decodeResponse(_: Data, from: HTTPURLResponse) throws -> OpenAIResponse
static func decodeResponse(_: Data, statusCode: Int, headers: [String: String] = [:])
  throws -> OpenAIResponse
static func attempts(of: any Error) -> Int?                // with retries on
```

`OpenAIClient.Configuration`: `auth`, `baseURL`, `organizationID`,
`projectID`, `retryPolicy` (`OpenAIRetryPolicy`, default `.disabled`);
`validate()` throws `OpenAIEndpointError` for a pairing the client refuses.
Extra headers cannot replace the auth, account, `Content-Type` or
`User-Agent` headers.

- `.apiKey(String)` sends `Authorization: Bearer …` and only to
  `https://api.openai.com` (`EndpointPolicy`'s rule).
- `.relay(headers:)` sends no key from the package: the relay's headers,
  sanitised like `AuthMode.proxied`'s, to an HTTPS base URL or plain HTTP on
  loopback; with no headers, `.relay(headers: [:])`.
- Every request path (`send*`, `stream`, `listModels`, `urlRequest(for:)`)
  validates first; a refused configuration sends nothing.

Retries (`send`, `sendWithHTTPDetails` only): the session's rule — 408, 429,
500, 502, 503, 504 and a lost connection, `retry-after` honoured up to
`maxServerDelay`, exponential backoff, `maxRetries`, `maxTotalWait`.
`deadline` ends the whole call: no attempt or wait runs past it, an attempt
still in flight at the deadline is cancelled, and the call then throws
`URLError(.timedOut)` (so does a reply that arrives after it). With
retries on, the error carries the attempt count (`OpenAIAPIError.attempts`,
or `OpenAIClient.attemptsUserInfoKey` in a `URLError`'s `userInfo`).

`OpenAIResponseRequest`: `model`, `input` (`.text(String)` or
`.items([OpenAIResponseInputItem])`), `instructions`, `tools`
(`.function(OpenAIFunctionTool)`, `.webSearch`,
`.configuredWebSearch(OpenAIWebSearchOptions)`, `.raw(JSONValue)`),
`toolChoice` (`.auto`, `.disabled` for `"none"`, `.required`,
`.function(name:)`, `.allowedTools`), `include`, `maxOutputTokens`,
`maxToolCalls`, `reasoning` (`OpenAIReasoningConfig`: effort, with
`.disabled` for `"none"`, and summary), `store`, `temperature`, `topP`,
`parallelToolCalls`, `text` (JSON mode or schema), `promptCacheKey`,
`safetyIdentifier`, `metadata`. Encoded with sorted keys; unset fields are
omitted.

`OpenAIResponseInputItem`: `.message(role:content:)` (`system`, `developer`,
`user`, `assistant`; text or `input_text` / `input_image` / `input_file`
parts), `.functionCall`, `.functionCallOutput`, `.reasoning` (replayed
`encrypted_content`), `.outputMessage`.

Tools decode losslessly: an entry becomes a typed case only when that case
encodes back to the same JSON, otherwise it stays `.raw`.
`OpenAIFunctionTool.strict` is `Bool?`: `nil` writes no `strict` key.

`OpenAIResponse`: `id`, `status`, `incompleteDetails`, `model`, `output`
(`OpenAIResponseOutputItem`: messages with `OpenAIResponseAnnotation`s,
function calls, reasoning items, `web_search_call` items with their
`OpenAIWebSearchAction`), `usage`, `error`; conveniences `outputText`,
`functionCalls`, `unfinishedFunctionCalls` and `citations`.

- `functionCalls` (`OpenAIFunctionCall`: `id`, `callID`, `name`,
  `arguments`, `status`): only calls safe to run, a completed item (or one
  without a status) in a `completed` response, in order. A call of an
  `incomplete` or `failed` response, or whose item is not completed, is in
  `unfinishedFunctionCalls`. A `function_call` without a `call_id` is in
  neither. A call whose `arguments` are absent or `null` is unfinished; an
  empty (or blank) string is `{}`. Arguments sent as a JSON object become
  its text with sorted keys and every number exactly as received; through a
  host's own `JSONDecoder`, a number `Decimal` may not hold exactly (38 or
  more significant digits, or 10^38 or more) makes the call unfinished.
  `inputItem` replays `call_id`, name and arguments, without the item id.
- `citations` (`OpenAICitation`): `url`, `title`, `range` (Unicode scalars of
  `outputText`; `nil` unless the span fits its own text part), and as sent:
  `startIndex`, `endIndex`, `textPartIndex` (the position of the
  `output_text` part they index). OpenAI's own unit is not verified by this
  package. One per URL in order of first appearance.

Errors are `OpenAIAPIError`: `kind`, `message`, `statusCode`, `code`, `type`,
`param`, `requestID`, `retryAfterSeconds`, `resetDate`, `metadata`, `usage`,
`attempts` (with client retries on), and for a context-length error
`contextWindow` and `contextTokenCount` when the message states them (plain
or thousands-grouped digits; another form is `nil`). An error inside a `200`
stream carries that response's request id and rate-limit headers.
`listModels` skips a row that does not decode or has no id.
`OpenAIHTTPReply` prints its status, request id and header names only.
A `LanguageModelSession` never throws this type; it maps it to the errors
below.

## Citations on the session path

With `builtInTools: [.webSearch]`, a step's `url_citation`s are recorded under
`OpenAIUsageMetadata.citations` on its usage and response-entry metadata,
next to the token counts. `OpenAIUsageMetadata.citations(from:)` reads them
(from a `LanguageModelSession.Usage` or a metadata dictionary) as
`[OpenAICitation]`. Absent when the answer cites nothing.

## `JSONValue`

Public, Sendable, Hashable, and Codable loose JSON used by tool and schema
surfaces.
