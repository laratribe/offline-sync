import Foundation
import Network

struct ReceivedRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

enum Reply {
    case status(Int, String = "", [String: String] = [:])
    case disconnect
    case hang
}

/// A minimal HTTP/1.1 server. Replies are taken from `replies` unless `handler` is set.
final class LocalServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "server", attributes: .concurrent)
    private let lock = NSLock()
    private var log: [ReceivedRequest] = []
    private var replies: [Reply] = []
    private var open: [NWConnection] = []
    var handler: ((ReceivedRequest) -> Reply)?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.open.append(connection) }
            connection.start(queue: self.queue)
            self.receive(connection, Data())
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    var url: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
    var requests: [ReceivedRequest] { lock.withLock { log } }
    func reply(_ reply: Reply) { lock.withLock { replies.append(reply) } }

    func stop() {
        listener.cancel()
        lock.withLock { open.forEach { $0.cancel() } }
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self, error == nil else { return }
            var buffer = buffer
            buffer.append(data ?? Data())
            if let (request, rest) = Self.parse(buffer) {
                self.answer(connection, request)
                if !rest.isEmpty || !done { self.receive(connection, rest) }
            } else if !done {
                self.receive(connection, buffer)
            }
        }
    }

    private static func parse(_ data: Data) -> (ReceivedRequest, Data)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard data.endIndex - end.upperBound >= length else { return nil }
        let first = lines[0].split(separator: " ")
        let body = Data(data[end.upperBound..<(end.upperBound + length)])
        return (ReceivedRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: body), Data(data[(end.upperBound + length)...]))
    }

    private func answer(_ connection: NWConnection, _ request: ReceivedRequest) {
        let reply = lock.withLock { () -> Reply in
            log.append(request)
            if let handler { return handler(request) }
            return replies.isEmpty ? .status(500) : replies.removeFirst()
        }
        switch reply {
        case .hang: break
        case .disconnect: connection.cancel()
        case let .status(code, body, headers):
            var head = "HTTP/1.1 \(code) X\r\nContent-Length: \(body.utf8.count)\r\n"
            for (name, value) in headers { head += "\(name): \(value)\r\n" }
            connection.send(content: Data((head + "\r\n" + (request.method == "HEAD" ? "" : body)).utf8), completion: .contentProcessed { _ in })
        }
    }
}
