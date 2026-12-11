import Foundation

// MARK: - Strict Swift 6 Sendable JSON Value

/// Type-safe `Sendable` JSON tree for arbitrary tool schemas, arguments, and API pass-through fields.
public enum JSONValue: Codable, Sendable, Hashable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let obj) = self { return obj }
        return nil
    }

    public func toJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    public static func fromJSONString(_ json: String) -> JSONValue? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }
}

// MARK: - OpenAI Wire Types

public enum OpenAIMessageContent: Codable, Sendable, Hashable {
    case text(String)
    case parts([OpenAIContentPart])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .text(str)
        } else if let parts = try? container.decode([OpenAIContentPart].self) {
            self = .parts(parts)
        } else if container.decodeNil() {
            self = .text("")
        } else {
            throw DecodingError.typeMismatch(
                OpenAIMessageContent.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected String or [OpenAIContentPart]")
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .parts(let p): try container.encode(p)
        }
    }

    public var plainText: String {
        switch self {
        case .text(let s):
            return s
        case .parts(let parts):
            return parts.compactMap(\.text).joined(separator: "\n")
        }
    }
}

public struct OpenAIContentPart: Codable, Sendable, Hashable {
    public let type: String
    public let text: String?
    public let imageURL: OpenAIImageURL?

    enum CodingKeys: String, CodingKey {
        case type, text
        case imageURL = "image_url"
    }

    public init(type: String = "text", text: String? = nil, imageURL: OpenAIImageURL? = nil) {
        self.type = type
        self.text = text
        self.imageURL = imageURL
    }
}

public struct OpenAIImageURL: Codable, Sendable, Hashable {
    public let url: String
    public let detail: String?

    public init(url: String, detail: String? = nil) {
        self.url = url
        self.detail = detail
    }
}

public struct OpenAIToolCallFunction: Codable, Sendable, Hashable {
    public let name: String
    public let arguments: String

    public init(name: String, arguments: String) {
        self.name = name
        self.arguments = arguments
    }
}

public struct OpenAIToolCall: Codable, Sendable, Hashable {
    public let id: String
    public let type: String
    public let function: OpenAIToolCallFunction

    public init(id: String, type: String = "function", function: OpenAIToolCallFunction) {
        self.id = id
        self.type = type
        self.function = function
    }
}

public struct OpenAIMessage: Codable, Sendable, Hashable {
    public let role: String
    public let content: OpenAIMessageContent?
    public let name: String?
    public let toolCalls: [OpenAIToolCall]?
    public let toolCallID: String?

    enum CodingKeys: String, CodingKey {
        case role, content, name
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
    }

    public init(
        role: String,
        content: OpenAIMessageContent? = nil,
        name: String? = nil,
        toolCalls: [OpenAIToolCall]? = nil,
        toolCallID: String? = nil
    ) {
        self.role = role
        self.content = content
        self.name = name
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }
}

public struct OpenAIToolFunction: Codable, Sendable, Hashable {
    public let name: String
    public let description: String?
    public let parameters: [String: JSONValue]?

    public init(name: String, description: String? = nil, parameters: [String: JSONValue]? = nil) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

public struct OpenAITool: Codable, Sendable, Hashable {
    public let type: String
    public let function: OpenAIToolFunction

    public init(type: String = "function", function: OpenAIToolFunction) {
        self.type = type
        self.function = function
    }
}

public enum OpenAIToolChoice: Codable, Sendable, Hashable {
    case auto
    case none
    case required
    case function(name: String)

    private struct FunctionChoiceObj: Codable {
        let type: String
        let function: NameBox
        struct NameBox: Codable { let name: String }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            switch str {
            case "none": self = .none
            case "required": self = .required
            default: self = .auto
            }
            return
        }
        let obj = try container.decode(FunctionChoiceObj.self)
        self = .function(name: obj.function.name)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .auto: try container.encode("auto")
        case .none: try container.encode("none")
        case .required: try container.encode("required")
        case .function(let name):
            try container.encode(FunctionChoiceObj(type: "function", function: .init(name: name)))
        }
    }
}

public enum OpenAIStop: Codable, Sendable, Hashable {
    case single(String)
    case multiple([String])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) {
            self = .single(s)
        } else {
            self = .multiple(try container.decode([String].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let s): try container.encode(s)
        case .multiple(let arr): try container.encode(arr)
        }
    }

    public var asArray: [String] {
        switch self {
        case .single(let s): return [s]
        case .multiple(let arr): return arr
        }
    }
}

public struct OpenAIStreamOptions: Codable, Sendable, Hashable {
    public let includeUsage: Bool?

    enum CodingKeys: String, CodingKey {
        case includeUsage = "include_usage"
    }

    public init(includeUsage: Bool? = true) {
        self.includeUsage = includeUsage
    }
}

public struct OpenAIChatCompletionRequest: Codable, Sendable, Hashable {
    public var model: String
    public var messages: [OpenAIMessage]
    public var tools: [OpenAITool]?
    public var toolChoice: OpenAIToolChoice?
    public var temperature: Double?
    public var topP: Double?
    public var maxTokens: Int?
    public var maxCompletionTokens: Int?
    public var stream: Bool?
    public var streamOptions: OpenAIStreamOptions?
    public var stop: OpenAIStop?
    public var seed: Int?
    public var presencePenalty: Double?
    public var frequencyPenalty: Double?

    enum CodingKeys: String, CodingKey {
        case model, messages, tools, temperature, stream, stop, seed
        case toolChoice = "tool_choice"
        case topP = "top_p"
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
        case streamOptions = "stream_options"
        case presencePenalty = "presence_penalty"
        case frequencyPenalty = "frequency_penalty"
    }

    public init(
        model: String,
        messages: [OpenAIMessage],
        tools: [OpenAITool]? = nil,
        toolChoice: OpenAIToolChoice? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        maxTokens: Int? = nil,
        maxCompletionTokens: Int? = nil,
        stream: Bool? = nil,
        streamOptions: OpenAIStreamOptions? = nil,
        stop: OpenAIStop? = nil,
        seed: Int? = nil,
        presencePenalty: Double? = nil,
        frequencyPenalty: Double? = nil
    ) {
        self.model = model
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
        self.temperature = temperature
        self.topP = topP
        self.maxTokens = maxTokens
        self.maxCompletionTokens = maxCompletionTokens
        self.stream = stream
        self.streamOptions = streamOptions
        self.stop = stop
        self.seed = seed
        self.presencePenalty = presencePenalty
        self.frequencyPenalty = frequencyPenalty
    }
}

