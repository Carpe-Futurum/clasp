import Darwin
import Foundation

/// A provider base URL, checked and rebuilt from its parts (server.py: parse_base, check_target).
///
/// The user chooses the provider, so any host is possible by design. What is ruled out:
/// credentials, a query or a fragment (they would let the URL pick a path other than
/// <base>/chat/completions), odd characters, link-local and multicast addresses (cloud metadata
/// services), and plain http:// to the internet.
public struct BaseURL: Equatable {
    public struct Bad: Error, Equatable { public let message: String; init(_ m: String) { message = m } }

    public let scheme: String
    public let host: String
    public let port: Int
    public let path: String

    public init(_ raw: String) throws {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7f }) {
            throw Bad("The base URL contains characters that are not allowed.")
        }
        guard let sep = base.range(of: "://") else {
            throw Bad("The base URL must start with https:// (or http:// for this computer or the local network).")
        }
        let scheme = base[..<sep.lowerBound].lowercased()
        let rest = base[sep.upperBound...]
        let netloc = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        var path = String(rest.dropFirst(netloc.count))
        if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = String(path[..<cut]) }
        // Host and port, like Python's urlsplit: [v6]:port or name:port.
        let hostPort = netloc.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        var host = "", portText = ""
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { throw Bad("The base URL is not valid.") }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let after = hostPort[hostPort.index(after: close)...]
            if after.hasPrefix(":") { portText = String(after.dropFirst()) } else if !after.isEmpty { throw Bad("The base URL is not valid.") }
        } else if let colon = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colon])
            portText = String(hostPort[hostPort.index(after: colon)...])
        } else {
            host = hostPort
        }
        host = host.lowercased()
        var port: Int?
        if !portText.isEmpty {
            guard portText.allSatisfy(\.isASCII), let p = Int(portText), (0...65535).contains(p) else { throw Bad("The base URL is not valid.") }
            port = p
        }
        guard ["http", "https"].contains(scheme), !host.isEmpty else {
            throw Bad("The base URL must start with https:// (or http:// for this computer or the local network).")
        }
        if netloc.contains("@") || base.contains("?") || base.contains("#") {
            throw Bad("The base URL must not contain a user name, \"?\" or \"#\".")
        }
        self.scheme = scheme
        self.host = host
        self.port = port ?? (scheme == "https" ? 443 : 80)
        while path.hasSuffix("/") { path.removeLast() }
        self.path = path
    }

    /// The base rebuilt from the checked parts; requests go to <this>/chat/completions.
    public var string: String {
        let suffix = port == (scheme == "https" ? 443 : 80) ? "" : ":\(port)"
        return "\(scheme)://\(host.contains(":") ? "[\(host)]" : host)\(suffix)\(path)"
    }

    /// Refuses addresses no model provider lives on and keeps plain http off the internet. The check
    /// runs on the resolved addresses, so a name cannot hide one.
    public func checkTarget() throws {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            throw Bad("Cannot find the host \(host).")
        }
        defer { freeaddrinfo(first) }
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            if let ip = IP(ai.pointee.ai_addr) {
                if ip.isLinkLocal || ip.isMulticast || ip.isUnspecified || ip.isEC2Metadata {
                    throw Bad("\(host) points to an address that is not allowed.")
                }
                if scheme == "http" && ip.isGlobal {
                    throw Bad("Plain http:// is only accepted for this computer or the local network. Use https://.")
                }
            }
            p = ai.pointee.ai_next
        }
    }
}

/// An IPv4 or IPv6 address, with the address classes BaseURL checks. IPv4-mapped IPv6 counts as IPv4.
public struct IP {
    public let bytes: [UInt8]  // 4 or 16

    public init?(_ sa: UnsafeMutablePointer<sockaddr>?) {
        guard let sa else { return nil }
        if Int32(sa.pointee.sa_family) == AF_INET {
            var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            bytes = withUnsafeBytes(of: &a) { Array($0) }
        } else if Int32(sa.pointee.sa_family) == AF_INET6 {
            var a = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            let b = withUnsafeBytes(of: &a) { Array($0) }
            bytes = b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xff && b[11] == 0xff ? Array(b[12...]) : b
        } else {
            return nil
        }
    }

    public init?(_ text: String) {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            bytes = b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xff && b[11] == 0xff ? Array(b[12...]) : b
        } else {
            return nil
        }
    }

    var v4: Bool { bytes.count == 4 }

    private func inNet(_ net: [UInt8], _ bits: Int) -> Bool {
        guard net.count == bytes.count else { return false }
        for i in 0..<bits / 8 where bytes[i] != net[i] { return false }
        let rem = bits % 8
        if rem > 0 {
            let mask = UInt8(0xff) << (8 - rem)
            return bytes[bits / 8] & mask == net[bits / 8] & mask
        }
        return true
    }

    private static func v6(_ groups: [UInt16]) -> [UInt8] {
        var g = groups + Array(repeating: 0, count: 8 - groups.count)
        g = Array(g.prefix(8))
        return g.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
    }

    public var isLinkLocal: Bool { v4 ? inNet([169, 254, 0, 0], 16) : inNet(Self.v6([0xfe80]), 10) }
    public var isMulticast: Bool { v4 ? inNet([224, 0, 0, 0], 4) : bytes[0] == 0xff }
    public var isUnspecified: Bool { bytes.allSatisfy { $0 == 0 } }
    public var isEC2Metadata: Bool { !v4 && bytes == Self.v6([0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254]) }

    /// Python's ipaddress `is_global`, for the ranges that matter here.
    public var isGlobal: Bool {
        let notGlobal: [([UInt8], Int)] = v4
            ? [([0, 0, 0, 0], 8), ([10, 0, 0, 0], 8), ([100, 64, 0, 0], 10), ([127, 0, 0, 0], 8), ([169, 254, 0, 0], 16),
               ([172, 16, 0, 0], 12), ([192, 0, 0, 0], 24), ([192, 0, 2, 0], 24), ([192, 168, 0, 0], 16), ([198, 18, 0, 0], 15),
               ([198, 51, 100, 0], 24), ([203, 0, 113, 0], 24), ([240, 0, 0, 0], 4)]
            : [(Self.v6([]), 128), (Self.v6([0, 0, 0, 0, 0, 0, 0, 1]), 128), (Self.v6([0xfc00]), 7), (Self.v6([0xfe80]), 10),
               (Self.v6([0x2001, 0x0db8]), 32), (Self.v6([0x0100]), 64), (Self.v6([0x2001]), 23), (Self.v6([0x0064, 0xff9b, 0x0001]), 48)]
        return !notGlobal.contains { inNet($0.0, $0.1) }
    }
}
