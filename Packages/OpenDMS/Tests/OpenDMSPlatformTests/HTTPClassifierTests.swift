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

private func completion(_ content: String, finish: String = "stop", refusal: String? = nil) -> Data {
    var message: [String: Any] = ["role": "assistant", "content": content]
    message["refusal"] = refusal
    let reply: [String: Any] = ["choices": [["finish_reason": finish, "message": message]]]
    return try! JSONSerialization.data(withJSONObject: reply)
}

/// A classifier whose server is a stub, and that stub.
private func stubbed(_ files: [String: Data]) throws -> (HTTPClassifier, StubServer) {
    let server = StubServer(files: files)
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
    let (classifier, server) = try stubbed(["completions": completion(answer)])
    #expect(try await classifier.classify(request) == ClassificationAnswer(
        documentType: "Rechnung", sender: "Werkstatt", date: "2026-05-04", referenceYear: "2026",
        title: "Inspektion", tags: ["Auto"], folder: "Auto", suggestedFolder: ""))

    let sent = try #require(server.requests.last)
    #expect(sent.httpMethod == "POST")
    #expect(sent.url?.path() == "/\(server.repository)/v1/chat/completions")
    #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(sent.timeoutInterval == 120)
    let data = try body(of: sent)
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["model"] as? String == "qwen3.5:4b")
    #expect(json["temperature"] as? Int == 0)
    #expect(json["reasoning_effort"] as? String == "none")
    #expect(json["max_tokens"] as? Int == 300)
    #expect(json["stream"] as? Bool == false)
    #expect(json["messages"] as? [[String: String]] == [
        ["role": "system", "content": request.instructions], ["role": "user", "content": request.documentText],
    ])

    let format = try #require(json["response_format"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema")
    let named = try #require(format["json_schema"] as? [String: Any])
    #expect(named["strict"] as? Bool == true)
    let schema = try #require(named["schema"] as? [String: Any])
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
    completion(answer, finish: "length"), completion(String(answer.prefix(60)), finish: "length"),
    Data("{\"choices\": [".utf8), Data("{\"choices\": []}".utf8), Data("<html>".utf8), Data(),
])
func reportsAnUnusableAnswer(reply: Data) async throws {
    let (classifier, _) = try stubbed(["completions": reply])
    await #expect(throws: ClassifierError.invalidAnswer) { try await classifier.classify(request) }
}

@Test(arguments: [completion("", refusal: "No."), completion("", finish: "content_filter")])
func reportsARefusal(reply: Data) async throws {
    let (classifier, _) = try stubbed(["completions": reply])
    await #expect(throws: ClassifierError.refused) { try await classifier.classify(request) }
}

@Test(arguments: [(404, ClassifierProblem.notDownloaded), (500, .unreachable), (401, .unreachable)])
func reportsAnErrorStatus(status: Int, problem: ClassifierProblem) async throws {
    let (classifier, server) = try stubbed(["completions": completion(answer)])
    server.set(.status(status), for: "completions")
    await #expect(throws: ClassifierError.unavailable(problem)) { try await classifier.classify(request) }
}

@Test func reportsARefusedConnection() async throws {
    let url = URL(string: "http://127.0.0.1:1")!
    let classifier = try HTTPClassifier(baseURL: url, model: "qwen3.5:4b", session: .shared)
    await #expect(throws: ClassifierError.unavailable(.unreachable)) { try await classifier.classify(request) }
    await #expect(throws: ClassifierError.unavailable(.unreachable)) {
        try await HTTPClassifier.models(at: url, session: .shared)
    }
    #expect(await classifier.availability() == .unavailable(.unreachable))
}

private let modelList = Data(
    #"{"data": [{"id": "qwen3.5:4b"}, {"id": "gpt-oss:120b-cloud"}, {"id": "qwen3.5:cloud"}]}"#.utf8)

@Test func listsNoCloudModels() async throws {
    let server = StubServer(files: ["models": modelList])
    let url = URL(string: "http://localhost:11434/\(server.repository)")!
    #expect(try await HTTPClassifier.models(at: url, session: server.session) == ["qwen3.5:4b"])
    #expect(server.requests.last?.url?.path() == "/\(server.repository)/v1/models")
}

@Test func isAvailableIfTheServerHasTheModel() async throws {
    let (classifier, _) = try stubbed(["models": modelList])
    #expect(await classifier.availability() == .available)
    let (other, _) = try stubbed(["models": Data(#"{"data": []}"#.utf8)])
    #expect(await other.availability() == .unavailable(.notDownloaded))
}

@Test func keepsNothingOfTheSessionItIsGiven() {
    let given = URLSessionConfiguration.default
    given.httpAdditionalHeaders = ["Authorization": "Bearer test"]
    given.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "proxy.example.com", "HTTPPort": 8080]
    let used = HTTPClassifier.privateConfiguration(from: given)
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

@Test(arguments: ["302 Found", "307 Temporary Redirect"])
func followsNoRedirect(status: String) async throws {
    let target = try await LocalServer.start(reply: reply("200 OK", body: completion(answer)))
    let server = try await LocalServer.start(
        reply: reply(status, headers: ["Location: \(target.url.absoluteString)/v1/chat/completions"]))
    await #expect(throws: ClassifierError.unavailable(.unreachable)) {
        try await classifier(at: server.url).classify(request)
    }
    #expect(server.requests.count == 1)
    #expect(target.requests.isEmpty)
}

@Test func sendsNoCookiesBack() async throws {
    let server = try await LocalServer.start(
        reply: reply("200 OK", headers: ["Set-Cookie: id=1; Max-Age=600"], body: completion(answer)))
    let classifier = try classifier(at: server.url, session: URLSession(configuration: .default))
    _ = try await classifier.classify(request)
    _ = try await classifier.classify(request)
    #expect(server.requests.count == 2)
    #expect(!server.requests.contains { $0.lowercased().contains("cookie:") })
}

@Test func usesNoProxy() async throws {
    let proxy = try await LocalServer.start(reply: reply("200 OK", body: completion(answer)))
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
    let server = try await LocalServer.start(reply: nil)
    let classifier = try classifier(at: server.url)
    let task = Task { try await classifier.classify(request) }
    while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    while !server.connectionWasClosed { try await Task.sleep(for: .milliseconds(10)) }
}

/// A minimal HTTP server on the loopback interface. It gives every request the same reply,
/// or none at all.
private final class LocalServer: Sendable {
    private struct State {
        var requests: [String] = []
        var connections: [NWConnection] = []
        var closed = false
    }

    private let listener: NWListener
    private let reply: Data?
    private let state = Mutex(State())

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    var requests: [String] { state.withLock { $0.requests } }
    var connectionWasClosed: Bool { state.withLock { $0.closed } }

    private init(reply: Data?) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.reply = reply
    }

    deinit {
        listener.cancel()
        state.withLock { $0.connections.forEach { $0.cancel() } }
    }

    static func start(reply: Data?) async throws -> LocalServer {
        let server = try LocalServer(reply: reply)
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
                state.withLock { $0.requests.append(String(decoding: received, as: UTF8.self)) }
                if let reply {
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