public struct OpenAIUsage: Codable, Sendable, Hashable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }

    public init(promptTokens: Int, completionTokens: Int, totalTokens: Int? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens ?? (promptTokens + completionTokens)
    }
}

public struct OpenAIChatChoice: Codable, Sendable, Hashable {
    public let index: Int
    public let message: OpenAIMessage
    public let finishReason: String?

    enum CodingKeys: String, CodingKey {
        case index, message
        case finishReason = "finish_reason"
    }

    public init(index: Int = 0, message: OpenAIMessage, finishReason: String? = "stop") {
        self.index = index
        self.message = message
        self.finishReason = finishReason
    }
}

public struct OpenAIChatCompletionResponse: Codable, Sendable, Hashable {
    public let id: String
    public let object: String
    public let created: Int
    public let model: String
    public let choices: [OpenAIChatChoice]
    public let usage: OpenAIUsage?

    public init(
        id: String = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        object: String = "chat.completion",
        created: Int = Int(Date().timeIntervalSince1970),
        model: String,
        choices: [OpenAIChatChoice],
        usage: OpenAIUsage? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.model = model
        self.choices = choices
        self.usage = usage
    }
}

// MARK: - OpenAI Streaming Chunk Types

public struct OpenAIChatChunkToolCallFunction: Codable, Sendable, Hashable {
    public let name: String?
    public let arguments: String?

    public init(name: String? = nil, arguments: String? = nil) {
        self.name = name
        self.arguments = arguments
    }
}

public struct OpenAIChatChunkToolCall: Codable, Sendable, Hashable {
    public let index: Int
    public let id: String?
    public let type: String?
    public let function: OpenAIChatChunkToolCallFunction?

    public init(index: Int, id: String? = nil, type: String? = nil, function: OpenAIChatChunkToolCallFunction? = nil) {
        self.index = index
        self.id = id
        self.type = type
        self.function = function
    }
}

public struct OpenAIChatChunkDelta: Codable, Sendable, Hashable {
    public let role: String?
    public let content: String?
    public let toolCalls: [OpenAIChatChunkToolCall]?

    enum CodingKeys: String, CodingKey {
        case role, content
        case toolCalls = "tool_calls"
    }

    public init(role: String? = nil, content: String? = nil, toolCalls: [OpenAIChatChunkToolCall]? = nil) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
    }
}

public struct OpenAIChatChunkChoice: Codable, Sendable, Hashable {
    public let index: Int
    public let delta: OpenAIChatChunkDelta
    public let finishReason: String?

    enum CodingKeys: String, CodingKey {
        case index, delta
        case finishReason = "finish_reason"
    }

    public init(index: Int = 0, delta: OpenAIChatChunkDelta, finishReason: String? = nil) {
        self.index = index
        self.delta = delta
        self.finishReason = finishReason
    }
}

public struct OpenAIChatCompletionChunk: Codable, Sendable, Hashable {
    public let id: String
    public let object: String
    public let created: Int
    public let model: String
    public let choices: [OpenAIChatChunkChoice]
    public let usage: OpenAIUsage?

    public init(
        id: String,
        object: String = "chat.completion.chunk",
        created: Int = Int(Date().timeIntervalSince1970),
        model: String,
        choices: [OpenAIChatChunkChoice],
        usage: OpenAIUsage? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.model = model
        self.choices = choices
        self.usage = usage
    }
}

// MARK: - OpenAI Legacy Completions, Embeddings, & Models List

public struct OpenAICompletionRequest: Codable, Sendable, Hashable {
    public var model: String
    public var prompt: JSONValue
    public var maxTokens: Int?
    public var temperature: Double?
    public var topP: Double?
    public var stream: Bool?
    public var stop: OpenAIStop?

    enum CodingKeys: String, CodingKey {
        case model, prompt, temperature, stream, stop
        case maxTokens = "max_tokens"
        case topP = "top_p"
    }

    public init(
        model: String,
        prompt: JSONValue,
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        stream: Bool? = nil,
        stop: OpenAIStop? = nil
    ) {
        self.model = model
        self.prompt = prompt
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.stream = stream
        self.stop = stop
    }
}

public struct OpenAICompletionChoice: Codable, Sendable, Hashable {
    public let text: String
    public let index: Int
    public let finishReason: String?

    enum CodingKeys: String, CodingKey {
        case text, index
        case finishReason = "finish_reason"
    }

    public init(text: String, index: Int = 0, finishReason: String? = "stop") {
        self.text = text
        self.index = index
        self.finishReason = finishReason
    }
}

public struct OpenAICompletionResponse: Codable, Sendable, Hashable {
    public let id: String
    public let object: String
    public let created: Int
    public let model: String
    public let choices: [OpenAICompletionChoice]
    public let usage: OpenAIUsage?

    public init(
        id: String = "cmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        object: String = "text_completion",
        created: Int = Int(Date().timeIntervalSince1970),
        model: String,
        choices: [OpenAICompletionChoice],
        usage: OpenAIUsage? = nil
    ) {
        self.id = id
        self.object = object
        self.created = created
        self.model = model
        self.choices = choices
        self.usage = usage
    }
}

public struct OpenAIEmbeddingRequest: Codable, Sendable, Hashable {
    public var model: String
    public var input: JSONValue
    public var encodingFormat: String?
    public var dimensions: Int?

    enum CodingKeys: String, CodingKey {
        case model, input, dimensions
        case encodingFormat = "encoding_format"
    }

    public init(model: String, input: JSONValue, encodingFormat: String? = nil, dimensions: Int? = nil) {
        self.model = model
        self.input = input
        self.encodingFormat = encodingFormat
        self.dimensions = dimensions
    }
}

public struct OpenAIEmbeddingData: Codable, Sendable, Hashable {
    public let object: String
    public let embedding: [Double]
    public let index: Int

    public init(object: String = "embedding", embedding: [Double], index: Int = 0) {
        self.object = object
        self.embedding = embedding
        self.index = index
    }
}

public struct OpenAIEmbeddingResponse: Codable, Sendable, Hashable {
    public let object: String
    public let data: [OpenAIEmbeddingData]
    public let model: String
    public let usage: OpenAIUsage?

    public init(object: String = "list", data: [OpenAIEmbeddingData], model: String, usage: OpenAIUsage? = nil) {
        self.object = object
        self.data = data
        self.model = model
        self.usage = usage
    }
}

public struct OpenAIModelObject: Codable, Sendable, Hashable {
    public let id: String
    public let object: String
    public let created: Int
    public let ownedBy: String

