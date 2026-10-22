# Catalog and capabilities

`OpenAIModelCatalog` loads `GET /v1/models`, caches the result for one hour by
default, and coalesces refreshes through actor isolation.

```swift
let catalog = try OpenAIModelCatalog(auth: .apiKey(apiKey))
let models = try await catalog.refresh()

let agents = await catalog.models(for: .agent)
let reasoning = await catalog.models(for: .reasoning)
let selected = try await catalog.resolve(id: "gpt-5-mini")
```

## Why capabilities are inferred

The Models endpoint returns model identity, creation time, and ownership. It
does not expose a complete matrix for Responses, tools, images, reasoning, or
Structured Outputs. The bridge therefore infers capabilities from the id:

- a documented family (`gpt-6*`, `gpt-5*`, `gpt-4.1*`, `gpt-4o*`, `gpt-4`,
  `o1`/`o3`/`o4*`) gets that family's capabilities and reasoning efforts
  (for example `gpt-6-astra` takes no `none` effort);
- an id for a non-chat surface (embeddings, audio, images, moderation,
  realtime, …) gets `Capabilities.unknown` and is left out of the catalog;
- any other id gets `Capabilities.permissiveUnknown` (tools, structured
  output, images, reasoning and web search are sent; sampling parameters are
  not), so a model newer than the table works and stays in the catalog.

For an internal deployment with known behavior, pass an explicit profile:

```swift
let deployment = OpenAIModel(
  id: "my-deployment",
  capabilities: .init(
    toolCalling: true,
    guidedGeneration: true,
    vision: false,
    reasoning: false,
    sampling: true,
    webSearch: true
  )
)
```

`strictCapabilities` defaults to `true`. If a request asks for a feature the
profile does not advertise (tools, images, structured output, or a fixed
`reasoning:`), the bridge throws `LanguageModelError.unsupportedCapability`
locally instead of sending a guess to the API. A Foundation Models
`reasoningLevel` hint on a model without reasoning is dropped, never thrown.

`resolveIfPresent` is useful for user-entered IDs. It returns an id-only model
value (family capabilities, or permissive for an unknown family) when the ID is
absent from a successfully loaded catalog; transport and authentication
failures still throw.
