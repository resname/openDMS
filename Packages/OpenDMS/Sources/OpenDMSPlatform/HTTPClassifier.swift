import Foundation
import Network
import OpenDMSCore

/// A model on a server with OpenAI's interface, such as Ollama or LM Studio, on this Mac
/// or in the own network.
///
/// Of the session it is given, only the configuration is used, without everything that
/// could store a request or send it elsewhere.
public struct HTTPClassifier: DocumentClassifier {
    /// The interface does not say how much a model can read, so this assumes little.
    private static let contextTokens = 4096
    private static let maximumResponseTokens = 300
    /// The server may have to load the model before it can answer.
    private static let classifyTimeout: TimeInterval = 120
    private static let listTimeout: TimeInterval = 10

    private let baseURL: URL
    private let model: String
    private let session: URLSession

    /// - Parameter baseURL: The address of the server without `/v1`.
    /// - Throws: `AddressError.notLocal` if the text would leave the own network, because of
    ///   the address or because the server passes a cloud model on.
    public init(baseURL: URL, model: String, session: URLSession) throws {
        guard LocalAddressRule.allows(baseURL), !LocalAddressRule.isCloudModel(model) else {
            throw AddressError.notLocal
        }
        self.baseURL = baseURL
        self.model = model
        self.session = session
    }

    public var descriptor: ModelDescriptor {
        ModelDescriptor(id: "http:\(model)", displayName: model, contextTokens: Self.contextTokens)
    }

    /// The models of the server, without those that run in a cloud.
    ///
    /// - Throws: `AddressError.notLocal`, or `ClassifierError` if the server gives no list.
    public static func models(at baseURL: URL, session: URLSession) async throws -> [String] {
        guard LocalAddressRule.allows(baseURL) else { throw AddressError.notLocal }
        let request = URLRequest(url: baseURL.appending(path: "v1/models"), timeoutInterval: listTimeout)
        let data = try await send(request, with: session)
        guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else {
            throw ClassifierError.invalidAnswer
        }
        return list.data.map(\.id).filter { !LocalAddressRule.isCloudModel($0) }
    }

    public func availability() async -> ClassifierAvailability {
        do {
            let models = try await Self.models(at: baseURL, session: session)
            return models.contains(model) ? .available : .unavailable(.notDownloaded)
        } catch {
            return .unavailable(.unreachable)
        }
    }

    public func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        var call = URLRequest(
            url: baseURL.appending(path: "v1/chat/completions"), timeoutInterval: Self.classifyTimeout)
        call.httpMethod = "POST"
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.httpBody = try body(for: request)
        let data = try await Self.send(call, with: session)

        guard let choice = try? JSONDecoder().decode(Completion.self, from: data).choices.first else {
            throw ClassifierError.invalidAnswer
        }
        if choice.finish_reason == "content_filter" || choice.message.refusal?.isEmpty == false {
            throw ClassifierError.refused
        }
        // A cut off answer can still be readable and yet lack half of a value.
        guard choice.finish_reason != "length",
              let content = choice.message.content,
              let answer = try? JSONDecoder().decode(ClassificationAnswer.self, from: Data(content.utf8))
        else { throw ClassifierError.invalidAnswer }
        return answer
    }

    /// The server decides how long it keeps its model.
    public func unload() async {}

    /// Written as text, because the server fills the fields in the order of the schema
    /// and `JSONEncoder` keeps no order.
    private func body(for request: ClassificationRequest) throws -> Data {
        func json(_ value: some Encodable) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        }
        let text = #"{"type":"string"}"#
        let properties = try AnswerSchema.fields.map { field in
            let schema = switch field {
            case "tags": #"{"type":"array","items":\#(text),"maxItems":\#(AnswerSchema.maxTags)}"#
            case "folder": #"{"type":"string","enum":\#(try json(request.folderNames + [PromptBuilder.noFolder]))}"#
            default: text
            }
            return "\(try json(field)):\(schema)"
        }
        let schema = """
            {"type":"object","properties":{\(properties.joined(separator: ","))},\
            "required":\(try json(AnswerSchema.fields)),"additionalProperties":false}
            """
        let messages = [
            ["role": "system", "content": request.instructions],
            ["role": "user", "content": request.documentText],
        ]
        let body = """
            {"model":\(try json(model)),"messages":\(try json(messages)),"stream":false,"temperature":0,\
            "max_tokens":\(Self.maximumResponseTokens),"reasoning_effort":"none",\
            "response_format":{"type":"json_schema",\
            "json_schema":{"name":"Document","strict":true,"schema":\(schema)}}}
            """
        return Data(body.utf8)
    }

    /// Errors carry neither the request nor the answer.
    private static func send(_ request: URLRequest, with given: URLSession) async throws -> Data {
        let session = URLSession(configuration: privateConfiguration(from: given.configuration))
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RedirectRefusal())
        } catch {
            try Task.checkCancellation()
            throw ClassifierError.unavailable(.unreachable)
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        case 404: throw ClassifierError.unavailable(.notDownloaded)
        default: throw ClassifierError.unavailable(.unreachable)
        }
    }

    /// Nothing is written to disk, no cookie or password is stored or sent, and no proxy
    /// sees the request.
    static func privateConfiguration(from given: URLSessionConfiguration) -> URLSessionConfiguration {
        let configuration = given
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.httpAdditionalHeaders = nil
        // Replaces the proxies of the system, for every kind of proxy.
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        configuration.proxyConfigurations = []
        return configuration
    }
}

/// A server must not send the text on to another address.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

private struct ModelList: Decodable {
    struct Model: Decodable { let id: String }
    let data: [Model]
}

private struct Completion: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable { let content, refusal: String? }
        let message: Message
        let finish_reason: String?
    }
    let choices: [Choice]
}