    enum CodingKeys: String, CodingKey {
        case id, object, created
        case ownedBy = "owned_by"
    }

    public init(id: String, object: String = "model", created: Int = 0, ownedBy: String) {
        self.id = id
        self.object = object
        self.created = created
        self.ownedBy = ownedBy
    }
}

public struct OpenAIModelsListResponse: Codable, Sendable, Hashable {
    public let object: String
    public let data: [OpenAIModelObject]

    public init(object: String = "list", data: [OpenAIModelObject]) {
        self.object = object
        self.data = data
    }
}

// MARK: - Anthropic `/v1/messages` Wire Types

public struct AnthropicTextBlock: Codable, Sendable, Hashable {
    public let type: String
    public let text: String

    public init(type: String = "text", text: String) {
        self.type = type
        self.text = text
    }
}

public enum AnthropicSystemPrompt: Codable, Sendable, Hashable {
    case text(String)
    case blocks([AnthropicTextBlock])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .text(str)
        } else {
            self = .blocks(try container.decode([AnthropicTextBlock].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .blocks(let b): try container.encode(b)
        }
    }

    public var combinedText: String {
        switch self {
        case .text(let s): return s
        case .blocks(let blocks): return blocks.map(\.text).joined(separator: "\n\n")
        }
    }
}

public struct AnthropicImageSource: Codable, Sendable, Hashable {
    public let type: String
    public let mediaType: String?
    public let data: String?
    public let url: String?

    enum CodingKeys: String, CodingKey {
        case type, data, url
        case mediaType = "media_type"
    }

    public init(type: String = "base64", mediaType: String? = nil, data: String? = nil, url: String? = nil) {
        self.type = type
        self.mediaType = mediaType
        self.data = data
        self.url = url
    }
}

public enum AnthropicToolResultContent: Codable, Sendable, Hashable {
    case text(String)
    case blocks([AnthropicTextBlock])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .text(str)
        } else if let blocks = try? container.decode([AnthropicTextBlock].self) {
            self = .blocks(blocks)
        } else if container.decodeNil() {
            self = .text("")
        } else {
            throw DecodingError.typeMismatch(
                AnthropicToolResultContent.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Expected String or [AnthropicTextBlock]")
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .blocks(let b): try container.encode(b)
        }
    }

    public var plainText: String {
        switch self {
        case .text(let s): return s
        case .blocks(let blocks): return blocks.map(\.text).joined(separator: "\n")
        }
    }
}

public enum AnthropicContentBlock: Codable, Sendable, Hashable {
    case text(String)
    case thinking(String)
    case image(AnthropicImageSource)
    case toolUse(id: String, name: String, input: [String: JSONValue])
    case toolResult(toolUseID: String, content: AnthropicToolResultContent?, isError: Bool?)

    private enum CodingKeys: String, CodingKey {
        case type, text, thinking, source, id, name, input, content
        case toolUseID = "tool_use_id"
        case isError = "is_error"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "thinking":
            self = .thinking(try container.decode(String.self, forKey: .thinking))
        case "image":
            self = .image(try container.decode(AnthropicImageSource.self, forKey: .source))
        case "tool_use":
            let id = try container.decode(String.self, forKey: .id)
            let name = try container.decode(String.self, forKey: .name)
            let input = try container.decodeIfPresent([String: JSONValue].self, forKey: .input) ?? [:]
            self = .toolUse(id: id, name: name, input: input)
        case "tool_result":
            let toolUseID = try container.decode(String.self, forKey: .toolUseID)
            let content = try container.decodeIfPresent(AnthropicToolResultContent.self, forKey: .content)
            let isError = try container.decodeIfPresent(Bool.self, forKey: .isError)
            self = .toolResult(toolUseID: toolUseID, content: content, isError: isError)
        default:
            let fallbackText = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
            self = .text(fallbackText)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .thinking(let thinking):
            try container.encode("thinking", forKey: .type)
            try container.encode(thinking, forKey: .thinking)
        case .image(let source):
            try container.encode("image", forKey: .type)
            try container.encode(source, forKey: .source)
        case .toolUse(let id, let name, let input):
            try container.encode("tool_use", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(input, forKey: .input)
        case .toolResult(let toolUseID, let content, let isError):
            try container.encode("tool_result", forKey: .type)
            try container.encode(toolUseID, forKey: .toolUseID)
            try container.encodeIfPresent(content, forKey: .content)
            try container.encodeIfPresent(isError, forKey: .isError)
        }
    }
}

public enum AnthropicMessageContent: Codable, Sendable, Hashable {
    case text(String)
    case blocks([AnthropicContentBlock])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .text(str)
        } else {
            self = .blocks(try container.decode([AnthropicContentBlock].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .blocks(let b): try container.encode(b)
        }
    }
}

public struct AnthropicMessage: Codable, Sendable, Hashable {
    public let role: String
    public let content: AnthropicMessageContent

    public init(role: String, content: AnthropicMessageContent) {
        self.role = role
        self.content = content
    }
}

public struct AnthropicTool: Codable, Sendable, Hashable {
    public let name: String
    public let description: String?
    public let inputSchema: [String: JSONValue]

    enum CodingKeys: String, CodingKey {
        case name, description
        case inputSchema = "input_schema"
    }

    public init(name: String, description: String? = nil, inputSchema: [String: JSONValue]) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct AnthropicToolChoice: Codable, Sendable, Hashable {
    public let type: String
    public let name: String?

    public init(type: String, name: String? = nil) {
        self.type = type
        self.name = name
    }
}

public struct AnthropicMessagesRequest: Codable, Sendable, Hashable {
    public var model: String
    public var maxTokens: Int
    public var system: AnthropicSystemPrompt?
    public var messages: [AnthropicMessage]
    public var tools: [AnthropicTool]?
    public var toolChoice: AnthropicToolChoice?
    public var temperature: Double?
    public var topP: Double?
    public var topK: Int?
    public var stopSequences: [String]?
    public var stream: Bool?

    enum CodingKeys: String, CodingKey {
        case model, system, messages, tools, temperature, stream
        case maxTokens = "max_tokens"
        case toolChoice = "tool_choice"
        case topP = "top_p"
        case topK = "top_k"
        case stopSequences = "stop_sequences"
    }

    public init(
        model: String,
        maxTokens: Int = 4096,
        system: AnthropicSystemPrompt? = nil,
        messages: [AnthropicMessage],
        tools: [AnthropicTool]? = nil,
        toolChoice: AnthropicToolChoice? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        stopSequences: [String]? = nil,
        stream: Bool? = nil
    ) {
        self.model = model
        self.maxTokens = maxTokens
        self.system = system
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.stopSequences = stopSequences
        self.stream = stream
    }
}

public struct AnthropicUsage: Codable, Sendable, Hashable {
    public let inputTokens: Int
    public let outputTokens: Int

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
    }

