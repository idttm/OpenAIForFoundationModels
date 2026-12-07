# Changelog

## 0.4.0 — 2026-12-07

The Responses client under the bridge becomes a public API, for requests that
are not a `LanguageModelSession` turn: host-run function tools, a short
completion, hosted web search with its citations, and a request a host sends
itself (a background `URLSession` upload) and decodes later. Images are now
sent bounded (see Changed). Otherwise, with 0.3.0 code nothing changes: every
existing test's request bodies are the same, byte for byte.

### Added

- `OpenAIImageEncoding`, set with `OpenAIRequestOptions.images`: the longest
  edge an image is sent at (`maxLongEdge`; a smaller image is never
  enlarged), JPEG at `jpegQuality` for photos and large images with PNG kept
  for small non-photo images (`format`, `pngMaxLongEdge`), and an optional
  `detail` (`.low`, `.high`, `.auto`) on every `input_image` part. Orientation
  is baked into the pixels once, and each image is encoded once per setting:
  the result is cached by a digest of its pixels and of how they are read
  (the colour space with its profile or palette, the decode array, the
  rendering intent) and of the output format chosen, so two images with the
  same bytes in another colour space or palette never share an entry, and
  the history replayed on every step of a turn is not encoded again.
- `OpenAIImageEncoding.maxRequestBytes` (default `nil`, no bound): every
  request of a turn, each tool round included, is measured as it is about to
  be sent; while its JSON body is over the bound the oldest image still in it
  is left out, and a text part stands in its place: the attachment's label
  (`Transcript.AttachmentSegment.label`) when it has one, else
  `omittedImageText`. A body still over the bound with every image left out
  is sent as it is.
- `OpenAIClient` (module `OpenAIAPI`, now also a library product `OpenAIAPI`
  with no Foundation Models dependency, and re-exported by
  `OpenAIForFoundationModels`): `send(_:headers:)`, `stream(_:headers:)`,
  `listModels(headers:)` and `sendWithHTTPDetails(_:headers:)`, which also
  returns the HTTP status and response headers (`OpenAIHTTPReply`) for a host
  behind a proxy. Configured with `OpenAIClient.Configuration` (auth, base
  URL, organization and project); a configuration's description never
  contains the key or a relay header's value.
- One endpoint rule for the client and the session path: `.apiKey` is sent
  only to `https://api.openai.com`; `.relay(headers:)` sends the relay's own
  headers (sanitised like `AuthMode.proxied`) and no key, over HTTPS or plain
  HTTP to loopback; a relay without headers is `.relay(headers: [:])`. `send`,
  `sendWithHTTPDetails`, `stream`, `listModels` and `urlRequest(for:)` check
  it first and throw `OpenAIEndpointError` without sending anything;
  `Configuration.validate()` checks it up front.
- Opt-in retries for `send` and `sendWithHTTPDetails`:
  `Configuration.retryPolicy` takes the session's `OpenAIRetryPolicy`
  (default `.disabled`, one attempt), and `deadline:` bounds the whole call:
  an attempt still in flight at the deadline is cancelled and the call throws
  `URLError(.timedOut)`, as does a reply that arrives after it. With retries
  on, the error carries the attempt count
  (`OpenAIAPIError.attempts`, `OpenAIClient.attempts(of:)`). Streams are not
  retried.
- Send it yourself: `OpenAIClient.urlRequest(for:streaming:headers:)` returns
  the exact `URLRequest` (URL, headers, body bytes) the client would send, and
  `OpenAIClient.decodeResponse(_:from:)` /
  `decodeResponse(_:statusCode:headers:)` decode a reply the host fetched
  itself into the response or the same `OpenAIAPIError` `send` throws
  (status, `code`, `type`, request id, retry-after).
- `OpenAIResponseRequest`: plain-text input (`input: .text(…)`) or items,
  `instructions`, `max_tool_calls`, `metadata`; `system` messages;
  `input_file` content parts (`OpenAIInputFile.id`, `.data`, `.inline`); the
  hosted web search tool with `search_context_size` and an approximate
  `user_location` (`.configuredWebSearch(OpenAIWebSearchOptions)`); any other
  tool entry as raw JSON (`.raw(JSONValue)`). Bodies stay sorted-key JSON with
  every unset field omitted.
