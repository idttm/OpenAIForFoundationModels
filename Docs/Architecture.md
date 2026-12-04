# Architecture

```text
LanguageModelSession
  → OpenAILanguageModel
  → OpenAIExecutor
  → RequestBuilder
  → OpenAIClient
  → POST /v1/responses
  → semantic SSE events
  → EventTranslator
  → Foundation Models generation channel
```

## Package boundary

`OpenAIAPI` has no Foundation Models dependency. It owns HTTP configuration,
request encoding, response decoding, Models DTOs, semantic stream events, and
SSE framing, and the rules both paths share: where a key may be sent
(`EndpointRule`, wrapped by `EndpointPolicy`), header sanitising, and the retry
rule (`OpenAIRetryPolicy`). Since 0.4.0 it is public (`OpenAIClient` and its prefixed
request, response and error types; library product `OpenAIAPI`) and
re-exported by `OpenAIForFoundationModels`. Its types carry an `OpenAI` prefix
so an app's own names never become ambiguous.

`OpenAIForFoundationModels` owns Apple-framework integration:

- `RequestBuilder` maps a `Transcript` to Responses input items.
- `ReasoningPolicy` resolves fixed and per-request effort.
- Foundation Models tool schemas become strict Responses function tools.
- `GenerationSchema` becomes Responses `text.format`.
- Attachments become PNG data URLs when vision is supported.
- `OpenAIStepPolicy` decides, once per request, the callable tools
  (`allowed_tools`), `tool_choice`, `parallel_tool_calls` and a one-off
  instruction; `OpenAIRequestMetadata` keys carry per-request values.
- The request builder repairs tool-call pairing (orphan calls, orphan
  outputs, repeated `call_id`s) and sends a step's reasoning items back
  before its function calls.
- `EventTranslator` emits text, reasoning and tool arguments, stores each
  step's reasoning items (`id`, `encrypted_content`, summary) on the
  transcript, and ends each step with one `updateUsage` on the step's entry
  (the tool-calls entry for a tool round, so no empty response entry is
  created), with the host price from `OpenAIPricing` when one is set. The
  27.1 SDK exports `updateUsage`; 0.1.0's metadata-only workaround is gone,
  though the `openai.usage.*` keys stay on the entry metadata. A step's
  `url_citation`s (hosted web search) are recorded the same way, under
  `openai.citations`.
- The executor retries per `OpenAIRetryPolicy` while nothing reached the
  session, and corrects a rejected reasoning setting once.
- `ErrorMapper` throws `LanguageModelError` wherever the SDK has a case, with
  OpenAI's details in its metadata, and never lets the client's wire
  errors escape.

## Conversation state

The bridge sends the Foundation Models transcript on each request and defaults
to `store: false`. It does not depend on `previous_response_id`, which keeps
conversation state under the app’s control and allows the SwiftData demo to
rehydrate a session locally.

Rendered reasoning entries are not replayed. Responses reasoning items can
contain provider-authored opaque data that the Foundation Models transcript
does not expose losslessly.

## Concurrency

- `OpenAIModelCatalog` is an actor and caches one in-flight refresh.
- Streaming uses `AsyncThrowingStream`.
- Terminating a consumer cancels its producer task.
- The URLSession byte bridge checks cancellation between bytes and events.
- The demo’s controllers are `@MainActor`; networking remains asynchronous.

## Security boundary

`EndpointPolicy` restricts direct keys to the exact official host. Relay URLs
must use HTTPS, except loopback HTTP for local development. Protected headers
are always re-applied after caller extras are sanitized.