    public init(inputTokens: Int, outputTokens: Int) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public struct AnthropicMessagesResponse: Codable, Sendable, Hashable {
    public let id: String
    public let type: String
    public let role: String
    public let content: [AnthropicContentBlock]
    public let model: String
    public let stopReason: String?
    public let stopSequence: String?
    public let usage: AnthropicUsage

    enum CodingKeys: String, CodingKey {
        case id, type, role, content, model, usage
        case stopReason = "stop_reason"
        case stopSequence = "stop_sequence"
    }

    public init(
        id: String = "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        type: String = "message",
        role: String = "assistant",
        content: [AnthropicContentBlock],
        model: String,
        stopReason: String? = "end_turn",
        stopSequence: String? = nil,
        usage: AnthropicUsage
    ) {
        self.id = id
        self.type = type
        self.role = role
        self.content = content
        self.model = model
        self.stopReason = stopReason
        self.stopSequence = stopSequence
        self.usage = usage
    }
}

// MARK: - Ollama Native `/api/chat` Fallback Types

public struct OllamaChatMessage: Codable, Sendable, Hashable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct OllamaChatOptions: Codable, Sendable, Hashable {
    public let temperature: Double?
    public let topP: Double?
    public let numPredict: Int?
    public let stop: [String]?

    enum CodingKeys: String, CodingKey {
        case temperature, stop
        case topP = "top_p"
        case numPredict = "num_predict"
    }

    public init(temperature: Double? = nil, topP: Double? = nil, numPredict: Int? = nil, stop: [String]? = nil) {
        self.temperature = temperature
        self.topP = topP
        self.numPredict = numPredict
        self.stop = stop
    }
}

public struct OllamaChatRequest: Codable, Sendable, Hashable {
    public let model: String
    public let messages: [OllamaChatMessage]
    public let stream: Bool
    public let options: OllamaChatOptions?

    public init(model: String, messages: [OllamaChatMessage], stream: Bool, options: OllamaChatOptions? = nil) {
        self.model = model
        self.messages = messages
        self.stream = stream
        self.options = options
    }
}

public struct OllamaChatResponse: Codable, Sendable, Hashable {
    public let model: String?
    public let message: OllamaChatMessage?
    public let done: Bool
    public let doneReason: String?
    public let promptEvalCount: Int?
    public let evalCount: Int?

    enum CodingKeys: String, CodingKey {
        case model, message, done
        case doneReason = "done_reason"
        case promptEvalCount = "prompt_eval_count"
        case evalCount = "eval_count"
    }

    public init(
        model: String? = nil,
        message: OllamaChatMessage? = nil,
        done: Bool,
        doneReason: String? = nil,
        promptEvalCount: Int? = nil,
        evalCount: Int? = nil
    ) {
        self.model = model
        self.message = message
        self.done = done
        self.doneReason = doneReason
        self.promptEvalCount = promptEvalCount
        self.evalCount = evalCount
    }
}

// MARK: - Bidirectional API Translator

public enum APITranslator: Sendable {
    // MARK: Anthropic Request -> OpenAI Request

    public static func anthropicToOpenAI(
        _ request: AnthropicMessagesRequest,
        targetModel: String? = nil
    ) -> OpenAIChatCompletionRequest {
        var openAIMessages: [OpenAIMessage] = []

        if let system = request.system {
            let sysText = system.combinedText
            if !sysText.isEmpty {
                openAIMessages.append(OpenAIMessage(role: "system", content: .text(sysText)))
            }
        }

        for msg in request.messages {
            switch msg.content {
            case .text(let text):
                openAIMessages.append(OpenAIMessage(role: msg.role, content: .text(text)))

            case .blocks(let blocks):
                if msg.role == "assistant" {
                    var textParts: [String] = []
                    var toolCalls: [OpenAIToolCall] = []

                    for block in blocks {
                        switch block {
                        case .text(let t):
                            textParts.append(t)
                        case .thinking:
                            break
                        case .toolUse(let id, let name, let input):
                            let argsJSON = JSONValue.object(input).toJSONString()
                            toolCalls.append(
                                OpenAIToolCall(
                                    id: id,
                                    type: "function",
                                    function: OpenAIToolCallFunction(name: name, arguments: argsJSON)
                                )
                            )
                        case .image, .toolResult:
                            break
                        }
                    }

                    let joinedText = textParts.joined(separator: "\n")
                    openAIMessages.append(
                        OpenAIMessage(
                            role: "assistant",
                            content: joinedText.isEmpty ? nil : .text(joinedText),
                            toolCalls: toolCalls.isEmpty ? nil : toolCalls
                        )
                    )
                } else {
                    // User message may contain tool_result blocks + text/image blocks.
                    // OpenAI requires each tool_result as a separate `role: "tool"` message.
                    var contentParts: [OpenAIContentPart] = []
                    var hasImages = false

                    for block in blocks {
                        switch block {
                        case .toolResult(let toolUseID, let content, _):
                            openAIMessages.append(
                                OpenAIMessage(
                                    role: "tool",
                                    content: .text(content?.plainText ?? ""),
                                    toolCallID: toolUseID
                                )
                            )
                        case .text(let t):
                            contentParts.append(OpenAIContentPart(type: "text", text: t))
                        case .image(let src):
                            hasImages = true
                            let uri: String
                            if let url = src.url {
                                uri = url
                            } else {
                                let mime = src.mediaType ?? "image/png"
                                uri = "data:\(mime);base64,\(src.data ?? "")"
                            }
                            contentParts.append(OpenAIContentPart(type: "image_url", imageURL: OpenAIImageURL(url: uri)))
                        case .thinking, .toolUse:
                            break
                        }
                    }

                    if !contentParts.isEmpty {
                        if hasImages {
                            openAIMessages.append(OpenAIMessage(role: msg.role, content: .parts(contentParts)))
                        } else {
                            let text = contentParts.compactMap(\.text).joined(separator: "\n")
                            openAIMessages.append(OpenAIMessage(role: msg.role, content: .text(text)))
                        }
                    }
                }
            }
        }

        let openAITools: [OpenAITool]? = request.tools?.map { tool in
            OpenAITool(
                type: "function",
                function: OpenAIToolFunction(
                    name: tool.name,
                    description: tool.description,
                    parameters: tool.inputSchema
                )
            )
        }

        let openAIToolChoice: OpenAIToolChoice? = request.toolChoice.map { choice in
            switch choice.type {
            case "none": return .none
            case "any": return .required
            case "tool": return .function(name: choice.name ?? "")
            default: return .auto
            }
        }

        let openAIStop: OpenAIStop? = request.stopSequences.flatMap { seqs in
            seqs.isEmpty ? nil : .multiple(seqs)
        }

        let isStreaming = request.stream ?? false
        return OpenAIChatCompletionRequest(
            model: targetModel ?? request.model,
            messages: openAIMessages,
            tools: openAITools,
            toolChoice: openAIToolChoice,
            temperature: request.temperature,
            topP: request.topP,
            maxTokens: request.maxTokens,
            stream: request.stream,
            streamOptions: isStreaming ? OpenAIStreamOptions(includeUsage: true) : nil,
            stop: openAIStop
        )
    }

