import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - 数据模型

/// 一条 IP / MAC 冲突线索
struct IPConflict: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case ipClash      = "IP 冲突"
        case macMultiIP   = "MAC 多 IP"
        case selfConflict = "本机 IP 被占用"
    }

    let id = UUID()
    let kind: Kind
    let ip: String
    let macs: [String]

    var title: String {
        switch kind {
        case .ipClash:      return "\(ip) 被 \(macs.count) 个 MAC 同时认领"
        case .macMultiIP:   return "\(macs.first ?? "?") 出现在 \(ip) 等多个 IP"
        case .selfConflict: return "本机地址 \(ip) 被其他设备占用"
        }
    }

    var detail: String {
        switch kind {
        case .ipClash:
            return "同一个 IP 在采样中对应了多个网卡地址，典型的静态 IP 冲突或 ARP 欺骗。"
        case .macMultiIP:
            return "同一个网卡出现在多个 IP 上，可能是单网卡多 IP / 虚拟机，也可能是 MAC 克隆。"
        case .selfConflict:
            return "ARP 表里本机 IP 对应的 MAC 与本机真实 MAC 不一致，说明有人冒用了本机地址。"
        }
    }

    var isCritical: Bool { kind != .macMultiIP }
}

/// 一次完整检测的报告
struct IPConflictReport {
    var conflicts: [IPConflict] = []
    var checkedIPs: Int = 0
    var arpEntries: Int = 0
    var localIP: String = ""
    var localMAC: String?
    var diagnostic: String = ""
}

// MARK: - ARP 表读取

/// 读取内核 ARP / 邻居表。iOS 没有 /proc/net/arp，走 BSD sysctl(PF_ROUTE)。
enum ARPTable {
    /// 返回 IP -> MAC 映射（MAC 形如 "AA:BB:CC:DD:EE:FF"）
    static func read() -> [String: String] {
        var result: [String: String] = [:]
        // NET_RT_FLAGS = 2，RTF_LLINFO = 0x400。
        // 注意：Swift 未导出 RTF_LLINFO 与 rt_msghdr，故用数值常量 + 手动解析字节流。
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, 2, 0x400]
        var needed = 0
        let first = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, UInt32(buf.count), nil, &needed, nil, 0)
        }
        guard first == 0, needed > 0 else { return result }

        var buffer = [UInt8](repeating: 0, count: needed)
        let status = buffer.withUnsafeMutableBytes { raw -> Int32 in
            mib.withUnsafeMutableBufferPointer { buf in
                sysctl(buf.baseAddress, UInt32(buf.count), raw.baseAddress, &needed, nil, 0)
            }
        }
        guard status == 0, needed <= buffer.count else { return result }

        // Apple 设备均为小端；从字节流按小端读取 16/32 位整数，避免结构体对齐问题。
        func u16(_ at: Int) -> UInt16 {
            UInt16(buffer[at]) | (UInt16(buffer[at + 1]) << 8)
        }
        func u32(_ at: Int) -> UInt32 {
            UInt32(buffer[at]) | (UInt32(buffer[at + 1]) << 8)
                | (UInt32(buffer[at + 2]) << 16) | (UInt32(buffer[at + 3]) << 24)
        }

        // sizeof(rt_msghdr) 在 64 位 Darwin 上为 152；rtm_msglen @0(2B)，rtm_addrs @12(4B)
        let headerSize = 152
        let rtaMax: Int32 = 0x2000
        var offset = 0

        while offset + headerSize <= needed {
            let msglen = Int(u16(offset))
            guard msglen >= headerSize, offset + msglen <= needed else { break }
            defer { offset += msglen }

            let addrs = Int32(u32(offset + 12))
            var saOffset = offset + headerSize
            let msgEnd = offset + msglen
            var ip: String?
            var mac: String?
            var bit: Int32 = 0x1

            while saOffset < msgEnd && bit <= rtaMax {
                defer { bit <<= 1 }
                guard addrs & bit != 0 else { continue }
                guard saOffset + 2 <= msgEnd else { break }
                let saLen = Int(buffer[saOffset])
                let family = Int32(buffer[saOffset + 1])
                guard saLen >= 2, saOffset + saLen <= msgEnd else { break }

                if family == AF_INET, saLen >= 8 {
                    let octets = (4..<8).map { buffer[saOffset + $0] }
                    ip = octets.map(String.init).joined(separator: ".")
                } else if family == AF_LINK, saLen >= 8 {
                    // sockaddr_dl: sdl_nlen @5，sdl_alen @6，sdl_data @8
                    let nlen = Int(buffer[saOffset + 5])
                    let alen = Int(buffer[saOffset + 6])
                    let dataStart = saOffset + 8
                    if alen >= 6, dataStart + nlen + 6 <= saOffset + saLen {
                        let bytes = (0..<6).map { buffer[dataStart + nlen + $0] }
                        mac = bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
                    }
                }

                // 路由消息里的 sockaddr 按 8 字节对齐
                saOffset += max((saLen + 7) & ~7, 8)
            }

            if let ip = ip, let mac = mac {
                result[ip] = mac.uppercased()
            }
        }
        return result
    }

    /// 读取本机 WiFi 网卡的 MAC（en0/en1 的 AF_LINK 地址）
    static func localMAC() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = pointer.pointee
            let name = String(cString: ifa.ifa_name)
            guard (name == "en0" || name == "en1"),
                  let addr = ifa.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_LINK) else { continue }
            let nlen = Int(UnsafeRawPointer(addr).load(fromByteOffset: 5, as: UInt8.self))
            let alen = Int(UnsafeRawPointer(addr).load(fromByteOffset: 6, as: UInt8.self))
            guard alen >= 6 else { continue }
            let base = UnsafeRawPointer(addr).advanced(by: 8)
            let bytes = (0..<6).map { base.load(fromByteOffset: nlen + $0, as: UInt8.self) }
            return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        return nil
    }
}

