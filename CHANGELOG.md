# Changelog

## 0.2.0 — unreleased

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
  connections, only while nothing has reached the session.
- `OpenAIErrorMetadata` and `LanguageModelError.openAIError`,
  `.openAIStatusCode`, `.openAIMetadata`: status, `code`, `type`, `param`,
  `x-request-id`, response id and attempts on every mapped error.
- `OpenAIHTTPTransport`, `OpenAITransportHandle` and the `transport:`
  parameter (also on `OpenAIModelCatalog`); `@_spi(Testing)
  ScriptedOpenAITransport` for host tests.
- Reasoning replay: each step's reasoning items (`id`, `encrypted_content`,
  summary) are stored on the transcript and sent back before that step's
  function calls; `include: ["reasoning.encrypted_content"]` with
  `store: false`.
- One correction of rejected reasoning settings: an unsupported effort is
  resent as the nearest effort OpenAI lists; a rejected summary, `include` or
  reasoning parameter is dropped.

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
  replayed reasoning items with their `fc_` ids and of `allowed_tools` with
  GPT-6 models is unverified.

### Verification

- Xcode 27.1 RC (27A9275), macOS 27 host: `swift test` green — 110 tests in
  17 suites (bridge) and 29 tests in 6 suites (API), all offline through the
  scripted transport and real `LanguageModelSession`s. New suites cover a
  GPT-6 id end to end, pairing repair, usage and pricing per step, every
  step-policy field including `allowed_tools`, metadata keys, each error
  mapping, the reasoning round trip with `encrypted_content`, and the retry
  rules (before the first byte only, never after a delta, never on cancel).
- `swift build -c release`: clean, no warnings.
- `xcodebuild -scheme OpenAIForFoundationModels -destination
  'generic/platform=watchOS' build`: succeeded (arm64-apple-watchos27.0).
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