    // MARK: OpenAI Response -> Anthropic Response

    public static func openAIToAnthropic(
        _ response: OpenAIChatCompletionResponse,
        requestedModel: String? = nil
    ) -> AnthropicMessagesResponse {
        let choice = response.choices.first
        var blocks: [AnthropicContentBlock] = []

        if let text = choice?.message.content?.plainText, !text.isEmpty {
            blocks.append(.text(text))
        }

        if let toolCalls = choice?.message.toolCalls {
            for call in toolCalls {
                let parsedInput: [String: JSONValue]
                if let val = JSONValue.fromJSONString(call.function.arguments)?.objectValue {
                    parsedInput = val
                } else if call.function.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parsedInput = [:]
                } else {
                    parsedInput = ["raw": .string(call.function.arguments)]
                }
                blocks.append(.toolUse(id: call.id, name: call.function.name, input: parsedInput))
            }
        }

        if blocks.isEmpty {
            blocks.append(.text(""))
        }

        let stopReason = mapOpenAIFinishReasonToAnthropic(
            choice?.finishReason,
            hasToolCalls: !(choice?.message.toolCalls?.isEmpty ?? true)
        )

        let usage = AnthropicUsage(
            inputTokens: response.usage?.promptTokens ?? 0,
            outputTokens: response.usage?.completionTokens ?? 0
        )

        let msgID = response.id.hasPrefix("msg_")
            ? response.id
            : "msg_\(response.id.replacingOccurrences(of: "chatcmpl-", with: ""))"

        return AnthropicMessagesResponse(
            id: msgID,
            type: "message",
            role: "assistant",
            content: blocks,
            model: requestedModel ?? response.model,
            stopReason: stopReason,
            stopSequence: nil,
            usage: usage
        )
    }

    // MARK: OpenAI Request -> Anthropic Request (Reverse Direction)

    public static func openAIToAnthropicRequest(
        _ request: OpenAIChatCompletionRequest,
        targetModel: String? = nil
    ) -> AnthropicMessagesRequest {
        var systemParts: [String] = []
        var anthropicMessages: [AnthropicMessage] = []

        for msg in request.messages {
            switch msg.role {
            case "system", "developer":
                if let text = msg.content?.plainText, !text.isEmpty {
                    systemParts.append(text)
                }
            case "tool":
                let block = AnthropicContentBlock.toolResult(
                    toolUseID: msg.toolCallID ?? "tool_call",
                    content: .text(msg.content?.plainText ?? ""),
                    isError: nil
                )
                anthropicMessages.append(AnthropicMessage(role: "user", content: .blocks([block])))
            case "assistant":
                var blocks: [AnthropicContentBlock] = []
                if let text = msg.content?.plainText, !text.isEmpty {
                    blocks.append(.text(text))
                }
                if let toolCalls = msg.toolCalls {
                    for tc in toolCalls {
                        let input = JSONValue.fromJSONString(tc.function.arguments)?.objectValue ?? [:]
                        blocks.append(.toolUse(id: tc.id, name: tc.function.name, input: input))
                    }
                }
                if blocks.count == 1, case .text(let s) = blocks[0] {
                    anthropicMessages.append(AnthropicMessage(role: "assistant", content: .text(s)))
                } else {
                    anthropicMessages.append(AnthropicMessage(role: "assistant", content: .blocks(blocks)))
                }
            default:
                anthropicMessages.append(
                    AnthropicMessage(role: "user", content: .text(msg.content?.plainText ?? ""))
                )
            }
        }

        let tools: [AnthropicTool]? = request.tools?.map { t in
            AnthropicTool(
                name: t.function.name,
                description: t.function.description,
                inputSchema: t.function.parameters ?? ["type": .string("object")]
            )
        }

        let toolChoice: AnthropicToolChoice? = request.toolChoice.map { choice in
            switch choice {
            case .auto: return AnthropicToolChoice(type: "auto")
            case .none: return AnthropicToolChoice(type: "none")
            case .required: return AnthropicToolChoice(type: "any")
            case .function(let name): return AnthropicToolChoice(type: "tool", name: name)
            }
        }

        return AnthropicMessagesRequest(
            model: targetModel ?? request.model,
            maxTokens: request.maxCompletionTokens ?? request.maxTokens ?? 4096,
            system: systemParts.isEmpty ? nil : .text(systemParts.joined(separator: "\n\n")),
            messages: anthropicMessages,
            tools: tools,
            toolChoice: toolChoice,
            temperature: request.temperature,
            topP: request.topP,
            stopSequences: request.stop?.asArray,
            stream: request.stream
        )
    }

    // MARK: Anthropic Response -> OpenAI Response (Reverse Direction)

    public static func anthropicToOpenAIResponse(
        _ response: AnthropicMessagesResponse,
        requestedModel: String? = nil
    ) -> OpenAIChatCompletionResponse {
        var textParts: [String] = []
        var toolCalls: [OpenAIToolCall] = []

        for block in response.content {
            switch block {
            case .text(let s):
                textParts.append(s)
            case .toolUse(let id, let name, let input):
                toolCalls.append(
                    OpenAIToolCall(
                        id: id,
                        type: "function",
                        function: OpenAIToolCallFunction(name: name, arguments: JSONValue.object(input).toJSONString())
                    )
                )
            case .thinking, .image, .toolResult:
                break
            }
        }

        let joinedText = textParts.joined(separator: "\n")
        let finishReason = mapAnthropicStopReasonToOpenAI(response.stopReason)
        let message = OpenAIMessage(
            role: "assistant",
            content: joinedText.isEmpty && !toolCalls.isEmpty ? nil : .text(joinedText),
            toolCalls: toolCalls.isEmpty ? nil : toolCalls
        )

        return OpenAIChatCompletionResponse(
            id: "chatcmpl-\(response.id.replacingOccurrences(of: "msg_", with: ""))",
            model: requestedModel ?? response.model,
            choices: [OpenAIChatChoice(index: 0, message: message, finishReason: finishReason)],
            usage: OpenAIUsage(
                promptTokens: response.usage.inputTokens,
                completionTokens: response.usage.outputTokens
            )
        )
    }

