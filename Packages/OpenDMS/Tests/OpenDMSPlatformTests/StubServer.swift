import Foundation
import Synchronization

/// Answers the requests of one test without any network.
///
/// Servers are told apart by the repository in the URL, so tests can run in parallel.
final class StubServer: Sendable {
    enum Behavior: Sendable {
        case normal
        /// The server always sends the whole file, whatever range was asked for.
        case ignoresRanges
        case status(Int)
        /// Sends this many bytes, then nothing more until `breakConnection()`.
        case stall(after: Int)
        /// A page of its own with status 200, whatever was asked for.
        case page(Data)
        /// Sends these bytes without saying how many there are, and never ends.
        case endless(Data)
    }

    private struct State {
        var files: [String: Data] = [:]
        var behaviors: [String: Behavior] = [:]
        var requests: [URLRequest] = []
        var stalled: (@Sendable () -> Void)?
    }

    private static let servers = Mutex<[String: StubServer]>([:])

    let repository = "stub/\(UUID().uuidString)"
    private let state = Mutex(State())

    init(files: [String: Data]) {
        state.withLock { $0.files = files }
        Self.servers.withLock { $0[repository] = self }
    }

    var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    var requests: [URLRequest] { state.withLock { $0.requests } }

    func set(_ behavior: Behavior, for file: String) {
        state.withLock { $0.behaviors[file] = behavior }
    }

    func replace(_ file: String, with data: Data) {
        state.withLock { $0.files[file] = data }
    }

    /// Ends the stalled answer with an error, and answers normally from then on.
    ///
    /// Call it once the client has the bytes: a session drops bytes that it has not
    /// handed over yet when the connection fails.
    func breakConnection() {
        let stalled = state.withLock { state in
            state.behaviors = [:]
            defer { state.stalled = nil }
            return state.stalled
        }
        stalled?()
    }

    fileprivate func stall(_ fail: @escaping @Sendable () -> Void) {
        state.withLock { $0.stalled = fail }
    }

    fileprivate static func server(for url: URL) -> StubServer? {
        servers.withLock { servers in servers.first { url.path().contains($0.key) }?.value }
    }

    fileprivate func answer(_ request: URLRequest) -> (behavior: Behavior, file: Data) {
        state.withLock { state in
            state.requests.append(request)
            let name = request.url?.lastPathComponent ?? ""
            return (state.behaviors[name] ?? .normal, state.files[name] ?? Data())
        }
    }
}

private final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let server = StubServer.server(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (behavior, file) = server.answer(request)
        var start = 0
        if let range = request.value(forHTTPHeaderField: "Range")?.wholeMatch(of: /bytes=([0-9]+)-/) {
            start = Int(range.1) ?? 0
        }
        var status = start > 0 ? 206 : 200
        switch behavior {
        case .ignoresRanges: (start, status) = (0, 200)
        case .status(let code): status = code
        default: break
        }

        var body = Data(file.dropFirst(start))
        switch behavior {
        case .page(let data), .endless(let data): (body, status) = (data, 200)
        default: break
        }
        var headers = ["Content-Length": "\(body.count)"]
        if case .endless = behavior { headers = [:] }
        if status == 206 { headers["Content-Range"] = "bytes \(start)-\(file.count - 1)/\(file.count)" }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        switch behavior {
        case .stall(let count):
            nonisolated(unsafe) let connection = self
            server.stall {
                connection.client?.urlProtocol(connection, didFailWithError: URLError(.networkConnectionLost))
            }
            client?.urlProtocol(self, didLoad: Data(body.prefix(count)))
        case .endless:
            client?.urlProtocol(self, didLoad: body)
        default:
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
