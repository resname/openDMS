import Foundation
import Network
import OpenDMSCore
import Synchronization
import Testing

@testable import OpenDMSPlatform

private let request = ClassificationRequest(
    instructions: "File it.", documentText: "Rechnung \"Nr. 7\"\n{Werkstatt}", folderNames: ["Auto", "Büro \"A\""])
private let answer = """
    {"documentType": "Rechnung", "sender": "Werkstatt", "date": "2026-05-04", "referenceYear": "2026", \
    "title": "Inspektion", "tags": ["Auto"], "folder": "Auto", "suggestedFolder": ""}
    """

private func completion(_ content: String, done: String = "stop", promptTokens: Int? = nil) -> Data {
    var reply: [String: Any] = ["message": ["role": "assistant", "content": content], "done_reason": done]
    reply["prompt_eval_count"] = promptTokens
    return try! JSONSerialization.data(withJSONObject: reply)
}

private let version = Data(#"{"version": "0.12.0"}"#.utf8)
private let details = Data(#"{"details": {"format": "gguf"}}"#.utf8)
private let tags = Data(
    #"{"models": [{"name": "qwen3.5:4b"}, {"name": "gpt-oss:120b-cloud"}, {"name": "qwen3.5:cloud"}]}"#.utf8)

/// A stub that answers like Ollama with a model of its own.
private func stubServer(_ files: [String: Data]) -> StubServer {
    StubServer(files: ["version": version, "show": details, "tags": tags].merging(files) { $1 })
}

/// A classifier whose server is a stub, and that stub.
private func stubbed(_ files: [String: Data]) throws -> (HTTPClassifier, StubServer) {
    let server = stubServer(files)
    let url = URL(string: "http://127.0.0.1:11434/\(server.repository)")!
    return (try HTTPClassifier(baseURL: url, model: "qwen3.5:4b", session: server.session), server)
}

private func body(of request: URLRequest) throws -> Data {
    let stream = try #require(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
        data.append(contentsOf: buffer[..<count])
    }
    return data
}

@Test func refusesAnAddressOutsideTheOwnNetwork() async {
    let url = URL(string: "http://ollama.com")!
    #expect(throws: AddressError.notLocal) {
        try HTTPClassifier(baseURL: url, model: "qwen3.5:4b", session: .shared)
    }
    await #expect(throws: AddressError.notLocal) { try await HTTPClassifier.models(at: url, session: .shared) }
}

@Test func refusesACloudModel() {
    #expect(throws: AddressError.notLocal) {
        try HTTPClassifier(baseURL: URL(string: "http://localhost:11434")!, model: "qwen3.5:cloud", session: .shared)
    }
}