    // MARK: Stop / Finish Reason Mapping

    public static func mapOpenAIFinishReasonToAnthropic(_ finishReason: String?, hasToolCalls: Bool = false) -> String {
        if hasToolCalls {
            return "tool_use"
        }
        switch finishReason {
        case "stop": return "end_turn"
        case "length": return "max_tokens"
        case "tool_calls", "function_call": return "tool_use"
        case "stop_sequence": return "stop_sequence"
        case "content_filter": return "end_turn"
        case nil: return "end_turn"
        default: return "end_turn"
        }
    }

    public static func mapAnthropicStopReasonToOpenAI(_ stopReason: String?) -> String {
        switch stopReason {
        case "end_turn", "stop_sequence": return "stop"
        case "max_tokens": return "length"
        case "tool_use": return "tool_calls"
        case nil: return "stop"
        default: return "stop"
        }
    }

    // MARK: Ollama Native `/api/chat` Translation

    public static func openAIToOllamaChat(
        _ request: OpenAIChatCompletionRequest,
        targetModel: String? = nil
    ) -> OllamaChatRequest {
        let messages = request.messages.map { msg in
            OllamaChatMessage(role: msg.role, content: msg.content?.plainText ?? "")
        }
        let options = OllamaChatOptions(
            temperature: request.temperature,
            topP: request.topP,
            numPredict: request.maxCompletionTokens ?? request.maxTokens,
            stop: request.stop?.asArray
        )
        return OllamaChatRequest(
            model: targetModel ?? request.model,
            messages: messages,
            stream: request.stream ?? false,
            options: options
        )
    }

    public static func ollamaChatToOpenAI(
        _ response: OllamaChatResponse,
        requestedModel: String
    ) -> OpenAIChatCompletionResponse {
        let content = response.message?.content ?? ""
        let finishReason = (response.doneReason == "length") ? "length" : "stop"
        let usage: OpenAIUsage?
        if response.promptEvalCount != nil || response.evalCount != nil {
            usage = OpenAIUsage(
                promptTokens: response.promptEvalCount ?? 0,
                completionTokens: response.evalCount ?? 0
            )
        } else {
            usage = nil
        }

        return OpenAIChatCompletionResponse(
            model: requestedModel,
            choices: [
                OpenAIChatChoice(
                    index: 0,
                    message: OpenAIMessage(role: response.message?.role ?? "assistant", content: .text(content)),
                    finishReason: finishReason
                ),
            ],
            usage: usage
        )
    }

    public static func ollamaNDJSONLineToOpenAISSE(
        _ line: String,
        completionID: String,
        requestedModel: String
    ) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let ollama = try? JSONDecoder().decode(OllamaChatResponse.self, from: data) else {
            return []
        }

        var output: [String] = []
        let encoder = JSONEncoder()

        if let text = ollama.message?.content, !text.isEmpty {
            let chunk = OpenAIChatCompletionChunk(
                id: completionID,
                model: requestedModel,
                choices: [
                    OpenAIChatChunkChoice(
                        index: 0,
                        delta: OpenAIChatChunkDelta(role: "assistant", content: text),
                        finishReason: nil
                    ),
                ]
            )
            if let encoded = try? encoder.encode(chunk), let json = String(data: encoded, encoding: .utf8) {
                output.append("data: \(json)\n\n")
            }
        }

        if ollama.done {
            let usage: OpenAIUsage? = (ollama.promptEvalCount != nil || ollama.evalCount != nil)
                ? OpenAIUsage(promptTokens: ollama.promptEvalCount ?? 0, completionTokens: ollama.evalCount ?? 0)
                : nil
            let finish = (ollama.doneReason == "length") ? "length" : "stop"
            let finalChunk = OpenAIChatCompletionChunk(
                id: completionID,
                model: requestedModel,
                choices: [
                    OpenAIChatChunkChoice(index: 0, delta: OpenAIChatChunkDelta(), finishReason: finish),
                ],
                usage: usage
            )
            if let encoded = try? encoder.encode(finalChunk), let json = String(data: encoded, encoding: .utf8) {
                output.append("data: \(json)\n\n")
            }
            output.append("data: [DONE]\n\n")
        }

        return output
    }
}

// MARK: - OpenAI SSE -> Anthropic SSE Streaming Translator

/// Stateful incremental translator turning OpenAI `data: {...}` SSE lines into canonical
/// Anthropic `/v1/messages` SSE events (`message_start`, `content_block_start`,
/// `content_block_delta`, `content_block_stop`, `message_delta`, `message_stop`).
public struct OpenAIToAnthropicSSETranslator: Sendable {
    public let messageID: String
    public let model: String

    private var startedMessage = false
    private var finishedMessage = false
    private var activeBlockIndex: Int?
    private var activeBlockIsText = false
    private var nextBlockIndex = 0
    private var toolIndexToBlockIndex: [Int: Int] = [:]
    private var hasSeenToolCall = false
    private var lastFinishReason: String?

    public private(set) var inputTokens: Int = 0
    public private(set) var outputTokens: Int = 0

    public init(
        messageID: String = "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        model: String
    ) {
        self.messageID = messageID
        self.model = model
    }

