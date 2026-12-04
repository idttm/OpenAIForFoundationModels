# OpenAI for Foundation Models

[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-Apple%20OS%2027-lightgrey.svg)](Package.swift)
[![Swift](https://img.shields.io/badge/Swift-6.2+-orange.svg)](Package.swift)

Use OpenAI models through Apple’s Foundation Models framework. The package
adapts OpenAI’s Responses API to `LanguageModel`, so apps can use
`LanguageModelSession` for streaming text, typed generation, client-side tools,
reasoning, image input, and OpenAI-hosted web search.

This is an OpenAI-only implementation: requests go to `POST /v1/responses`,
model discovery uses `GET /v1/models`, and no router, third-party provider, or
fallback-provider configuration is present.

> The bridge targets the server-side language-model APIs in Apple OS 27
> and requires the selected stable Xcode 27 or later toolchain. Compatibility
> is checked against the selected Xcode SDK.

This is an independent community project. It is not affiliated with, endorsed
by, or sponsored by OpenAI or Apple. OpenAI, Apple, and their product names are
trademarks of their respective owners.

## What is included

- `OpenAIAPI`: dependency-injectable Responses API and Models client
- `OpenAIForFoundationModels`: `LanguageModel` and `LanguageModelExecutor`
- Semantic SSE parsing for Responses events
- Transcript mapping for developer, user, assistant, reasoning and
  function-call items, with orphan calls and outputs repaired before sending
- Strict function tools (or, opt-in, tools sent as declared) and Structured
  Outputs
- Reasoning effort per model and per request, reasoning items replayed with
  their tool calls, image input, and OpenAI-hosted web search
- Token usage on `session.usage` for every step, and an optional host price
  for per-step and per-turn cost
- A per-step policy (tools, `tool_choice`, `parallel_tool_calls`, a one-off
  instruction) and per-request options through `metadata:`
- Retries before any content reached the session, and Foundation Models errors
  (`LanguageModelError`) with OpenAI's details in their metadata
- A public HTTP transport hook and a scripted transport for host tests
- Actor-isolated model catalog; ids newer than the family table still work
- API-key endpoint allow-listing and sanitized relay headers
- SwiftUI + SwiftData iOS demo with persistent local conversations
- Offline Swift Testing coverage; no test requires an API key

## Requirements

- Swift 6.2+
- Xcode 27
- iOS, macOS, visionOS, or watchOS 27 for the bridge
- An OpenAI API key for development, or an authenticated relay for a shipping app

## Add the package

While developing locally:

```swift
dependencies: [
  .package(path: "../OpenAIForFoundationModels")
]
```

For a published release:

```swift
dependencies: [
  .package(
    url: "https://github.com/idttm/OpenAIForFoundationModels.git",
    from: "0.3.0"
  )
]
```

Source and releases are published at
[github.com/idttm/OpenAIForFoundationModels](https://github.com/idttm/OpenAIForFoundationModels).

## Quick start

```swift
import FoundationModels
import OpenAIForFoundationModels

let model = OpenAILanguageModel(
  name: "gpt-6-luna",
  auth: .apiKey(apiKey),
  reasoning: .effort(.medium)
)

let session = LanguageModelSession(model: model)
let response = try await session.respond(
  to: "Plan a focused weekend in Kyoto."
)
print(response.content)
```

Streaming uses the Foundation Models API:

```swift
for try await partial in session.streamResponse(to: "Explain SSE briefly.") {
  print(partial.content)
}
```

## Tools, web search, and typed output

Client-side tools remain ordinary Foundation Models `Tool` values:

```swift
let model = OpenAILanguageModel(
  name: "gpt-5-mini",
  auth: .apiKey(apiKey),
  builtInTools: [.webSearch]
)
let session = LanguageModelSession(
  model: model,
  tools: [myClockTool],
  instructions: "Use tools only when they improve the answer."
)
```

Guided generation is translated to Responses `text.format` with a strict JSON
schema:

```swift
@Generable
struct Itinerary {
  var destination: String
  var highlights: [String]
}

let result = try await session.respond(
  to: "Create a three-day itinerary.",
  generating: Itinerary.self
)
```

## Model catalog

OpenAI’s Models endpoint provides identity and ownership, not a capability
matrix. Capabilities therefore come from the model id:

- a documented family (`gpt-6*`, `gpt-5*`, `gpt-4.1*`, `gpt-4o*`, `gpt-4`,
  `o1`/`o3`/`o4*`) gets that family’s capabilities and reasoning efforts;
- an id for a non-chat surface (embeddings, audio, images, moderation,
  realtime, …) gets none;
- any other id gets `OpenAIModel.Capabilities.permissiveUnknown`: tools,
  structured output, images, reasoning and web search are sent and OpenAI
  decides, so a model newer than the table works without a package update.

```swift
let catalog = try OpenAIModelCatalog(auth: .apiKey(apiKey))
let models = try await catalog.refresh()
let reasoningModels = await catalog.models(for: .reasoning)
let selected = try await catalog.resolve(id: "gpt-6-luna")

let model = OpenAILanguageModel(
  catalogModel: selected,
  auth: .apiKey(apiKey)
)
```

`catalogModel:` uses the model’s suggested effort as a default that a
`ContextOptions.reasoningLevel` hint or a request’s effort still overrides.

`strictCapabilities` defaults to `true`: a request that needs a capability
the model’s capabilities lack (tools, images, structured output, or a fixed
`reasoning:`) throws `LanguageModelError.unsupportedCapability` before
anything is sent. A framework reasoning hint on a model without reasoning is
dropped, never thrown. Pass an `OpenAIModel` with explicit `capabilities:` for
a custom deployment.

## Per-request options

Values that change per conversation or per turn go in the `metadata:` of
`respond` / `streamResponse`, so every conversation shares one executor (and
one `URLSession`):

```swift
let response = try await session.respond(
  to: prompt,
  metadata: [
    OpenAIRequestMetadata.promptCacheKey: conversationID,    // prompt_cache_key
    OpenAIRequestMetadata.safetyIdentifier: hashedUserID,    // safety_identifier
    OpenAIRequestMetadata.reasoningEffort: "low",            // reasoning.effort
  ]
)
```

A request effort wins over the model’s `reasoning:` and over a
`reasoningLevel` hint, and is clamped to the efforts the model takes
(`gpt-6-astra`, for example, takes no `none`). If OpenAI still rejects a
reasoning setting (an effort, a summary for an unverified organization, or
encrypted reasoning on a model without reasoning), the request is sent again
with the setting corrected from OpenAI’s error, at most two different
corrections per request, and the executor remembers the rejection so later
steps leave the setting out.

Within a turn, each tool round’s reasoning items go back with that round, in
the order OpenAI produced them (reasoning, a preamble message, the calls,
with their item ids), and only to the same model id. A round whose calls
were trimmed, or that ran a hosted tool the transcript does not record, goes
back without its reasoning; earlier turns always do. If OpenAI rejects a
replayed item, the request is sent once more without reasoning items or
item ids.

Reasoning summaries are opt-in: `OpenAIRequestOptions(reasoningSummary: .auto)`.

## Per-step policy

Foundation Models sends one request per step of a turn (each tool round and
the answer). An `OpenAIStepPolicy` shapes each one:

```swift
let policy = OpenAIStepPolicy { step in
  // Until the turn's first tool call, a tool must be called.
  if step.toolCalls.isEmpty { return OpenAIStepDecision(toolChoice: .required) }
  // After a read, only the read tools stay callable.
  if step.toolCalls.contains(where: { $0.name.hasPrefix("read_") }) {
    return OpenAIStepDecision(tools: .only(step.enabledToolNames.filter { $0.hasPrefix("read_") }))
  }
  // Past six steps, answer without tools.
  if step.stepIndex >= 6 {
    return OpenAIStepDecision(tools: .none, instruction: "Answer now.")
  }
  return .default
}
let options = OpenAIRequestOptions(stepPolicy: policy)  // one value, reused
let model = OpenAILanguageModel(
  name: "gpt-6-luna",
  auth: .apiKey(apiKey),
  requestOptions: options
)
```

- `.only(names)` keeps every enabled tool in `tools` (so OpenAI’s prompt
  cache keeps its prefix) and restricts calls with
  `tool_choice: {"type": "allowed_tools", "mode": "auto" | "required", "tools": […]}`;
  built-in web search stays callable. `.none` sends no tools at all.
  Two options change this: `removesUncallableTools` lists only the callable
  tools instead of `allowed_tools`, and `listsToolsOnToolFreeSteps` keeps the
  tools listed on a `.none` step with `tool_choice: "none"`, so the prompt
  cache keeps its prefix (see [API reference](Docs/APIReference.md#tool-listing-options)).
- `toolChoice`: `.fromGenerationOptions`, `.auto`, `.required`, `.none`, or
  `.function(name)`.
- `parallelToolCalls` (default `true`, as in 0.1.0) and a one-off
  `instruction`, sent as a final developer message and never stored in the
  transcript.

The policy runs once per request, before sending; a retry reuses its
decision. Create **one** policy and reuse it: policies are equal only by
identity and are part of the executor configuration, so a new policy per turn
means a new executor per turn. Keep per-turn state in your own store, keyed
by a value you pass in `metadata:`; the policy reads it from
`step.metadata`.

The same holds for every value with an identity: build the model once per
configuration, or reuse its parts. A new `OpenAIStepPolicy`, `OpenAIPricing`
or `OpenAITransportHandle` value means a new executor (and a new
`URLSession`). Pass one `OpenAITransportHandle` as `transport:` to give
several model values one executor; a bare transport is wrapped in a new
handle each time.

## Usage and cost

Every step reports OpenAI’s token counts once (input, cached input, output,
reasoning), so `session.usage` sums every tool round. OpenAI reports tokens,
not money; give the model a price to get cost:

```swift
// Created once and reused (see "Per-step policy" on executor identity).
let pricing = OpenAIPricing { model, usage in
  guard let price = prices[model] else { return nil }
  let fresh = usage.inputTokens - usage.cachedInputTokens
  return (Double(fresh) * price.input + Double(usage.cachedInputTokens) * price.cached
    + Double(usage.outputTokens) * price.output) / 1_000_000
}
let options = OpenAIRequestOptions(pricing: pricing)
let model = OpenAILanguageModel(
  name: "gpt-6-luna",
  auth: .apiKey(apiKey),
  requestOptions: options
)

let response = try await session.respond(to: "…")
let turn = OpenAIUsageMetadata.costOfTurn(from: response.usage)   // all tool rounds
let spent = OpenAIUsageMetadata.totalCost(in: session.transcript) // the session
```

Each step’s cost is `OpenAIUsageMetadata.cost` on its usage and transcript
entry; the last step of a turn also carries `OpenAIUsageMetadata.turnCost`.
A refused or incomplete response still reports its usage before the error,
and the error carries the same tokens and cost.

## Errors and retries

Failures are Foundation Models errors where the SDK has a case:

| OpenAI | Thrown |
|---|---|
| 429 rate limit | `LanguageModelError.rateLimited` with `resetDate` from `retry-after-ms`, `retry-after` or `x-ratelimit-reset-*` |
| 408, 504, timeouts | `LanguageModelError.timeout` |
| context window exceeded | `LanguageModelError.contextSizeExceeded`, with the sizes when OpenAI states them |
| refusal | `LanguageModelError.refusal` |
| `content_filter`, flagged prompt | `LanguageModelError.guardrailViolation` |
| capability gate | `LanguageModelError.unsupportedCapability` |
| 401 | `OpenAIError.missingOrInvalidCredential` |
| `insufficient_quota` (a 429), 402 | `OpenAIError.insufficientCredits` (not a rate limit) |
| other HTTP, network, incomplete | `OpenAIError` |

Every error carries OpenAI’s details: status, `code`, `type`, `param`,
`x-request-id`, the response id, the attempt count, and the tokens and cost
of a refused or incomplete response that still used them. On a
`LanguageModelError` they are in its metadata (`OpenAIErrorMetadata`;
`error.openAIStatusCode`, `error.openAIMetadata`). An `OpenAIError` carries
them as the last associated value of its case (`error.details`,
`error.metadata`); match a case without it, and equality ignores it:

```swift
do { … }
catch OpenAIError.insufficientCredits { showBilling() }
catch let error as OpenAIError {
  log(error.details?.requestID)
  if case .http(let status, _, _) = error, status >= 500 { retryLater() }
}
```

Rate limits, 408, 500, 502, 503, 504 and lost connections are retried while
no content has reached the session yet (two retries by default, honouring
the server’s wait); never after the first delta and never on cancellation.
`OpenAIRequestOptions(retry: .disabled)` turns this off. A connection lost
after `response.created`, while the model reasons silently or runs a hosted
web search, is retried too, and OpenAI may bill the abandoned attempt; the
step’s `OpenAIUsageMetadata.attempts` shows when that happened.

## Testing with a scripted transport

`transport:` takes any `OpenAIHTTPTransport`. The scripted one replays
Responses streams and records every request body:

```swift
@_spi(Testing) import OpenAIForFoundationModels

let transport = ScriptedOpenAITransport(replies: [
  .sse([
    #"{"type":"response.output_text.delta","delta":"Hello"}"#,
    #"{"type":"response.completed","response":{"id":"resp_1","status":"completed"}}"#,
  ]),
])
let model = OpenAILanguageModel(name: "gpt-6-luna", auth: .apiKey("test"), transport: transport)
_ = try await LanguageModelSession(model: model).respond(to: "Hi")
let body = try await transport.requestJSON(at: 0)
```

## Authentication and privacy

Direct API-key mode is for development. It only permits
`https://api.openai.com` and protects authorization and account-scoping
headers from per-request overrides.

```swift
.apiKey(apiKey)
```

For a distributed app, use a relay that adds the OpenAI credential server-side:

```swift
let model = OpenAILanguageModel(
  name: "gpt-5-mini",
  auth: .proxied(headers: ["X-App-Token": relayToken]),
  baseURL: URL(string: "https://api.example.com/openai/v1")!
)
```

Responses are sent with `store: false` by default. The demo stores conversation
history locally with SwiftData and stores credentials in Keychain.

See [Docs/SECURITY.md](Docs/SECURITY.md) before shipping.

## Run the examples

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export OPENAI_API_KEY=YOUR_API_KEY

swift run OpenAIExample --model gpt-5-mini --prompt "Say hello."
swift run OpenAIExample --list --use-case reasoning
```

The iOS demo project is generated with XcodeGen and checks in the generated
project:

```sh
cd Examples/DemoApp
xcodegen generate
open OpenAIDemo.xcodeproj
```

Save a development key in Settings or configure an HTTPS relay. The app includes
persistent chat, live model catalog, function-tool, guided-generation, and
Dynamic Profiles labs, architecture notes, and privacy controls.

## Benchmarks

On a private set of 19 multi-step agent requests in a production iOS app,
version 0.3.0 on `gpt-6-luna` was in the same quality band as the app's
hand-written Chat Completions loop (0.895 and 0.895 per run, against 0.947,
0.842 and 0.947) and answered every request. Its cost per task was about
1.6 times the hand-written loop's with a cold prompt cache and about 0.6
times with a warm one. [Docs/Benchmarks.md](Docs/Benchmarks.md) has the
numbers, what each 0.3 option did (one of them did almost nothing), the
caveats and what helped; [Examples/AgentBenchmark](Examples/AgentBenchmark)
is a runnable stand-in with invented scenarios
(`swift run AgentBenchmark --list`).

## Validate

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./scripts/release-check.sh
```

The release check scans repository hygiene, lints Swift sources, runs all
offline package tests, and builds the checked-in demo project for an iOS
Simulator without code signing or rewriting local project settings.

## Documentation

- [Getting started](Docs/GettingStarted.md)
- [Architecture](Docs/Architecture.md)
- [API reference](Docs/APIReference.md)
- [Catalog and capabilities](Docs/CatalogAndCapabilities.md)
- [Demo app](Docs/DemoApp.md)
- [Security](Docs/SECURITY.md)
- [Testing](Docs/Testing.md)
- [Benchmarks](Docs/Benchmarks.md)
- [Publishing](Docs/Publishing.md)
- [Support](SUPPORT.md)
- [Contributing](CONTRIBUTING.md)
- [Code of Conduct](CODE_OF_CONDUCT.md)

OpenAI API behavior is based on the official
[Responses](https://developers.openai.com/api/reference/resources/responses/methods/create),
[streaming](https://developers.openai.com/api/docs/guides/streaming-responses),
[function calling](https://developers.openai.com/api/docs/guides/function-calling),
and [Structured Outputs](https://developers.openai.com/api/docs/guides/structured-outputs)
documentation.
