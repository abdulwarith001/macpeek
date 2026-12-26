import Darwin
import Foundation

enum WakeOnLANError: LocalizedError {
    case invalidMACAddress
    case socketCreationFailed(Int32)
    case broadcastFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidMACAddress:
            return "No valid Mac network address is saved yet. Connect once while your Mac is awake."
        case .socketCreationFailed(let code):
            return "Could not create network socket (error \(code))."
        case .broadcastFailed(let code):
            return "Could not broadcast wake packet on Wi-Fi (error \(code))."
        }
    }
}

/// Sends standard 102-byte IEEE Wake-on-LAN UDP magic packets (`6× 0xFF` + `16× MAC`)
/// on local Wi-Fi broadcast addresses (ports 9 and 7).
enum WakeOnLANService {
    static let standardPorts: [UInt16] = [9, 7]

    static func buildMagicPacket(macAddress: String) -> Data? {
        guard let bytes = StreamCodec.parseMACAddressBytes(macAddress) else {
            return nil
        }
        var packet = Data(capacity: 102)
        packet.append(contentsOf: repeatElement(0xFF, count: 6))
        for _ in 0..<16 {
            packet.append(contentsOf: bytes)
        }
        return packet
    }

    static func sendMagicPackets(to macAddresses: [String]) throws -> Int {
        let packets = StreamCodec.normalizedUniqueMACAddresses(macAddresses)
            .compactMap(buildMagicPacket(macAddress:))
        guard !packets.isEmpty else {
            throw WakeOnLANError.invalidMACAddress
        }

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else {
            throw WakeOnLANError.socketCreationFailed(errno)
        }
        defer { close(sock) }

        var enableBroadcast: Int32 = 1
        guard setsockopt(
            sock,
            SOL_SOCKET,
            SO_BROADCAST,
            &enableBroadcast,
            socklen_t(MemoryLayout<Int32>.size)
        ) == 0 else {
            throw WakeOnLANError.broadcastFailed(errno)
        }

        var broadcastTargets = localSubnetBroadcastAddresses()
        if !broadcastTargets.contains("255.255.255.255") {
            broadcastTargets.append("255.255.255.255")
        }

        var sentCount = 0
        var lastError: Int32 = 0

        for packet in packets {
            for host in broadcastTargets {
                for port in standardPorts {
                    var addr = sockaddr_in()
                    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    addr.sin_family = sa_family_t(AF_INET)
                    addr.sin_port = port.bigEndian
                    guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { continue }

                    let result = packet.withUnsafeBytes { rawBuffer -> Int in
                        guard let base = rawBuffer.baseAddress else { return -1 }
                        return withUnsafePointer(to: &addr) { addrPtr in
                            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddrPtr in
                                sendto(sock, base, rawBuffer.count, 0, sockAddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }

                    if result == packet.count {
                        sentCount += 1
                    } else {
                        lastError = errno
                    }
                }
            }
        }

        guard sentCount > 0 else {
            throw WakeOnLANError.broadcastFailed(lastError)
        }
        return sentCount
    }

    /// Computes active IPv4 Wi-Fi/Ethernet subnet broadcast addresses so routers that filter
    /// limited broadcasts (`255.255.255.255`) still deliver directed subnet magic packets.
    private static func localSubnetBroadcastAddresses() -> [String] {
        var results: [String] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return results
        }
        defer { freeifaddrs(ifaddrPtr) }

        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = current {
            let entry = ptr.pointee
            defer { current = entry.ifa_next }

            guard let namePtr = entry.ifa_name,
                  let addrPtr = entry.ifa_addr,
                  let maskPtr = entry.ifa_netmask,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  (entry.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
                  (entry.ifa_flags & UInt32(IFF_UP)) != 0 else {
                continue
            }
            let name = String(cString: namePtr)
            guard name.hasPrefix("en") else { continue }

            let ip = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let mask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let broadcast = ip | ~mask
            var bAddr = in_addr(s_addr: broadcast)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &bAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                let text = String(cString: buffer)
                if !results.contains(text) {
                    results.append(text)
                }
            }
        }
        return results
    }
}