@Test func asksForTheFixedStructure() async throws {
    let (classifier, server) = try stubbed(["chat": completion(answer)])
    #expect(try await classifier.classify(request) == ClassificationAnswer(
        documentType: "Rechnung", sender: "Werkstatt", date: "2026-05-04", referenceYear: "2026",
        title: "Inspektion", tags: ["Auto"], folder: "Auto", suggestedFolder: ""))

    let sent = try #require(server.requests.last)
    #expect(sent.httpMethod == "POST")
    #expect(sent.url?.path() == "/\(server.repository)/api/chat")
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(sent.timeoutInterval == 600)
    #expect(server.requests.dropLast().map(\.timeoutInterval) == [10, 10])
    let data = try body(of: sent)
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["model"] as? String == "qwen3.5:4b")
    #expect(json["stream"] as? Bool == false)
    #expect(json["think"] as? Bool == false)
    // Ollama must refuse a prompt that is too long instead of cutting it.
    #expect(json["truncate"] as? Bool == false)
    #expect(json["shift"] as? Bool == false)
    // A model can bring its own penalty for repeating, which spoils dates and numbers.
    #expect(json["options"] as? [String: Int] == [
        "temperature": 0, "presence_penalty": 0, "num_predict": 300, "num_ctx": 8192,
    ])
    #expect(classifier.descriptor.contextTokens == 4096)
    #expect(json["messages"] as? [[String: String]] == [
        ["role": "system", "content": request.instructions], ["role": "user", "content": request.documentText],
    ])

    let schema = try #require(json["format"] as? [String: Any])
    #expect(schema["type"] as? String == "object")
    #expect(schema["additionalProperties"] as? Bool == false)
    let fields = [
        "documentType", "sender", "date", "referenceYear", "title", "tags", "folder", "suggestedFolder",
    ]
    #expect(schema["required"] as? [String] == fields)
    let properties = try #require(schema["properties"] as? [String: [String: Any]])
    #expect(Set(properties.keys) == Set(fields))
    #expect(properties["sender"]?["type"] as? String == "string")
    #expect(properties["tags"]?["type"] as? String == "array")
    #expect(properties["tags"]?["maxItems"] as? Int == 3)
    #expect(properties["folder"]?["enum"] as? [String] == ["Auto", "Büro \"A\"", "NONE"])

    // The server writes the fields in the order of the schema, so it must be that of the prompt.
    let text = String(decoding: data, as: UTF8.self)
    let positions = try fields.map { try #require(text.range(of: "\"\($0)\":{")).lowerBound }
    #expect(positions == positions.sorted())
}

@Test(arguments: [
    completion("Rechnung"), completion(String(answer.prefix(60))), completion("{\"folder\": \"Auto\"}"),
    // Cut off, even if what arrived can be read.
    completion(answer, done: "length"), completion(String(answer.prefix(60)), done: "length"),
    Data("{\"message\": ".utf8), Data("{\"message\": {}}".utf8), Data("<html>".utf8), Data(),
])
func reportsAnUnusableAnswer(reply: Data) async throws {
    let (classifier, _) = try stubbed(["chat": reply])
    await #expect(throws: ClassifierError.invalidAnswer) { try await classifier.classify(request) }
}

@Test(arguments: [404, 401, 403, 408, 429, 499, 500, 502, 503])
func waitsForAServerThatDoesNotServe(status: Int) async throws {
    // The text of the server does not decide about these.
    let (classifier, server) = try stubbed(["chat": Data("context length exceeded".utf8)])
    server.set(.status(status), for: "chat")
    let problem: ClassifierProblem = status == 404 ? .notDownloaded : .unreachable
    await #expect(throws: ClassifierError.unavailable(problem)) { try await classifier.classify(request) }
}