// MARK: - 主动探测

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

/// 向目标 IP 发一个空 UDP 包，目的只是促使内核做一次 ARP 解析（端口无需开放）。
private enum ARPTrigger {
    static func poke(ip: String) {
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return }
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(9).bigEndian   // discard 端口
        let value = (UInt32(parts[0]) << 24) | (UInt32(parts[1]) << 16)
                  | (UInt32(parts[2]) << 8) | UInt32(parts[3])
        addr.sin_addr.s_addr = value.bigEndian

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { close(fd) }
        withUnsafePointer(to: &addr) { ap in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                _ = sendto(fd, nil, 0, 0, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

// MARK: - 检测器

struct IPConflictScanner {
    /// 多轮触发 ARP 解析并采样 ARP 表，分析冲突。
    static func detect(
        networkInfo: NetworkInfo,
        rounds: Int = 3,
        progress: @escaping (Double, String) -> Void
    ) async -> IPConflictReport {
        // 把本机 IP 也纳入探测：它既参与"本机地址被占用"判定，
        // 也可能与别的设备构成 IP 冲突。
        var candidates = hostsToScan(for: networkInfo)
        candidates.append(networkInfo.ipAddress)
        var report = IPConflictReport()
        report.checkedIPs = candidates.count
        report.localIP = networkInfo.ipAddress
        report.localMAC = ARPTable.localMAC()
        let candidateSet = Set(candidates)

        // ip -> 采样期间出现过的所有 MAC
        var observed: [String: Set<String>] = [:]

        for round in 1...rounds {
            if Task.isCancelled { break }

            // 并发触发 ARP 解析
            for chunk in candidates.chunked(into: 64) {
                if Task.isCancelled { break }
                await withTaskGroup(of: Void.self) { group in
                    for ip in chunk {
                        group.addTask { ARPTrigger.poke(ip: ip) }
                    }
                    await group.waitForAll()
                }
            }

            // 给 ARP 应答一点到达时间
            try? await Task.sleep(nanoseconds: 180_000_000)

            let arp = ARPTable.read()
            report.arpEntries = arp.count
            for (ip, mac) in arp where candidateSet.contains(ip) {
                observed[ip, default: []].insert(mac.uppercased())
            }
            progress(Double(round) / Double(rounds), "第 \(round)/\(rounds) 轮采样 · ARP 表 \(arp.count) 条")
        }

        // ---------- 分析 ----------

        // 1) 同一 IP 对应多个 MAC → IP 冲突
        for (ip, macs) in observed where macs.count >= 2 {
            report.conflicts.append(
                IPConflict(kind: .ipClash, ip: ip, macs: macs.sorted())
            )
        }

        // 2) 同一 MAC 出现在多个 IP（提示级）
        var ipsByMAC: [String: Set<String>] = [:]
        for (ip, macs) in observed {
            for mac in macs { ipsByMAC[mac, default: []].insert(ip) }
        }
        for (mac, ips) in ipsByMAC where ips.count >= 2 {
            report.conflicts.append(
                IPConflict(kind: .macMultiIP, ip: ips.sorted().joined(separator: "、"), macs: [mac])
            )
        }

        // 3) 本机 IP 被占用：ARP 表里本机地址对应的 MAC != 本机真实 MAC
        if let localMAC = report.localMAC {
            let macs = observed[networkInfo.ipAddress] ?? []
            let foreign = macs.filter { $0 != localMAC.uppercased() }
            if !foreign.isEmpty {
                report.conflicts.append(
                    IPConflict(kind: .selfConflict, ip: networkInfo.ipAddress, macs: foreign.sorted())
                )
            }
        }

        report.conflicts.sort { lhs, rhs in
            if lhs.isCritical != rhs.isCritical { return lhs.isCritical }
            return lhs.ip < rhs.ip
        }

        let criticalCount = report.conflicts.filter { $0.isCritical }.count
        let infoCount = report.conflicts.count - criticalCount
        if report.arpEntries == 0 {
            report.diagnostic = "ARP 表为空：可能未连 Wi-Fi、未允许本地网络权限，或当前环境不允许读取邻居表（非越狱设备常见）。"
        } else if report.conflicts.isEmpty {
            report.diagnostic = "已采样 \(report.arpEntries) 条 ARP 记录，未发现明显冲突。"
        } else {
            report.diagnostic = "发现 \(criticalCount) 项高危冲突、\(infoCount) 项提示。"
        }
        return report
    }

    private static func hostsToScan(for info: NetworkInfo) -> [String] {
        let parts = info.ipAddress.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return [] }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        return (1...254)
            .map { "\(prefix).\($0)" }
            .filter { $0 != info.ipAddress && $0 != info.networkAddress && $0 != info.broadcastAddress }
    }
}