- `OpenAIResponse`: `incompleteDetails`; message text annotations
  (`OpenAIResponseAnnotation`: `url_citation` url, title, start and end
  index); `web_search_call` items' `action` (query, and sources when the
  request includes `web_search_call.action.sources`); conveniences
  `outputText`, `functionCalls` (`OpenAIFunctionCall`, with `inputItem` and
  `output(_:)` for the next request) and `citations` (`OpenAICitation`, one
  per URL in order of first appearance); `usage.cachedInputTokens` and
  `usage.reasoningTokens`.
- `functionCalls` returns only calls safe to run: a completed item (or one
  without a status) in a `completed` response. The calls of an `incomplete`
  or `failed` response, or whose item is unfinished, are in
  `unfinishedFunctionCalls`. A `function_call` without a `call_id` is never
  given one and is in neither list. A call whose `arguments` are absent or
  `null` is unfinished; arguments that are an empty (or blank) string are
  `{}`. Arguments sent as a JSON object decode as its text with sorted keys,
  every number exactly as received (`9007199254740993` stays itself), instead
  of failing the whole response; a number a host's own `JSONDecoder` cannot
  hold exactly makes the call unfinished, never altered.
  `OpenAIFunctionCall.inputItem` replays `call_id`, name and arguments
  without the `fc_` item id.
- `OpenAICitation.range` counts Unicode scalars of `outputText`, is checked
  against its own text part and shifted with checked arithmetic (a span that
  does not fit is `nil`); `startIndex`, `endIndex` and `textPartIndex` give
  OpenAI's offsets as sent and the part they index. OpenAI's own unit is not
  verified by this package.
- Requests decode losslessly: a tool entry a typed case cannot reproduce
  stays `.raw`; `OpenAIFunctionTool.strict` is optional (`nil` writes no
  key).
- `OpenAIAPIError.contextWindow` and `contextTokenCount` for a context-length
  error whose message states them, digits grouped or not (`128,000`,
  `128 000`, `128_000`); a number in another form is `nil`, never a part of
  it. `OpenAIHTTPReply` prints its status,
  request id and header names, never header values.
- An error inside a `200` stream from `OpenAIClient.stream` carries that
  response's rate-limit headers (`retry-after`, `x-ratelimit-reset-*`) as an
  HTTP error does. A session turn reads only the request id there, as in
  0.3.0.
- `listModels` decodes each row on its own: a row that does not decode or has
  no id is skipped, the others are returned in order. `OpenAIModelCatalog`
  reads the list through it, so one bad row no longer fails a catalog fetch.
- `"none"` is spelled `.disabled` where a `none` case would be read as
  `Optional.none` and send nothing: `OpenAIToolChoice.disabled`
  (`tool_choice: "none"`) and `OpenAIReasoningConfig.Effort.disabled`
  (`reasoning.effort: "none"`). The 0.3.0 session types keep their names.
- Citations on the session path: with `builtInTools: [.webSearch]`, an
  answer's `url_citation`s are recorded under `OpenAIUsageMetadata.citations`
  on the step's usage and response entry metadata, read with
  `OpenAIUsageMetadata.citations(from:)`. An answer that cites nothing has no
  such key. A step with a hosted tool item is still never replayed.

### Changed

- **Image input is bounded by default.** `OpenAIImageEncoding.default`: long
  edge at most 1568 px, JPEG at 0.8 for photos and for images over 768 px,
  PNG for smaller non-photo images, no `detail`. 0.3.x sent every image as a
  full-size PNG; `OpenAIImageEncoding.original` keeps that.
- The client's types are public under prefixed names, so importing the
  package cannot make an app's own types ambiguous: `OpenAIClient.Configuration`
  (was `Configuration`), `OpenAIAPIError` (`APIError`), `OpenAIResponseRequest`
  (`ResponseRequest`), `OpenAIResponseInputItem`, `OpenAIMessageRole`,
  `OpenAIInputContent`, `OpenAIInputContentPart`, `OpenAIResponseTool`,
  `OpenAIFunctionTool` (`ToolDefinition`), `OpenAIToolChoice`,
  `OpenAITextConfiguration`, `OpenAIResponseFormat`, `OpenAIReasoningConfig`,
  `OpenAIResponse` (`ResponseObject`), `OpenAIResponseSummary`,
  `OpenAIResponseOutputItem`, `OpenAIResponseContent`, `OpenAIResponseUsage`,
  `OpenAIResponseStreamEvent` and `OpenAIModelDescriptor`. The old names were
  never public.
