import Foundation
import Network

// Tiny HTTP/1.1 server on 0.0.0.0:<port> using Network.framework so we pull in
// no third-party web-server dependency. Serves the GET routes it was given
// (JSON bodies produced per request); everything else is 404. Requests are a
// single small GET, so we just read until the end of headers and reply.
final class HTTPServer {
    private let port: NWEndpoint.Port
    private let routes: [String: () -> Data]
    private let postRoutes: [String: (Data) -> Data]
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "aiclock.http")
    private let routeQueue = DispatchQueue(label: "aiclock.http.routes", attributes: .concurrent)

    /// Called (on the server queue) with (path, remoteIP) for every request.
    /// The ESP32-S3 polls /status constantly, so this is how the app learns
    /// the device's LAN address without any scanning.
    var onRequest: ((String, String) -> Void)?

    init(port: UInt16, routes: [String: () -> Data],
         postRoutes: [String: (Data) -> Data] = [:]) {
        self.port = NWEndpoint.Port(rawValue: port)!
        self.routes = routes
        self.postRoutes = postRoutes
    }

    private var local = false
    func stop() { listener?.cancel() }

    func start(localReady: ((UInt16) -> Void)? = nil) throws {
        local = localReady != nil
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if local { params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        let listener = try NWListener(using: params, on: port)
        if let localReady {
            listener.stateUpdateHandler = { [weak listener] state in
                if case .ready = state, let p = listener?.port { localReady(p.rawValue) }
            }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
            process(conn, buf: buffer, isComplete: false, error: nil)
            return
        }
        readMore(conn, buffer: buffer)
    }

    private func readMore(_ conn: NWConnection, buffer: Data) {
        let expiry = DispatchWorkItem { conn.cancel() }
        queue.asyncAfter(deadline: .now() + 10, execute: expiry)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            expiry.cancel()
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let data = data { buf.append(data) }
            self.process(conn, buf: buf, isComplete: isComplete, error: error)
        }
    }

    private func process(_ conn: NWConnection, buf: Data, isComplete: Bool, error: NWError?) {
        if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
            guard range.upperBound <= 16_384 else { self.reject(conn, status: "431 Request Header Fields Too Large"); return }
            let header = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
            // NB: "\r\n" is a single grapheme cluster in Swift, so a
            // Character-equality split on "\r"/"\n" never fires — use
            // isNewline, which is true for the CRLF cluster.
            let headerLines = header.split(whereSeparator: { $0.isNewline })
            let firstLine = headerLines.first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count >= 1 ? String(parts[0]).uppercased() : "GET"
            let path = parts.count >= 2 ? String(parts[1]) : "/"

            if local {
                let hosts = headerLines.filter { $0.lowercased().hasPrefix("host:") }
                guard let p = listener?.port, hosts.count == 1,
                      hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == "127.0.0.1:\(p.rawValue)" else {
                    reject(conn, status: "403 Forbidden"); return
                }
            }
            // POST bodies: wait until Content-Length bytes have arrived.
            var contentLength = 0
            var hasContentLength = false
            for line in headerLines {
                let lower = line.lowercased()
                guard !lower.hasPrefix("transfer-encoding:") else {
                    self.reject(conn, status: "400 Bad Request"); return
                }
                if lower.hasPrefix("content-length:") {
                    let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                    guard !hasContentLength, !value.isEmpty,
                          value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                          let length = Int(value) else {
                        self.reject(conn, status: "400 Bad Request"); return
                    }
                    guard length <= 1_000_000 else { self.reject(conn, status: "413 Payload Too Large"); return }
                    contentLength = length
                    hasContentLength = true
                }
            }
            let bodyAvailable = buf.count - range.upperBound
            if bodyAvailable < contentLength {
                if isComplete || error != nil { conn.cancel() } else { self.readMore(conn, buffer: buf) }
                return
            }
            let bodyEnd = min(buf.count, range.upperBound + contentLength)
            let requestBody = buf.subdata(in: range.upperBound..<bodyEnd)
            let connections = headerLines.filter { $0.lowercased().hasPrefix("connection:") }
            let reuse = method == "GET" && path == "/snapshot" && parts.last == "HTTP/1.1"
                && connections.count == 1 && connections[0].dropFirst(11)
                    .trimmingCharacters(in: .whitespaces).lowercased() == "keep-alive"
                && contentLength == 0 && !isComplete && error == nil
            self.respond(conn, method: method, path: path, requestBody: requestBody,
                         remainder: reuse ? Data(buf.dropFirst(bodyEnd)) : nil)
        } else if buf.count > 16_384 {
            self.reject(conn, status: "431 Request Header Fields Too Large")
        } else if isComplete || error != nil {
            conn.cancel()
        } else {
            self.readMore(conn, buffer: buf)
        }
    }

    private func reject(_ conn: NWConnection, status: String) {
        let response = Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func respond(_ conn: NWConnection, method: String, path: String, requestBody: Data, remainder: Data?) {
        let clean = path.split(separator: "?").first.map(String.init) ?? path
        if method == "GET", case let .hostPort(host, _) = conn.endpoint {
            // "192.168.1.4%en0" -> "192.168.1.4"
            let ip = String(host.debugDescription.split(separator: "%").first ?? "")
            if !ip.isEmpty { onRequest?(clean, ip) }
        }
        routeQueue.async { [routes, postRoutes, local] in
            let body: Data
            let statusLine: String
            let contentType: String
            if method == "POST", let handler = postRoutes[clean] {
                body = handler(requestBody)
                statusLine = "200 OK"
                contentType = "application/json"
            } else if method == "GET", let provider = routes[clean] {
                body = provider()
                statusLine = "200 OK"
                contentType = local ? "text/html; charset=utf-8" : "application/json"
            } else {
                body = Data("not found".utf8)
                statusLine = "404 Not Found"
                contentType = "text/plain"
            }
            let header = "HTTP/1.1 \(statusLine)\r\n"
                + "Content-Type: \(contentType)\r\n"
                + "Content-Length: \(body.count)\r\n"
                + (local ? "Cache-Control: no-store\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'\r\n" : "Access-Control-Allow-Origin: *\r\n")
                + "Connection: \(remainder == nil ? "close" : "keep-alive")\r\n\r\n"
            var response = Data(header.utf8)
            response.append(body)
            conn.send(content: response, completion: .contentProcessed { error in
                guard error == nil, let remainder else { conn.cancel(); return }
                self.receive(conn, buffer: remainder)
            })
        }
    }
}