@Test(arguments: [
    (400, #"{"error": {"code": "context_length_exceeded"}}"#),
    (400, #"{"error": "This model's maximum context length is 4096 tokens."}"#),
    (400, #"{"error": {"type": "exceed_context_size_error"}}"#),
    (400, #"{"error": "the input exceeds the available context"}"#),
    (422, #"{"error": "The input exceeds the context window."}"#),
    // Ollama 0.40 with `truncate` off.
    (400, #"{"error":"the prompt is longer than the context length currently available to the model; shorten it"}"#),
    (413, ""),
])
func reportsADocumentThatTheServerFindsTooLong(status: Int, body: String) async throws {
    let (classifier, server) = try stubbed(["chat": Data(body.utf8)])
    server.set(.status(status), for: "chat")
    await #expect(throws: ClassifierError.contextTooLong) { try await classifier.classify(request) }
}

@Test(arguments: [(400, #"{"error": "invalid schema"}"#), (422, ""), (400, "context canceled")])
func givesUpOnARequestThatTheServerRejects(status: Int, body: String) async throws {
    let (classifier, server) = try stubbed(["chat": Data(body.utf8)])
    server.set(.status(status), for: "chat")
    await #expect(throws: ClassifierError.invalidAnswer) { try await classifier.classify(request) }
}

private func longRequest(_ text: String) -> ClassificationRequest {
    ClassificationRequest(instructions: "File it", documentText: text, folderNames: ["Auto"])
}

/// 8192 tokens, 300 of them for the answer. A digit or a mark in a number can be a token
/// of its own; other text has 2.5 bytes for a token.
@Test(arguments: [
    (String(repeating: "a", count: 19_800), String(repeating: "a", count: 19_600)),
    (String(repeating: "1", count: 7_900), String(repeating: "1", count: 7_880)),
    (String(repeating: "1.2,3:4-5/6+7%8 ", count: 530), String(repeating: "1.2,3:4-5/6+7%8 ", count: 510)),
])
func sendsNothingThatIsTooLongForTheModel(tooLong: String, fitting: String) async throws {
    let (classifier, server) = try stubbed(["chat": completion(answer)])
    await #expect(throws: ClassifierError.contextTooLong) { try await classifier.classify(longRequest(tooLong)) }
    #expect(server.requests.isEmpty)
    _ = try await classifier.classify(longRequest(fitting))
}

/// Some versions of Ollama leave out of the count what they still had from the request
/// before, so a low count does not show a cut prompt.
@Test func acceptsACountWithoutTheCachedTokens() async throws {
    let (classifier, _) = try stubbed(["chat": completion(answer, promptTokens: 12)])
    _ = try await classifier.classify(longRequest(String(repeating: "a", count: 5000)))
}

@Test(arguments: ["/v1", "/v1/", "/"])
func acceptsAnAddressThatAlreadyNamesTheInterface(suffix: String) async throws {
    let server = stubServer(["chat": completion(answer)])
    let url = URL(string: "http://localhost:11434/\(server.repository)\(suffix)")!
    let classifier = try HTTPClassifier(baseURL: url, model: "qwen3.5:4b", session: server.session)
    _ = try await classifier.classify(request)
    _ = try await HTTPClassifier.models(at: url, session: server.session)
    #expect(server.requests.map { $0.url!.path() } == [
        "api/version", "api/show", "api/chat", "api/version", "api/tags",
    ].map { "/\(server.repository)/\($0)" })
}

@Test func reportsARefusedConnection() async throws {
    let url = URL(string: "http://127.0.0.1:1")!
    let classifier = try HTTPClassifier(baseURL: url, model: "qwen3.5:4b", session: .shared)
    await #expect(throws: ClassifierError.unavailable(.unreachable)) { try await classifier.classify(request) }
    await #expect(throws: ClassifierError.unavailable(.unreachable)) {
        try await HTTPClassifier.models(at: url, session: .shared)
    }
    #expect(try await classifier.availability() == .unavailable(.unreachable))
}

@Test func listsNoCloudModels() async throws {
    let server = stubServer([:])
    let url = URL(string: "http://localhost:11434/\(server.repository)")!
    #expect(try await HTTPClassifier.models(at: url, session: server.session) == ["qwen3.5:4b"])
}

@Test func isAvailableIfTheServerHasTheModel() async throws {
    let (classifier, _) = try stubbed([:])
    #expect(try await classifier.availability() == .available)
    let (other, server) = try stubbed([:])
    server.set(.status(404), for: "show")
    #expect(try await other.availability() == .unavailable(.notDownloaded))
}

@Test func keepsNothingOfTheSessionItIsGiven() {
    let given = URLSessionConfiguration.default
    given.httpAdditionalHeaders = ["Authorization": "Bearer test"]
    given.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "proxy.example.com", "HTTPPort": 8080]
    given.protocolClasses = [URLProtocol.self]
    given.timeoutIntervalForResource = 1
    let used = HTTPClassifier.privateConfiguration(from: given)
    #expect(used.protocolClasses?.map { ObjectIdentifier($0) } == [ObjectIdentifier(URLProtocol.self)])
    #expect(used.timeoutIntervalForResource == URLSessionConfiguration.ephemeral.timeoutIntervalForResource)
    #expect(used.waitsForConnectivity == false)
    #expect(used.urlCache == nil)
    #expect(used.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(used.httpCookieStorage == nil)
    #expect(used.httpShouldSetCookies == false)
    #expect(used.urlCredentialStorage == nil)
    #expect(used.httpAdditionalHeaders == nil)
    #expect(used.connectionProxyDictionary?["HTTPEnable"] as? Int == 0)
    #expect(used.connectionProxyDictionary?["HTTPProxy"] == nil)
    #expect(used.proxyConfigurations.isEmpty)
}

// The following tests use a real server on this Mac, so that the real loading system runs.

private func classifier(at url: URL, session: URLSession = .shared) throws -> HTTPClassifier {
    try HTTPClassifier(baseURL: url, model: "qwen3.5:4b", session: session)
}

private func reply(_ status: String, headers: [String] = [], body: Data = Data()) -> Data {
    let head = (["HTTP/1.1 \(status)", "Content-Length: \(body.count)", "Connection: close"] + headers)
        .joined(separator: "\r\n")
    return Data((head + "\r\n\r\n").utf8) + body
}

/// What a server answers that does not know a path, but says so with status 200.
private let unknownPath = reply("200 OK", body: Data(#"{"error": "Unexpected endpoint"}"#.utf8))

private func json(_ text: String) -> Data {
    reply("200 OK", body: Data(text.utf8))
}

private let localModel = reply("200 OK", body: details)

/// A server that answers like Ollama. `show` and `chat` are whole replies; nil gives none.
private func ollama(
    show: @escaping @Sendable () -> Data = { localModel }, tags: Data = Data(),
    chat: Data? = reply("200 OK", body: completion(answer))
) async throws -> LocalServer {
    try await LocalServer.start { path in
        switch path {
        case "/api/version": reply("200 OK", body: version)
        case "/api/show": show()
        case "/api/tags": tags
        default: chat
        }
    }
}

/// Fails if the server received any part of the document or of the instructions.
private func expectNoText(at server: LocalServer) {
    #expect(!server.requests.isEmpty)
    for received in server.requests {
        #expect(!received.contains("Rechnung"))
        #expect(!received.contains("Werkstatt"))
        #expect(!received.contains("File it."))
        #expect(!received.contains("/api/chat"))
    }
}

@Test(arguments: [
    #"{"details": {}, "remote_host": "https://ollama.com:443"}"#,
    #"{"details": {}, "remote_model": "gpt-oss:120b"}"#,
])
func sendsNoTextToACloudModelUnderALocalName(shown: String) async throws {
    let server = try await ollama(show: { json(shown) })
    let classifier = try classifier(at: server.url)
    await #expect(throws: ClassifierError.unavailable(.remoteModel)) { try await classifier.classify(request) }
    #expect(try await classifier.availability() == .unavailable(.remoteModel))
    #expect(server.requests.contains { $0.hasPrefix("POST /api/show") && $0.hasSuffix(#"{"model":"qwen3.5:4b"}"#) })
    expectNoText(at: server)
}

@Test(arguments: [
    (reply("500 Internal Server Error"), ClassifierProblem.unreachable),
    (reply("401 Unauthorized"), .unreachable),
    // Ollama with its cloud switched off.
    (reply("403 Forbidden"), .remoteModel),
    (json(#"{"details": null}"#), .modelLocationUnknown), (json(#"{"details": "none"}"#), .modelLocationUnknown),
    (reply("404 Not Found"), .notDownloaded),
    (reply("400 Bad Request"), .modelLocationUnknown),
    (json(""), .modelLocationUnknown), (json("<html>"), .modelLocationUnknown), (json("{}"), .modelLocationUnknown),
    (unknownPath, .modelLocationUnknown),
    (json(#"{"details": {}, "remote_host": 1}"#), .modelLocationUnknown),
])
func sendsNoTextIfOllamaDoesNotSayWhereTheModelRuns(shown: Data, problem: ClassifierProblem) async throws {
    let server = try await ollama(show: { shown })
    await #expect(throws: ClassifierError.unavailable(problem)) {
        try await classifier(at: server.url).classify(request)
    }
    expectNoText(at: server)
}

@Test(arguments: [
    (unknownPath, ClassifierProblem.modelLocationUnknown), (reply("404 Not Found"), .modelLocationUnknown),
    (json("<html>"), .modelLocationUnknown), (json(#"{"version": ""}"#), .modelLocationUnknown),
    (reply("500 Internal Server Error"), .unreachable),
])
func sendsNoTextToAServerThatIsNotOllama(unknown: Data, problem: ClassifierProblem) async throws {
    // It would answer everything else, including a question about the model.
    let server = try await LocalServer.start { path in
        switch path {
        case "/api/version": unknown
        case "/api/show": localModel
        case "/api/tags": json(#"{"models": [{"name": "qwen3.5:4b"}]}"#)
        default: reply("200 OK", body: completion(answer))
        }
    }
    let classifier = try classifier(at: server.url)
    await #expect(throws: ClassifierError.unavailable(problem)) { try await classifier.classify(request) }
    #expect(try await classifier.availability() == .unavailable(problem))
    await #expect(throws: ClassifierError.unavailable(problem)) {
        try await HTTPClassifier.models(at: server.url, session: .shared)
    }
    #expect(server.requests.allSatisfy { $0.hasPrefix("GET /api/version ") })
    expectNoText(at: server)
}

@Test func asksAgainForEveryDocument() async throws {
    let asked = Mutex(0)
    let server = try await ollama(show: {
        asked.withLock { count in
            count += 1
            return count == 1 ? localModel : json(#"{"details": {}, "remote_host": "https://ollama.com"}"#)
        }
    })
    let classifier = try classifier(at: server.url)
    _ = try await classifier.classify(request)
    let sent = server.requests.count
    await #expect(throws: ClassifierError.unavailable(.remoteModel)) { try await classifier.classify(request) }
    #expect(!server.requests.dropFirst(sent).contains { $0.contains("Rechnung") })
}

@Test func listsNoCloudModelUnderALocalName() async throws {
    let list = #"""
        {"models": [{"name": "qwen3.5:4b"}, {"name": "mine:latest", "remote_host": "https://ollama.com"},
        {"name": "other:latest", "remote_model": "gpt-oss:120b"}, {"name": "empty:latest", "remote_host": ""}]}
        """#
    let server = try await ollama(tags: json(list))
    #expect(try await HTTPClassifier.models(at: server.url, session: .shared) == ["qwen3.5:4b", "empty:latest"])
}

@Test(arguments: [
    (reply("500 Internal Server Error"), ClassifierProblem.unreachable), (json("{}"), .modelLocationUnknown),
])
func listsNoModelsIfOllamaDoesNotSayWhereTheyRun(tags: Data, problem: ClassifierProblem) async throws {
    let server = try await ollama(tags: tags)
    await #expect(throws: ClassifierError.unavailable(problem)) {
        try await HTTPClassifier.models(at: server.url, session: .shared)
    }
}

@Test(arguments: ["302 Found", "307 Temporary Redirect"])
func followsNoRedirect(status: String) async throws {
    let target = try await LocalServer.start { _ in reply("200 OK", body: completion(answer)) }
    let location = "Location: \(target.url.absoluteString)/api/chat"
    let server = try await ollama(chat: reply(status, headers: [location]))
    await #expect(throws: ClassifierError.unavailable(.unreachable)) {
        try await classifier(at: server.url).classify(request)
    }
    #expect(server.requests.count == 3)
    #expect(target.requests.isEmpty)
}

@Test func sendsNoCookiesBack() async throws {
    let cookie = "Set-Cookie: id=1; Max-Age=600"
    let server = try await LocalServer.start { path in
        let body = switch path {
        case "/api/version": version
        case "/api/show": details
        default: completion(answer)
        }
        return reply("200 OK", headers: [cookie], body: body)
    }
    let classifier = try classifier(at: server.url, session: URLSession(configuration: .default))
    _ = try await classifier.classify(request)
    _ = try await classifier.classify(request)
    #expect(server.requests.count == 6)
    #expect(!server.requests.contains { $0.lowercased().contains("cookie:") })
}

@Test func usesNoProxy() async throws {
    let proxy = try await LocalServer.start { _ in reply("200 OK", body: completion(answer)) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [
        "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(proxy.url.port!),
    ]
    let session = URLSession(configuration: configuration)
    let url = URL(string: "http://opendms-no-such-host.local")!

    // The proxy works: an ordinary request goes to it.
    _ = try await session.data(from: url)
    #expect(proxy.requests.count == 1)

    // Without it the name is looked up and found nowhere, which takes long. A request to
    // the proxy would arrive at once.
    let task = Task { try await classifier(at: url, session: session).classify(request) }
    try await Task.sleep(for: .seconds(2))
    task.cancel()
    await #expect(throws: (any Error).self) { try await task.value }
    #expect(proxy.requests.count == 1)
}

@Test(.timeLimit(.minutes(1))) func cancellingTheTaskCancelsTheRequest() async throws {
    let server = try await ollama(chat: nil)
    let classifier = try classifier(at: server.url)
    let task = Task { try await classifier.classify(request) }
    while server.requests.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    while !server.connectionWasClosed { try await Task.sleep(for: .milliseconds(10)) }
}

@Test(.timeLimit(.minutes(1))) func availabilityPassesOnACancellation() async throws {
    let server = try await LocalServer.start { _ in nil }
    let classifier = try classifier(at: server.url)
    let task = Task { try await classifier.availability() }
    while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

/// A minimal HTTP server on the loopback interface. It chooses the reply by the path, and
/// gives none if that is nil.
private final class LocalServer: Sendable {
    private struct State {
        var requests: [String] = []
        var connections: [NWConnection] = []
        var closed = false
    }

    private let listener: NWListener
    private let route: @Sendable (String) -> Data?
    private let state = Mutex(State())

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    var requests: [String] { state.withLock { $0.requests } }
    var connectionWasClosed: Bool { state.withLock { $0.closed } }

    private init(route: @escaping @Sendable (String) -> Data?) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.route = route
    }

    deinit {
        listener.cancel()
        state.withLock { $0.connections.forEach { $0.cancel() } }
    }

    static func start(route: @escaping @Sendable (String) -> Data?) async throws -> LocalServer {
        let server = try LocalServer(route: route)
        server.listener.newConnectionHandler = { [weak server] connection in
            server?.state.withLock { $0.connections.append(connection) }
            connection.start(queue: .global())
            server?.receive(on: connection, so: Data())
        }
        await withCheckedContinuation { continuation in
            server.listener.stateUpdateHandler = { [weak server] state in
                if case .ready = state {
                    server?.listener.stateUpdateHandler = nil
                    continuation.resume()
                }
            }
            server.listener.start(queue: .global())
        }
        return server
    }

    private func receive(on connection: NWConnection, so far: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, ended, error in
            guard let self else { return }
            let received = far + (data ?? Data())
            if ended || error != nil {
                state.withLock { $0.closed = true }
            } else if Self.isComplete(received) {
                let text = String(decoding: received, as: UTF8.self)
                state.withLock { $0.requests.append(text) }
                if let reply = route(String(text.split(separator: " ", maxSplits: 2)[1])) {
                    connection.send(content: reply, completion: .contentProcessed { _ in })
                }
                receive(on: connection, so: Data())
            } else {
                receive(on: connection, so: received)
            }
        }
    }

    private static func isComplete(_ request: Data) -> Bool {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
        let length = head.firstMatch(of: /(?i)content-length: *([0-9]+)/).flatMap { Int($0.1) } ?? 0
        return request.distance(from: end.upperBound, to: request.endIndex) >= length
    }
}