- `OpenAIHTTPTransport` is declared in `OpenAIAPI` (re-exported unchanged by
  `OpenAIForFoundationModels`), so one transport serves a session, a catalog
  and an `OpenAIClient`. Code that names it unqualified is unaffected.
- `OpenAIRetryPolicy` is declared in `OpenAIAPI` too (re-exported), so the
  client and a session share one retry rule. Code that names it unqualified
  is unaffected; the spelling `OpenAIForFoundationModels.OpenAIRetryPolicy`
  no longer resolves.
- The `User-Agent` names 0.4.0.

## 0.3.0 — 2026-12-03

Three request options for agents with many tools on small models, and a fix
for the 27.2 SDKs: no transcript content is left out of a request without an
error any more. Every option is off by default: with 0.2.0 code and a
transcript without the new content, the request bodies are the same, byte for
byte.

### Added

- `OpenAIRequestOptions.strictFunctionTools` (default `true`). `false` sends
  function tools with `"strict": false` and their parameter schemas as
  declared: optional properties stay optional instead of becoming nullable
  and required, and `additionalProperties` appears only where the declaration
  has it. Tool definitions are smaller and the model can leave an optional
  argument out instead of writing `null`; OpenAI no longer guarantees that the
  arguments match the schema. Structured Outputs stay strict. Arguments decode
  the same way whether an optional is omitted or `null`.
