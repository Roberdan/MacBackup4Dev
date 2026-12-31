import Darwin
import Foundation

/// A resolved network address, and whether a public website may live there. A page that points to
/// the router, to this Mac or to a cloud metadata service must never make us ask it anything.
enum WebsiteAddress: Equatable {
    case v4([UInt8]), v6([UInt8])

    init?(_ text: String) {
        var four = in_addr(), six = in6_addr()
        if inet_pton(AF_INET, text, &four) == 1 {
            self = .v4(withUnsafeBytes(of: four) { Array($0) })
        } else if inet_pton(AF_INET6, text, &six) == 1 {
            self = .v6(withUnsafeBytes(of: six) { Array($0) })
        } else { return nil }
    }

    static func resolve(_ host: String) throws -> [WebsiteAddress] {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        let code = getaddrinfo(host, nil, &hints, &list)
        guard code == 0 else { throw SafeFetcher.Failure.unreachable("\(host): \(String(cString: gai_strerror(code)))") }
        defer { freeaddrinfo(list) }
        var found: [WebsiteAddress] = []
        var next = list
        while let entry = next?.pointee {
            if entry.ai_family == AF_INET {
                entry.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { address in
                    found.append(.v4(withUnsafeBytes(of: address.pointee.sin_addr) { Array($0) }))
                }
            } else if entry.ai_family == AF_INET6 {
                entry.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { address in
                    found.append(.v6(withUnsafeBytes(of: address.pointee.sin6_addr) { Array($0) }))
                }
            }
            next = entry.ai_next
        }
        return found
    }

    var isPublic: Bool {
        switch self {
        case .v4(let b):
            switch (b[0], b[1], b[2]) {
            case (0, _, _), (10, _, _), (127, _, _), (224..., _, _): return false
            case (100, 64...127, _), (169, 254, _), (172, 16...31, _), (192, 168, _), (198, 18...19, _): return false
            // Reserved for protocols and for documentation.
            case (192, 0, 0), (192, 0, 2), (198, 51, 100), (203, 0, 113): return false
            default: return true
            }
        case .v6(let b):
            // IPv6 forms that carry an IPv4 address are worth what that address is worth.
            if b[..<12] == [0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0] { return WebsiteAddress.v4(Array(b[12...])).isPublic }
            if b[0] == 0x20, b[1] == 0x02 { return WebsiteAddress.v4(Array(b[2..<6])).isPublic }
            if b[..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return WebsiteAddress.v4(Array(b[12...])).isPublic }
            // Only 2000::/3 is routed on the internet: loopback, private, link-local and multicast are all outside.
            guard b[0] & 0xE0 == 0x20 else { return false }
            let isReserved = b[0] == 0x20 && b[1] == 0x01 && (b[2] < 2 || (b[2] == 0x0D && b[3] == 0xB8))
            return !isReserved
        }
    }
}
