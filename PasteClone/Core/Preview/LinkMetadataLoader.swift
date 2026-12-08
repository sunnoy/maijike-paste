import AppKit
import Darwin
import Foundation
@preconcurrency import LinkPresentation

@MainActor
final class LinkMetadataLoader {
    static let shared = LinkMetadataLoader()

    private let cache: NSCache<NSURL, LPLinkMetadata> = {
        let c = NSCache<NSURL, LPLinkMetadata>()
        c.countLimit = 100
        return c
    }()
    private var inflight: [URL: Task<LPLinkMetadata?, Never>] = [:]

    func metadata(for url: URL) async -> LPLinkMetadata? {
        guard Self.isAllowedURL(url) else { return nil }
        let key = url as NSURL
        if let cached = cache.object(forKey: key) { return cached }
        if let task = inflight[url] { return await task.value }
        let task = Task<LPLinkMetadata?, Never> {
            let provider = LPMetadataProvider()
            provider.timeout = 8
            do {
                let metadata = try await provider.startFetchingMetadata(for: url)
                return metadata
            } catch {
                return nil
            }
        }
        inflight[url] = task
        let value = await task.value
        inflight[url] = nil
        if let value { cache.setObject(value, forKey: key) }
        return value
    }

    /// 仅允许公网 http/https URL，拒绝 localhost、环回地址、RFC1918 私网、链路本地与 *.local 主机。
    nonisolated static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        guard var host = url.host(percentEncoded: false)?.lowercased(),
              !host.isEmpty else {
            return false
        }

        // 去掉 IPv6 方括号及 zone ID（例如 [fe80::1%en0]）
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIdx = host.firstIndex(of: "%") {
            host = String(host[..<zoneIdx])
        }
        // 去掉 FQDN 末尾点号
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }

        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local") {
            return false
        }

        // 检查 IPv4（inet_aton 兼容点分十进制及简写/整数/十六进制形式）
        var addr4 = in_addr()
        if inet_aton(host, &addr4) != 0 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            if isBlockedIPv4(ip) { return false }
            return true
        }

        // 检查 IPv6（含 ::1、链路本地 fe80::/10、ULA fc00::/7、IPv4 映射地址 ::ffff:a.b.c.d）
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            if isBlockedIPv6(addr6) { return false }
            return true
        }

        return true
    }

    nonisolated private static func isBlockedIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        if a == 0 { return true }                          // 0.0.0.0/8
        if a == 10 { return true }                         // 10.0.0.0/8 (RFC1918)
        if a == 127 { return true }                        // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return true }            // 169.254.0.0/16 (link-local)
        if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 (RFC1918)
        if a == 192 && b == 168 { return true }            // 192.168.0.0/16 (RFC1918)
        return false
    }

    nonisolated private static func isBlockedIPv6(_ addr: in6_addr) -> Bool {
        let bytes: [UInt8] = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return true }

        // :: (unspecified) or ::1 (loopback)
        let prefix15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if prefix15Zero && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }

        // fe80::/10 (link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }

        // fc00::/7 (unique local address)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }

        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            let ip = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isBlockedIPv4(ip)
        }

        return false
    }
}
