import Foundation
import Network
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// One canned HTTP answer per connection, on loopback.
final class MockServer: @unchecked Sendable {
    let listener: NWListener
    private let lock = NSLock()
    private var _requests: [String] = []
    var requests: [String] { lock.withLock { _requests } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(_ answer: String) async throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: p)
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                guard let self else { return }
                self.lock.withLock { self._requests.append(String(decoding: data ?? Data(), as: UTF8.self)) }
                c.send(content: Data(answer.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
        }
        let l = listener
        await withCheckedContinuation { done in
            l.stateUpdateHandler = { if case .ready = $0 { l.stateUpdateHandler = nil; done.resume() } }
            l.start(queue: .global())
        }
    }
    deinit { listener.cancel() }
}

@Suite struct EndpointCheckTests {
    func http(_ status: String, _ body: String, _ extra: String = "") -> String {
        "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\(extra)Connection: close\r\n\r\n\(body)"
    }

    @Test func listsTheModelsOfAServer() async throws {
        let server = try await MockServer(http("200 OK", #"{"data":[{"id":"qwen3-vl"}]}"#))
        let e = ModelEndpoint(name: "t", address: "http://127.0.0.1:\(server.port)/v1")
        #expect(await EndpointCheck.run(e, key: "synthetic") == .answered(["qwen3-vl"]))
        #expect(server.requests.count == 1 && server.requests[0].hasPrefix("GET /v1/models ") && server.requests[0].contains("Bearer synthetic"))
    }

    @Test func aRedirectNeverCarriesTheKeyAway() async throws {
        let other = try await MockServer(http("200 OK", #"{"data":[]}"#))
        let server = try await MockServer(http("302 Found", "", "Location: http://127.0.0.1:\(other.port)/v1/models\r\n"))
        let e = ModelEndpoint(name: "t", format: .anthropic, address: "http://127.0.0.1:\(server.port)/v1")
        guard case .failed = await EndpointCheck.run(e, key: "synthetic") else { Issue.record("followed the redirect"); return }
        #expect(other.requests.isEmpty)
    }
}