    /// Processes a single OpenAI SSE line (e.g. `data: {...}` or `data: [DONE]`) and returns zero or more Anthropic SSE frames.
    public mutating func processOpenAISSELine(_ line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return [] }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" {
            return finish()
        }
        guard let data = payload.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(OpenAIChatCompletionChunk.self, from: data) else {
            return []
        }
        return processChunk(chunk)
    }

    /// Processes a decoded `OpenAIChatCompletionChunk` and returns Anthropic SSE frames.
    public mutating func processChunk(_ chunk: OpenAIChatCompletionChunk) -> [String] {
        guard !finishedMessage else { return [] }
        var events: [String] = []

        if let usage = chunk.usage {
            if usage.promptTokens > 0 { inputTokens = usage.promptTokens }
            if usage.completionTokens > 0 { outputTokens = usage.completionTokens }
        }

        if !startedMessage {
            events.append(emitMessageStart())
        }

        guard let choice = chunk.choices.first else {
            return events
        }

        if let textDelta = choice.delta.content, !textDelta.isEmpty {
            if activeBlockIndex == nil || !activeBlockIsText {
                if let current = activeBlockIndex {
                    events.append(emitContentBlockStop(index: current))
                }
                let idx = nextBlockIndex
                nextBlockIndex += 1
                activeBlockIndex = idx
                activeBlockIsText = true
                events.append(emitTextBlockStart(index: idx))
            }
            if let idx = activeBlockIndex {
                events.append(emitTextDelta(index: idx, text: textDelta))
            }
        }

        if let toolCalls = choice.delta.toolCalls {
            hasSeenToolCall = true
            for tc in toolCalls {
                let blockIdx: Int
                if let existing = toolIndexToBlockIndex[tc.index] {
                    blockIdx = existing
                } else {
                    if let current = activeBlockIndex {
                        events.append(emitContentBlockStop(index: current))
                    }
                    blockIdx = nextBlockIndex
                    nextBlockIndex += 1
                    toolIndexToBlockIndex[tc.index] = blockIdx
                    activeBlockIndex = blockIdx
                    activeBlockIsText = false
                    let callID = tc.id ?? "toolu_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
                    let name = tc.function?.name ?? "tool"
                    events.append(emitToolUseBlockStart(index: blockIdx, id: callID, name: name))
                }

                if let argsPart = tc.function?.arguments, !argsPart.isEmpty {
                    events.append(emitInputJSONDelta(index: blockIdx, partialJSON: argsPart))
                }
            }
        }

        if let reason = choice.finishReason {
            lastFinishReason = reason
        }

        return events
    }

    /// Emits final closing frames (`content_block_stop`, `message_delta`, `message_stop`) once.
    public mutating func finish() -> [String] {
        guard !finishedMessage else { return [] }
        var events: [String] = []
        if !startedMessage {
            events.append(emitMessageStart())
        }
        if let current = activeBlockIndex {
            events.append(emitContentBlockStop(index: current))
            activeBlockIndex = nil
        }
        let stopReason = APITranslator.mapOpenAIFinishReasonToAnthropic(
            lastFinishReason,
            hasToolCalls: hasSeenToolCall
        )
        events.append(emitMessageDelta(stopReason: stopReason, outputTokens: outputTokens))
        events.append(emitMessageStop())
        finishedMessage = true
        return events
    }

    // MARK: SSE Frame Builders

    private mutating func emitMessageStart() -> String {
        startedMessage = true
        let payload: [String: JSONValue] = [
            "type": .string("message_start"),
            "message": .object([
                "id": .string(messageID),
                "type": .string("message"),
                "role": .string("assistant"),
                "content": .array([]),
                "model": .string(model),
                "stop_reason": .null,
                "stop_sequence": .null,
                "usage": .object([
                    "input_tokens": .int(inputTokens),
                    "output_tokens": .int(0),
                ]),
            ]),
        ]
        return formatSSE(event: "message_start", json: JSONValue.object(payload).toJSONString())
    }

    private func emitTextBlockStart(index: Int) -> String {
        let payload: [String: JSONValue] = [
            "type": .string("content_block_start"),
            "index": .int(index),
            "content_block": .object([
                "type": .string("text"),
                "text": .string(""),
            ]),
        ]
        return formatSSE(event: "content_block_start", json: JSONValue.object(payload).toJSONString())
    }

    private func emitToolUseBlockStart(index: Int, id: String, name: String) -> String {
        let payload: [String: JSONValue] = [
            "type": .string("content_block_start"),
            "index": .int(index),
            "content_block": .object([
                "type": .string("tool_use"),
                "id": .string(id),
                "name": .string(name),
                "input": .object([:]),
            ]),
        ]
        return formatSSE(event: "content_block_start", json: JSONValue.object(payload).toJSONString())
    }

    private func emitTextDelta(index: Int, text: String) -> String {
        let payload: [String: JSONValue] = [
            "type": .string("content_block_delta"),
            "index": .int(index),
            "delta": .object([
                "type": .string("text_delta"),
                "text": .string(text),
            ]),
        ]
        return formatSSE(event: "content_block_delta", json: JSONValue.object(payload).toJSONString())
    }

    private func emitInputJSONDelta(index: Int, partialJSON: String) -> String {
        let payload: [String: JSONValue] = [
            "type": .string("content_block_delta"),
            "index": .int(index),
            "delta": .object([
                "type": .string("input_json_delta"),
                "partial_json": .string(partialJSON),
            ]),
        ]
        return formatSSE(event: "content_block_delta", json: JSONValue.object(payload).toJSONString())
    }

    private func emitContentBlockStop(index: Int) -> String {
        let payload: [String: JSONValue] = [
            "type": .string("content_block_stop"),
            "index": .int(index),
        ]
        return formatSSE(event: "content_block_stop", json: JSONValue.object(payload).toJSONString())
    }

    private func emitMessageDelta(stopReason: String, outputTokens: Int) -> String {
        let payload: [String: JSONValue] = [
            "type": .string("message_delta"),
            "delta": .object([
                "stop_reason": .string(stopReason),
                "stop_sequence": .null,
            ]),
            "usage": .object([
                "output_tokens": .int(outputTokens),
            ]),
        ]
        return formatSSE(event: "message_delta", json: JSONValue.object(payload).toJSONString())
    }

    private func emitMessageStop() -> String {
        let payload: [String: JSONValue] = [
            "type": .string("message_stop"),
        ]
        return formatSSE(event: "message_stop", json: JSONValue.object(payload).toJSONString())
    }

    private func formatSSE(event: String, json: String) -> String {
        "event: \(event)\ndata: \(json)\n\n"
    }
}

// MARK: - Anthropic SSE -> OpenAI SSE Streaming Translator

/// Translates Anthropic `/v1/messages` SSE frames back into OpenAI `chat.completion.chunk` SSE frames.
public struct AnthropicToOpenAISSETranslator: Sendable {
    public let completionID: String
    public let model: String

    private var sentRole = false
    private var finished = false
    private var activeToolCallIndex = -1

    public init(
        completionID: String = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        model: String
    ) {
        self.completionID = completionID
        self.model = model
    }

    public mutating func processAnthropicSSELine(_ line: String) -> [String] {
        guard !finished else { return [] }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return [] }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let obj = JSONValue.fromJSONString(payload)?.objectValue,
              let type = obj["type"]?.stringValue else {
            return []
        }

        let encoder = JSONEncoder()
        var out: [String] = []

