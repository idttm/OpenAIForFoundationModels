// The names this package's own code and tests used before the client became
// public (0.4.0). Package access only: an app never sees them, so they cannot
// make its own `Configuration`, `ToolDefinition` or `APIError` ambiguous.

package typealias Configuration = OpenAIClient.Configuration
package typealias HTTPTransport = OpenAIHTTPTransport
package typealias APIError = OpenAIAPIError
package typealias ResponseRequest = OpenAIResponseRequest
package typealias ResponseInputItem = OpenAIResponseInputItem
package typealias MessageRole = OpenAIMessageRole
package typealias InputContent = OpenAIInputContent
package typealias InputContentPart = OpenAIInputContentPart
package typealias ResponseTool = OpenAIResponseTool
package typealias ToolDefinition = OpenAIFunctionTool
package typealias ToolChoice = OpenAIToolChoice
package typealias TextConfiguration = OpenAITextConfiguration
package typealias ResponseFormat = OpenAIResponseFormat
package typealias ReasoningConfig = OpenAIReasoningConfig
package typealias ResponseObject = OpenAIResponse
package typealias ResponseSummary = OpenAIResponseSummary
package typealias ResponseIncompleteDetails = OpenAIResponseIncompleteDetails
package typealias ResponseOutputItem = OpenAIResponseOutputItem
package typealias ResponseSummaryPart = OpenAIResponseSummaryPart
package typealias ResponseContent = OpenAIResponseContent
package typealias ResponseUsage = OpenAIResponseUsage
package typealias ResponseErrorPayload = OpenAIResponseErrorPayload
package typealias ResponseStreamEvent = OpenAIResponseStreamEvent
package typealias ModelDescriptor = OpenAIModelDescriptor
