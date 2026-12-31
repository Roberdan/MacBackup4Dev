import Darwin
import Foundation

/// A small HTTP/1.1 server on 127.0.0.1 that plays any number of websites. `connect(to:)` maps
/// `https://<host>/<path>` to `http://127.0.0.1:<port>/@<host>/<path>`, so the code under test keeps
/// working with real-looking addresses and nothing ever leaves this Mac.
final class MockSiteServer: @unchecked Sendable {
    struct Request { let method: String; let host: String; let path: String; let headers: [String: String] }

    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// Never answers.
        var hangs = false

        static func html(_ body: String, _ headers: [String: String] = [:]) -> Response {
            Response(headers: ["Content-Type": "text/html; charset=utf-8"].merging(headers) { $1 }, body: Data(body.utf8))
        }
        static func file(_ body: String, _ type: String) -> Response { Response(headers: ["Content-Type": type], body: Data(body.utf8)) }
        static func status(_ code: Int, _ headers: [String: String] = [:]) -> Response { Response(status: code, headers: headers) }
        static func redirect(_ location: String, _ code: Int = 301) -> Response { Response(status: code, headers: ["Location": location]) }
    }

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var routes: [String: (Request) -> Response] = [:]
    private var log: [Request] = []
    private var isStopped = false
    private var clients: Set<Int32> = []
    /// The threads that hold a socket.
    private let running = DispatchGroup()

    init() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listener = listener
        let isReady = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                listener >= 0 && bind(listener, $0, length) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard isReady else { throw TestFailure.failed("mock server: \(String(cString: strerror(errno)))") }
        port = UInt16(bigEndian: address.sin_port)
        running.enter()
        Thread.detachNewThread { [self] in accept(); running.leave() }
    }

    /// Returns when every socket is closed. A browser opens connections and asks nothing: closed whenever it
    /// liked, one of them changed the count of open descriptors in the middle of a later test.
    func stop() {
        lock.withLock {
            isStopped = true
            for client in clients { shutdown(client, SHUT_RDWR) }
        }
        precondition(running.wait(timeout: .now() + 30) == .success, "mock server: an answer never ended")
    }

    /// `address` is "host/path?query".
    func on(_ address: String, _ answer: @escaping (Request) -> Response) { lock.withLock { routes[address] = answer } }
    func on(_ address: String, _ answer: Response) { on(address) { _ in answer } }

    var requests: [Request] { lock.withLock { log } }
    /// "host/path" of every request, in order.
    var asked: [String] { requests.map { $0.host + $0.path } }
    func forget() { lock.withLock { log = [] } }

    func connect(to url: URL) -> URL {
        URL(string: "http://127.0.0.1:\(port)/@" + url.absoluteString.dropFirst("https://".count))!
    }

    private func accept() {
        defer { close(listener) }
        while !lock.withLock({ isStopped }) {
            var wait = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&wait, 1, 10) > 0 else { continue }
            let client = Darwin.accept(listener, nil, nil)
            guard client >= 0 else { continue }
            guard lock.withLock({ if !isStopped { clients.insert(client) }; return !isStopped }) else { close(client); return }
            running.enter()
            Thread.detachNewThread { [self] in serve(client); running.leave() }
        }
    }

    private func serve(_ client: Int32) {
        // Under the lock: `stop` must not touch a number that already belongs to another file.
        defer { lock.withLock { clients.remove(client); _ = close(client) } }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var head = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            head.append(contentsOf: buffer[..<count])
        }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].components(separatedBy: " ")
        guard first.count == 3 else { return }
        let target = first[1].hasPrefix("/@") ? String(first[1].dropFirst(2)) : "unmapped" + first[1]
        let slash = target.firstIndex(of: "/") ?? target.endIndex
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(method: first[0], host: String(target[..<slash]), path: String(target[slash...]), headers: headers)
        let route = lock.withLock { log.append(request); return routes[target] }
        let response = route?(request) ?? .status(404)
        if response.hangs {
            while recv(client, &buffer, buffer.count, 0) > 0 {}
            return
        }
        var answer = "HTTP/1.1 \(response.status) Mock\r\nConnection: close\r\nContent-Length: \(response.body.count)\r\n"
        for (name, value) in response.headers { answer += "\(name): \(value)\r\n" }
        var bytes = Array((answer + "\r\n").utf8)
        if request.method != "HEAD" { bytes += response.body }
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return }
            sent += count
        }
    }
}

/// Time that passes only when somebody waits.
final class MockClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}