        switch type {
        case "content_block_start":
            if let cb = obj["content_block"]?.objectValue,
               cb["type"]?.stringValue == "tool_use" {
                activeToolCallIndex += 1
                let id = cb["id"]?.stringValue ?? "call_\(activeToolCallIndex)"
                let name = cb["name"]?.stringValue ?? "tool"
                let chunk = OpenAIChatCompletionChunk(
                    id: completionID,
                    model: model,
                    choices: [
                        OpenAIChatChunkChoice(
                            index: 0,
                            delta: OpenAIChatChunkDelta(
                                role: sentRole ? nil : "assistant",
                                content: nil,
                                toolCalls: [
                                    OpenAIChatChunkToolCall(
                                        index: activeToolCallIndex,
                                        id: id,
                                        type: "function",
                                        function: OpenAIChatChunkToolCallFunction(name: name, arguments: "")
                                    ),
                                ]
                            )
                        ),
                    ]
                )
                sentRole = true
                if let d = try? encoder.encode(chunk), let s = String(data: d, encoding: .utf8) {
                    out.append("data: \(s)\n\n")
                }
            }

        case "content_block_delta":
            guard let delta = obj["delta"]?.objectValue,
                  let deltaType = delta["type"]?.stringValue else { return [] }
            if deltaType == "text_delta", let text = delta["text"]?.stringValue {
                let chunk = OpenAIChatCompletionChunk(
                    id: completionID,
                    model: model,
                    choices: [
                        OpenAIChatChunkChoice(
                            index: 0,
                            delta: OpenAIChatChunkDelta(role: sentRole ? nil : "assistant", content: text)
                        ),
                    ]
                )
                sentRole = true
                if let d = try? encoder.encode(chunk), let s = String(data: d, encoding: .utf8) {
                    out.append("data: \(s)\n\n")
                }
            } else if deltaType == "input_json_delta", let partial = delta["partial_json"]?.stringValue {
                let idx = max(0, activeToolCallIndex)
                let chunk = OpenAIChatCompletionChunk(
                    id: completionID,
                    model: model,
                    choices: [
                        OpenAIChatChunkChoice(
                            index: 0,
                            delta: OpenAIChatChunkDelta(
                                toolCalls: [
                                    OpenAIChatChunkToolCall(
                                        index: idx,
                                        function: OpenAIChatChunkToolCallFunction(arguments: partial)
                                    ),
                                ]
                            )
                        ),
                    ]
                )
                if let d = try? encoder.encode(chunk), let s = String(data: d, encoding: .utf8) {
                    out.append("data: \(s)\n\n")
                }
            }

        case "message_delta":
            let stopReason = obj["delta"]?.objectValue?["stop_reason"]?.stringValue
            let finishReason = APITranslator.mapAnthropicStopReasonToOpenAI(stopReason)
            let chunk = OpenAIChatCompletionChunk(
                id: completionID,
                model: model,
                choices: [
                    OpenAIChatChunkChoice(index: 0, delta: OpenAIChatChunkDelta(), finishReason: finishReason),
                ]
            )
            if let d = try? encoder.encode(chunk), let s = String(data: d, encoding: .utf8) {
                out.append("data: \(s)\n\n")
            }

        case "message_stop":
            finished = true
            out.append("data: [DONE]\n\n")

        default:
            break
        }

        return out
    }
}

// MARK: - Apple Foundation Models Cumulative Snapshot -> Incremental SSE Delta Translator

/// Converts Apple `FoundationModels` cumulative `ResponseStream.Snapshot.content` snapshots
/// into incremental text deltas and OpenAI/Anthropic SSE frames.
public struct CumulativeSnapshotDeltaTranslator: Sendable {
    public let completionID: String
    public let model: String
    private var emittedText: String = ""
    private var sentRole = false
    private var anthropicTranslator: OpenAIToAnthropicSSETranslator

    public init(
        completionID: String = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24))",
        model: String
    ) {
        self.completionID = completionID
        self.model = model
        self.anthropicTranslator = OpenAIToAnthropicSSETranslator(model: model)
    }

    /// Computes strictly the newly generated incremental suffix from a cumulative snapshot.
    public mutating func nextDelta(fromCumulativeSnapshot fullText: String) -> String? {
        guard fullText.count > emittedText.count else { return nil }
        let delta: String
        if fullText.hasPrefix(emittedText) {
            delta = String(fullText.dropFirst(emittedText.count))
        } else {
            // Find common prefix if the runtime revised trailing characters
            let commonLen = zip(emittedText, fullText).prefix(while: { $0 == $1 }).count
            delta = String(fullText.dropFirst(commonLen))
        }
        emittedText = fullText
        return delta.isEmpty ? nil : delta
    }

    public mutating func openAISSE(forCumulativeSnapshot fullText: String) -> String? {
        guard let delta = nextDelta(fromCumulativeSnapshot: fullText) else { return nil }
        let chunk = OpenAIChatCompletionChunk(
            id: completionID,
            model: model,
            choices: [
                OpenAIChatChunkChoice(
                    index: 0,
                    delta: OpenAIChatChunkDelta(role: sentRole ? nil : "assistant", content: delta)
                ),
            ]
        )
        sentRole = true
        guard let encoded = try? JSONEncoder().encode(chunk),
              let json = String(data: encoded, encoding: .utf8) else {
            return nil
        }
        return "data: \(json)\n\n"
    }

    public func openAIFinalSSE() -> [String] {
        let finalChunk = OpenAIChatCompletionChunk(
            id: completionID,
            model: model,
            choices: [
                OpenAIChatChunkChoice(index: 0, delta: OpenAIChatChunkDelta(), finishReason: "stop"),
            ]
        )
        var out: [String] = []
        if let encoded = try? JSONEncoder().encode(finalChunk),
           let json = String(data: encoded, encoding: .utf8) {
            out.append("data: \(json)\n\n")
        }
        out.append("data: [DONE]\n\n")
        return out
    }

    public mutating func anthropicSSE(forCumulativeSnapshot fullText: String) -> [String] {
        guard let delta = nextDelta(fromCumulativeSnapshot: fullText) else { return [] }
        let chunk = OpenAIChatCompletionChunk(
            id: completionID,
            model: model,
            choices: [
                OpenAIChatChunkChoice(
                    index: 0,
                    delta: OpenAIChatChunkDelta(role: sentRole ? nil : "assistant", content: delta)
                ),
            ]
        )
        sentRole = true
        return anthropicTranslator.processChunk(chunk)
    }

    public mutating func anthropicFinalSSE() -> [String] {
        anthropicTranslator.finish()
    }
}
