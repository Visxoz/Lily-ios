import Darwin
import Foundation
import os

extension HostAllowlist {
    /// Whether `url`'s host resolves to public addresses alone, nil if it doesn't within 2 s; true behind the user's
    /// own proxy, which resolves names itself
    public static func resolvesPublicly(_ url: URL) async -> Bool? {
        guard !Proxy.resolvesNames else { return true }
        guard let host = url.host(), let addresses = await HTTP.addresses(of: host, within: .seconds(2)), !addresses.isEmpty
        else { return nil }
        return addresses.allSatisfy(HTTP.isPublic)
    }

    /// Checks a connection's address as metrics give it; nil behind the user's own proxy, the only address seen
    public static var admitsAddress: (@Sendable (String) -> Bool)? {
        Proxy.resolvesNames ? nil : { @Sendable address in HTTP.isPublicAddress(address) }
    }
}

/// Where a name a third party hands out really points, so it can't aim Lily at the phone's own network
extension HTTP {
    /// A name that resolved, or a connection that went, somewhere off the public internet, as a VPN or proxy can make it
    struct NotPublic: Error {}

    /// Every address `host` resolves to, nil if it doesn't within `limit` or is cancelled; getaddrinfo blocks, so it
    /// runs on a global queue, left to finish there past the limit
    static func addresses(of host: String, within limit: Duration) async -> [[UInt8]]? {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<[[UInt8]]?, Never>?>(initialState: nil)
        let answer: @Sendable ([[UInt8]]?) -> Void = { found in waiting.withLock { $0.take() }?.resume(returning: found) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting.withLock { $0 = continuation }
                // Cancelled before the continuation was there to answer
                if Task.isCancelled { return answer(nil) }
                DispatchQueue.global(qos: .userInitiated).async { answer(resolve(host)) }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit.dispatchInterval) { answer(nil) }
            }
        } onCancel: {
            answer(nil)
        }
    }

    private static func resolve(_ host: String) -> [[UInt8]]? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &list) == 0, let list else { return nil }
        defer { freeaddrinfo(list) }
        var found: [[UInt8]] = []
        for entry in sequence(first: list, next: { $0.pointee.ai_next }) {
            guard let address = entry.pointee.ai_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                found.append(address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr, Array.init) })
            case AF_INET6:
                found.append(address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr, Array.init) })
            default:
                continue
            }
        }
        return found
    }

    /// An address as connection metrics give it, IPv6 perhaps with its zone
    static func isPublicAddress(_ text: String) -> Bool {
        let bare = String(text.prefix { $0 != "%" })
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, bare, &v4) == 1 { return isPublic(withUnsafeBytes(of: v4, Array.init)) }
        if inet_pton(AF_INET6, bare, &v6) == 1 { return isPublic(withUnsafeBytes(of: v6, Array.init)) }
        return false
    }

    /// Reachable on the internet at large: not loopback, private, shared, link-local, multicast, reserved or kept
    /// for documentation, nor such an IPv4 address carried inside IPv6
    static func isPublic(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            switch (bytes[0], bytes[1], bytes[2]) {
            case (0, _, _), (10, _, _), (127, _, _), (169, 254, _), (192, 168, _), (224..., _, _),
                 (100, 64...127, _), (172, 16...31, _), (198, 18...19, _), (192, 0, 0), (192, 0, 2), (198, 51, 100), (203, 0, 113):
                return false
            default:
                return true
            }
        }
        guard bytes.count == 16 else { return false }
        let embedded = Array(bytes[12...])
        let zeros = bytes[0..<10].allSatisfy { $0 == 0 }
        // Mapped and compatible forms, `::` and `::1` among them, and well-known NAT64, which an IPv6-only Wi-Fi synthesises
        if zeros, bytes[10] == bytes[11], bytes[10] == 0 || bytes[10] == 0xFF { return isPublic(embedded) }
        if bytes[0..<12].elementsEqual([0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) { return isPublic(embedded) }
        // 6to4 carries its IPv4 address straight after the prefix
        if bytes[0] == 0x20, bytes[1] == 0x02 { return isPublic(Array(bytes[2..<6])) }
        // Only global unicast, 2000::/3, short of Teredo, whose IPv4 address is hidden, and documentation
        let prefix = bytes[0..<4]
        return bytes[0] & 0xE0 == 0x20 && !prefix.elementsEqual([0x20, 0x01, 0, 0]) && !prefix.elementsEqual([0x20, 0x01, 0x0D, 0xB8])
    }
}
