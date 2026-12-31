import Foundation
import Network
import OpenDMSCore

/// A model in Ollama, on this Mac or on a computer of the own network. It speaks Ollama's
/// own interface, which can refuse to cut a prompt that is too long.
///
/// Ollama can pass a model of any name on to a cloud. A server therefore gets document
/// text only if it identifies itself as Ollama and says that the model runs on it. Every
/// other server, such as LM Studio, gets none.
///
/// Of the session it is given, only the protocol classes are used, for tests.
public struct HTTPClassifier: DocumentClassifier {
    /// What the excerpt of a document is sized for.
    private static let contextTokens = 4096
    /// What the server is asked to hold: room for text that takes many tokens, such as
    /// columns of digits.
    private static let serverContextTokens = 8192
    private static let maximumResponseTokens = 300
    /// A slow computer has to load the model and then write the answer.
    private static let classifyTimeout: TimeInterval = 600
    private static let checkTimeout: TimeInterval = 10

    private let baseURL: URL
    private let model: String
    private let session: URLSession

    /// - Parameter baseURL: The address of the server, with or without `/v1`.
    /// - Throws: `AddressError.notLocal` if the text would leave the own network, because of
    ///   the address or because of the name of the model.
    public init(baseURL: URL, model: String, session: URLSession) throws {
        guard LocalAddressRule.allows(baseURL), !LocalAddressRule.isCloudModel(model) else {
            throw AddressError.notLocal
        }
        self.baseURL = Self.serverRoot(of: baseURL)
        self.model = model
        self.session = session
    }

    public var descriptor: ModelDescriptor {
        ModelDescriptor(id: "http:\(model)", displayName: model, contextTokens: Self.contextTokens)
    }

    /// The models that run on the server itself.
    ///
    /// - Throws: `AddressError.notLocal`, or `ClassifierError.unavailable` if the server
    ///   cannot show where its models run.
    public static func models(at baseURL: URL, session: URLSession) async throws -> [String] {
        guard LocalAddressRule.allows(baseURL) else { throw AddressError.notLocal }
        let root = serverRoot(of: baseURL)
        try await checkIsOllama(at: root, session: session)
        let request = URLRequest(url: root.appending(path: "api/tags"), timeoutInterval: checkTimeout)
        let list = try await ask(ModelList.self, request, with: session)
        return list.models
            .filter { !$0.runsElsewhere && !LocalAddressRule.isCloudModel($0.name) }
            .map(\.name)
    }

    public func availability() async throws -> ClassifierAvailability {
        do {
            try await checkModelRunsOnTheServer()
            return .available
        } catch ClassifierError.unavailable(let problem) {
            return .unavailable(problem)
        }
    }

    public func classify(_ request: ClassificationRequest) async throws -> ClassificationAnswer {
        // The server is told not to cut a prompt. Old versions of Ollama do not know that
        // and cut without saying so, which this estimate is for.
        let tokens = Self.estimatedTokens(in: request.instructions)
            + Self.estimatedTokens(in: request.documentText)
        guard tokens + Self.maximumResponseTokens <= Self.serverContextTokens else {
            throw ClassifierError.contextTooLong
        }
        var call = URLRequest(
            url: baseURL.appending(path: "api/chat"), timeoutInterval: Self.classifyTimeout)
        call.httpMethod = "POST"
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.httpBody = try body(for: request)
        // Before every document, because a name can be given to another model at any time.
        try await checkModelRunsOnTheServer()
        let (status, data) = try await Self.send(call, with: session)
        guard status == 200 else { throw Self.error(forStatus: status, body: data) }

        // A cut off answer can still be readable and yet lack half of a value.
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.done_reason != "length",
              let answer = try? JSONDecoder().decode(ClassificationAnswer.self, from: Data(reply.message.content.utf8))
        else { throw ClassifierError.invalidAnswer }
        return answer
    }

    /// The server decides how long it keeps its model.
    public func unload() async {}

    /// Sends the name of the model and nothing else.
    private func checkModelRunsOnTheServer() async throws {
        try await Self.checkIsOllama(at: baseURL, session: session)
        var request = URLRequest(url: baseURL.appending(path: "api/show"), timeoutInterval: Self.checkTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["model": model])
        // With its cloud switched off, Ollama forbids to show a model that runs there.
        let shown = try await Self.ask(
            ShownModel.self, request, with: session, meaning: [403: .remoteModel, 404: .notDownloaded])
        if shown.runsElsewhere { throw ClassifierError.unavailable(.remoteModel) }
    }