- `OpenAIRequestOptions.listsToolsOnToolFreeSteps` (default `false`). `true`
  makes a step decided as `.none` (or `.only` with nothing callable left)
  send the same `tools` as a step with every tool callable, with
  `tool_choice: "none"`, so the request keeps the earlier steps' prompt
  prefix (and OpenAI's prompt cache) and the model still cannot call a tool.
- `OpenAIRequestOptions.removesUncallableTools` (default `false`). `true`
  makes a step decided as `.only(names)` list only the callable tools (and
  built-in tools) in `tools`, with no `allowed_tools`: the model never sees a
  tool it may not call, at the cost of a different prompt prefix whenever the
  callable set changes. The default keeps every tool listed and restricts
  calls with `allowed_tools`, which keeps the prefix cacheable.

### Fixed

- A `Transcript.Entry.data` entry (new in the iOS / macOS 27.2 SDKs) was
  dropped from the input without an error. A data entry of plain text or
  JSON (UTF-8) is now sent as assistant text in its place, as part of the
  model response it belongs to; any other content type throws
  `LanguageModelError.unsupportedTranscriptContent` naming the entry. A data
  entry is a value the model produced (`DataEntryRepresentable`), so it is
  sent with the assistant role. A step holding one is sent plainly, without
  its stored reasoning and item ids, since the stored record does not
  describe that text.
- A `Transcript.Attachment.data` attachment in a prompt is sent as text when
  it is plain text or JSON, and throws `unsupportedTranscriptContent`
  otherwise; before, it was dropped. (The framework still refuses data
  attachments before they reach the model, since the package does not opt
  into any data attachment type.)
- A transcript entry or prompt attachment of a kind this version does not
  know (a later SDK) throws `unsupportedTranscriptContent` instead of being
  dropped.
- The two compiler warnings about the unhandled `.data` cases are gone. The
  new cases are compiled only against SDKs whose FoundationModels module is
  2.1.14 or later (`canImport(FoundationModels, _version: 2.1.14)`, the 27.2
  SDKs); an older SDK, which has no such cases, skips them.

### Docs

- `Docs/Benchmarks.md`: agent-benchmark results for 0.2.0 on `gpt-6-luna`
  (pass rate per run, cost and its basis, caveats, what helped), and
  `Examples/AgentBenchmark`, a runnable benchmark with invented scenarios,
  synthetic tools, a per-step policy and offline smoke tests.
- `Docs/Benchmarks.md`: results for 0.3.0 on three sets, with the prompt
  cache priced on both paths, and what each change did: the step sentence
  that stops re-reading, tools kept on tool-free steps, non-strict tools
  (about 2%), reasoning effort `none`, the price of a cache key per
  conversation, and why request bytes must repeat.
- `Examples/AgentBenchmark` can switch on the three 0.3 options
  (`--non-strict-tools`, `--keep-tools-listed`, `--remove-uncallable-tools`),
  names the options in force in its header and shows cached input tokens.

## 0.2.0 — 2026-10-22

Makes the bridge usable for agentic apps on current OpenAI models: GPT-6
ids work, tool loops replay cleanly with their reasoning, usage and cost
reach the session, and failures are Foundation Models errors.

### Added

- `OpenAIModel.Capabilities.permissiveUnknown`: what an id outside the
  documented families gets (tools, structured output, images, reasoning and
  web search are sent; OpenAI decides). `gpt-6*` is a documented family, with
  per-family reasoning efforts (`OpenAIModel.ReasoningSupport.inferred(for:)`).
- `OpenAIRequestMetadata` keys for the `metadata:` of `respond` /
  `streamResponse`: `promptCacheKey`, `safetyIdentifier`, `reasoningEffort`.
- `OpenAIRequestOptions` (`requestOptions:` on `OpenAILanguageModel`): retries,
  a per-step policy, a host price, and opt-in reasoning summaries.
- `OpenAIStepPolicy` / `OpenAIStepContext` / `OpenAIStepDecision`: per-request
  tools (`.all` / `.only` / `.none`), `tool_choice` (`.fromGenerationOptions`,
  `.auto`, `.required`, `.none`, `.function`), `parallel_tool_calls` and a
  one-off instruction. `.only` keeps the `tools` list stable and restricts
  calls with `tool_choice: {"type": "allowed_tools", …}`.
- `OpenAIPricing`, `OpenAIUsage` and `OpenAIUsageMetadata`: per-step `cost`,
  per-turn `turnCost`, `costOfTurn(from:)`, `totalCost(in:)`,
  `attempts(from:)`.
- `OpenAIRetryPolicy`: retries of 429 (honouring `retry-after-ms`,
  `retry-after` and `x-ratelimit-reset-*`), 408, 500, 502, 503, 504 and lost
  connections, only while no content has reached the session. A connection
  lost after `response.created`, while the model reasons silently or runs a
  hosted search, is retried, and OpenAI may bill the abandoned attempt; the
  step's `OpenAIUsageMetadata.attempts` shows it.
- `OpenAIErrorMetadata` and `LanguageModelError.openAIError`,
  `.openAIStatusCode`, `.openAIMetadata`: status, `code`, `type`, `param`,
  `x-request-id`, response id and attempts on every mapped error.
- `OpenAIHTTPTransport`, `OpenAITransportHandle` and the `transport:`
  parameter (also on `OpenAIModelCatalog`); `@_spi(Testing)
  ScriptedOpenAITransport` for host tests.
- Reasoning replay: each step's Responses output items (reasoning `id`,
  `encrypted_content` and summary, preamble message and call ids, the model
  id) are stored on the transcript; within the turn, a tool round goes back
  in OpenAI's order to the same model; `include:
  ["reasoning.encrypted_content"]` with `store: false`.
- Corrections of rejected reasoning settings, at most two different ones
  per request: an unsupported effort is resent as the nearest effort OpenAI
  lists; a rejected summary is dropped; a model without encrypted reasoning
  or reasoning is resent without `include` and `reasoning`; a rejected
  replayed item is resent without reasoning items and item ids. The executor
  remembers what the model rejected, so later steps leave it out.
- `OpenAIError.Details` on every `OpenAIError` case that comes from a
  request (`error.details`, `error.metadata`): status, `code`, `type`,
  `param`, `x-request-id`, response id, attempts, and the tokens and cost of
  an incomplete response.
- `OpenAITransportHandle` is itself an `OpenAIHTTPTransport`: passed as
  `transport:` it is used as is, so model values built with one handle share
  one executor.

### Changed

- **Breaking:** a model id outside the documented families now gets
  `permissiveUnknown` instead of no capabilities, and stays in the catalog.
  Pass explicit `capabilities:` (for example `.unknown`) to restrict one.
- **Breaking:** capability gates throw
  `LanguageModelError.unsupportedCapability` (schema gates included) instead
  of `OpenAIError.unsupportedCapability` /
  `LanguageModelError.unsupportedGenerationGuide`; refusals throw
  `LanguageModelError.refusal`; content-filter stops throw
  `.guardrailViolation`; 408 and 504 throw `.timeout`. The 0.1.0 value is in
  `error.openAIError`.
- **Breaking, the public error shape:** every `OpenAIError` case that comes
  from a request gains a defaulted last associated value, `details:
  OpenAIError.Details`. `catch OpenAIError.insufficientCredits` and
  `case .insufficientCredits:` still match; bindings take one more element
  (`case .http(let status, let message, _)`), values are built with
  parentheses (`.insufficientCredits()`), and `==` ignores the details.
  Chosen over a wrapper error so that existing `catch OpenAIError.x` clauses
  keep matching instead of silently missing.
- **Breaking:** `reasoning.summary` is no longer sent unless
  `OpenAIRequestOptions.reasoningSummary` is set (OpenAI requires a verified
  organization for summaries).
- `OpenAILanguageModel(catalogModel:)` applies the suggested effort as
  `defaultReasoning`, which a `reasoningLevel` hint or a request effort
  overrides; an explicit `reasoning:` stays fixed.
- A request's effort wins over the model's `reasoning:`; efforts are clamped
  to the model family's set (`gpt-6-astra` takes no `none`).
- Token usage is sent once per step with `updateUsage`, on the tool-calls
  entry for a tool round and on the response entry otherwise, so
  `session.usage` counts every round. The `openai.usage.*` entry metadata
  stays.
- Images are oriented with Core Graphics instead of Core Image.
- User agent `OpenAIForFoundationModels/0.2.0 (Swift)`.

### Fixed

- GPT-6 and other current ids no longer throw on every tool, schema, image or
  reasoning request with the default `strictCapabilities`.
- A framework reasoning hint on a model without reasoning is dropped instead
  of throwing.
- Tool calls without outputs, outputs without calls and repeated `call_id`s
  are dropped before sending; empty assistant messages are never sent; a
  tool round no longer creates an empty response entry.
- A rate-limit error carries its `resetDate`; context-size errors carry the
  sizes OpenAI states.
- `insufficient_quota` (HTTP 429) and 402 are quota/billing errors, never
  retried as rate limits; an "api key", "credit" or "quota" in a message no
  longer decides the error kind.
- Argument fragments that arrive before a call's id and name are buffered
  instead of being announced under the item id with an empty name.
- The no-delta text fallback reads only `message` output, never reasoning
  text.
- A refused or incomplete response reports its usage (and the host's price
  for it) once before the error, and the error carries the tokens and cost;
  `response.refusal.done` waits for `response.completed`, which carries the
  usage.
- Replayed reasoning never carries a broken or foreign dependency: only
  items of the same model id and the current turn go back, a round with a
  trimmed call or an unrecorded hosted-tool item goes back without its
  reasoning and item ids, and items keep OpenAI's order instead of all
  reasoning first.
- A model that rejects encrypted reasoning is resent without `reasoning`
  too, not only without `include`.
- `tools: .none` no longer converts or capability-gates the tools it does
  not send.
- watchOS: the bridge no longer imports Core Image, which watchOS lacks.

### Not in this release

- Schema fidelity: ordered properties, `pattern` / `minimum` / `maximum` /
  `minItems` / `maxItems`, the schema's own name, non-object roots (review
  item 9).
- Image downscaling, JPEG, encode-once caching, `detail`, URL passthrough and
  labels (item 10).
- Web-search `url_citation` annotations (item 11).
- Hygiene: one `URLSession` per transport, chunked SSE parsing, a private
  `authMode`, the no-op `authenticateIfNeeded` / `prewarm`, and CI that builds
  the bridge on Xcode 27 (item 12).
- No live OpenAI request was made for this release: OpenAI's acceptance of
  replayed reasoning items with their `fc_` / `msg_` ids, of an assistant
  message in its output form, and of `allowed_tools` with GPT-6 models is
  unverified; a rejection is resent once without the replayed items.
- A step with more than one assistant message item is sent back without its
  reasoning (the transcript keeps one response entry per step).

### Verification

- Xcode 27.1 RC (27A9275), macOS 27 host: `swift test` green — 128 tests in
  18 suites (bridge) and 29 tests in 6 suites (API), all offline through the
  scripted transport and real `LanguageModelSession`s. Suites cover a GPT-6
  id end to end, pairing repair, usage and pricing per step (and on refused
  or incomplete responses), every step-policy field including
  `allowed_tools` and `.none`, metadata keys, each error mapping and the
  `OpenAIError` details, the reasoning round trip and its replay rules
  (order, model id, turn, trimmed calls, hosted tools), the reasoning
  corrections and their memory, executor identity, and the retry rules
  (before any content only, never after a delta, never on cancel).
- `swift build -c release`: clean, no warnings.
- `xcodebuild -scheme OpenAIForFoundationModels -destination
  'generic/platform=watchOS' build`: succeeded (arm64-apple-watchos27.0),
  before the review fixes.
- Live, with a real key: an app's 19-request agentic benchmark ran twice through
  `gpt-6-luna` on this package (tool loops with connector reads, per-step
  `allowed_tools`, reasoning replay, strict tool schemas): every request was
  answered and none was refused by the API.
- The iOS demo app was not rebuilt.

## 0.1.0 — 2026-09-19

### Added

- OpenAI-only Foundation Models bridge backed by `POST /v1/responses`.
- Semantic Responses SSE parsing, including text, reasoning, function-call,
  completion, usage, and error events.
- Foundation Models transcript, tool, vision, reasoning, and guided-generation
  translation.
- OpenAI model catalog with actor-isolated caching and conservative capability
  inference.
- Direct development authentication and production relay authentication.
- SwiftUI + SwiftData iOS demo with persistent chat and Keychain credentials.
- Searchable, deduplicated model selection for Settings and conversations.
- Command-line streaming and catalog example.
- Deterministic offline Swift Testing coverage and a simulator UI test.

### Fixed

- Updated transcript segment mapping for the released OS 27 SDK, which removed
  the beta-only `Transcript.Segment.custom` case.
- Truncated Responses streams now fail instead of accepting partial output as
  a complete response; flat SSE error events preserve the upstream error.
- Refusal terminal events and refusal content now surface as explicit errors
  instead of blank successful output; incomplete responses preserve their
  `incomplete_details.reason`.
- Stream metadata updates retain prior model and response identifiers while
  adding cumulative usage metadata.
- Image attachments apply all eight EXIF orientations to their encoded pixels.
- Instruction changes retain their position in conversation history.
- Unsupported strict schema compositions fail locally before a network request.
- Release verification honors the selected Xcode 27 toolchain and preserves
  local demo-project settings instead of regenerating.

- Optional Foundation Models tool parameters now encode as OpenAI strict
  required-and-nullable schema properties.
- Schema-validation errors containing “context” are no longer mislabeled as
  transcript context-window failures.
- Failed or cancelled chat requests no longer persist empty placeholder
  assistant messages.
- Keyboard dismissal uses native Return, scrolling, and presentation behavior
  without a custom oversized keyboard accessory.
- The demo creates its SwiftData Application Support directory before opening
  `default.store`, avoiding first-launch Core Data recovery errors.
- OpenAI token usage is emitted as response metadata instead of linking the
  beta-only Foundation Models `updateUsage` symbol missing from some iOS 27
  runtimes.

### Security

- Direct keys are restricted to `https://api.openai.com`.
- Relay headers cannot override authorization, content, account, or
  hop-by-hop headers.
- Credential-shaped text is redacted from public errors and debug descriptions.
- Responses use `store: false` by default.
- Publication guards check staged content and complete outgoing history, with
  local hook installation, CI checks, and synthetic regression fixtures.
