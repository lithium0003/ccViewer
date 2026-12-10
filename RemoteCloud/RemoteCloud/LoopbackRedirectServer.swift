//
//  LoopbackRedirectServer.swift
//  RemoteCloud
//
//  Created by rei9 on 2026/12/10.
//

import Foundation
import Network

/// A one-purpose HTTP server on 127.0.0.1 for OAuth services that refuse custom URL schemes as redirect URI
/// and ask for a loopback address instead (RFC 8252 7.3).
///
/// The browser of the web authentication session is redirected to http://127.0.0.1:<port><path>?code=...&state=...
/// This server answers that request with a redirect to <forwardTo>?code=...&state=..., a custom URL scheme
/// which the web authentication session takes as its callback. The query is passed on as it is.
final class LoopbackRedirectServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "info.lithium03.ccViewer.LoopbackRedirectServer")
    private let path: String
    private let forwardTo: String
    private var started = false

    /// - Parameters:
    ///   - path: the path of the redirect URI, such as "/oauth2redirect"
    ///   - forwardTo: where to send the browser, without query, such as "myscheme://oauth2redirect"
    init?(path: String, forwardTo: String) {
        let params = NWParameters.tcp
        // loopback only: nothing outside this device can reach the server. The system picks a free port
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params) else {
            return nil
        }
        self.listener = listener
        self.path = path
        self.forwardTo = forwardTo
    }

    /// Starts listening. Returns the port, or nil when the server could not start.
    func start() async -> UInt16? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            queue.async { [self] in
                guard !started else {
                    continuation.resume(returning: nil)
                    return
                }
                started = true
                var answered = false
                listener.stateUpdateHandler = { [self] state in
                    // called on queue
                    switch state {
                    case .ready:
                        if !answered {
                            answered = true
                            continuation.resume(returning: listener.port?.rawValue)
                        }
                    case .failed, .cancelled:
                        if !answered {
                            answered = true
                            continuation.resume(returning: nil)
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [self] connection in
                    handle(connection)
                }
                listener.start(queue: queue)
            }
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            // the request line is all this server reads: wait for the end of it
            if let lineEnd = buffer.range(of: Data("\r\n".utf8)) {
                let line = String(decoding: buffer[buffer.startIndex..<lineEnd.lowerBound], as: UTF8.self)
                respond(connection, requestLine: line)
            }
            else if isComplete || error != nil || buffer.count > 64 * 1024 {
                connection.cancel()
            }
            else {
                receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, requestLine: String) {
        // "GET /oauth2redirect?code=...&state=... HTTP/1.1"
        let parts = requestLine.split(separator: " ")
        var response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        if parts.count >= 2, parts[0] == "GET" {
            let target = parts[1]
            let targetPath = target.prefix(while: { $0 != "?" })
            if targetPath == path {
                var location = forwardTo
                if let q = target.firstIndex(of: "?") {
                    location += target[q...]
                }
                let body = "<html><body><a href=\"\(location.replacingOccurrences(of: "\"", with: "%22"))\">Continue</a></body></html>"
                response = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
            }
        }
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