    private static func checkIsOllama(at root: URL, session: URLSession) async throws {
        let request = URLRequest(url: root.appending(path: "api/version"), timeoutInterval: checkTimeout)
        // Other servers may answer an unknown path with status 200, so the content counts.
        if try await ask(Version.self, request, with: session).version.isEmpty {
            throw ClassifierError.unavailable(.modelLocationUnknown)
        }
    }

    /// A question about the server or a model, which carries no document text.
    ///
    /// - Parameter meaning: What a status says about this question in particular.
    /// - Throws: `ClassifierError.unavailable` for everything but a readable answer.
    private static func ask<Answer: Decodable>(
        _: Answer.Type, _ request: URLRequest, with session: URLSession,
        meaning: [Int: ClassifierProblem] = [:]
    ) async throws -> Answer {
        let (status, data) = try await send(request, with: session)
        if let problem = meaning[status] { throw ClassifierError.unavailable(problem) }
        switch status {
        case 200:
            if let answer = try? JSONDecoder().decode(Answer.self, from: data) { return answer }
            throw ClassifierError.unavailable(.modelLocationUnknown)
        case 401, 403, 408, 429, 499, 500...: throw ClassifierError.unavailable(.unreachable)
        default: throw ClassifierError.unavailable(.modelLocationUnknown)
        }
    }

    /// What a status other than 200 means for a document. The text of the server is only
    /// searched, never passed on.
    private static func error(forStatus status: Int, body: Data) -> ClassifierError {
        switch status {
        case 400, 422:
            let text = String(decoding: body, as: UTF8.self)
            let tooLong = /(?i)context[ _\-]?(length|size|window)|exceed[^.]{0,40}context/
            return text.contains(tooLong) ? .contextTooLong : .invalidAnswer
        case 413: return .contextTooLong
        case 404: return .unavailable(.notDownloaded)
        default: return .unavailable(.unreachable)
        }
    }

    /// A digit or a mark in a number counts as a token of its own, other text as one token
    /// for 2.5 bytes.
    private static func estimatedTokens(in text: String) -> Int {
        let inNumbers = Set("0123456789.,:-+/%".utf8)
        let digits = text.utf8.count { inNumbers.contains($0) }
        return digits + (text.utf8.count - digits) * 2 / 5
    }

    /// Without a `/v1` at the end, which users copy from the documentation of the server.
    private static func serverRoot(of url: URL) -> URL {
        url.lastPathComponent == "v1" ? url.deletingLastPathComponent() : url
    }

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
        // Without `presence_penalty` the model's own applies. Qwen3.5 brings 1.5, which spoils
        // dates, because a date repeats characters of the text.
        let body = """
            {"model":\(try json(model)),"messages":\(try json(messages)),"stream":false,"think":false,\
            "truncate":false,"shift":false,"format":\(schema),\
            "options":{"temperature":0,"presence_penalty":0,"num_predict":\(Self.maximumResponseTokens),\
            "num_ctx":\(Self.serverContextTokens)}}
            """
        return Data(body.utf8)
    }

    /// Errors carry neither the request nor the answer.
    private static func send(_ request: URLRequest, with given: URLSession) async throws -> (Int, Data) {
        let session = URLSession(configuration: privateConfiguration(from: given.configuration))
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request, delegate: RedirectRefusal())
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (response.statusCode, data)
        } catch {
            try Task.checkCancellation()
            throw ClassifierError.unavailable(.unreachable)
        }
    }

    /// Nothing is written to disk, no cookie or password is stored or sent, and no proxy
    /// sees the request.
    static func privateConfiguration(from given: URLSessionConfiguration) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = given.protocolClasses
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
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

private struct Version: Decodable {
    let version: String
}

/// Ollama names the server or the model that it passes requests on to.
private func isElsewhere(_ host: String?, _ model: String?) -> Bool {
    host?.isEmpty == false || model?.isEmpty == false
}

private struct ShownModel: Decodable {
    /// A key makes the decoder insist on an object, so `null` does not pass.
    struct Details: Decodable { let format: String? }
    /// Part of every answer about a model. Without it, this is no such answer.
    let details: Details
    let remote_host, remote_model: String?

    var runsElsewhere: Bool { isElsewhere(remote_host, remote_model) }
}

private struct ModelList: Decodable {
    struct Model: Decodable {
        let name: String
        let remote_host, remote_model: String?

        var runsElsewhere: Bool { isElsewhere(remote_host, remote_model) }
    }
    let models: [Model]
}

private struct Reply: Decodable {
    struct Message: Decodable { let content: String }
    let message: Message
    let done_reason: String?
}
