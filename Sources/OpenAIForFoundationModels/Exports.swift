/// Re-export the low-level Responses client (`OpenAIClient`, its request,
/// response and error types) and the public JSON values used by schema and
/// tool-facing APIs, so apps generally need only
/// `import OpenAIForFoundationModels`. An app that wants only the client can
/// depend on the `OpenAIAPI` product instead, without Foundation Models.
@_exported import OpenAIAPI
