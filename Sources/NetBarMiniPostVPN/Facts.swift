import Darwin
import Foundation
import NetworkExecution

struct SharingFacts: Decodable {
    let state: String
    let guardianVersion: Int
    let observedAt: String
    let lastError: String?
    let carrierActive, addressReady, routeReady, sharingRunning, forwardingEnabled: Bool
    let sharingConfigured, upstreamReachable, managementAddressReady, bridgeUsesDHCP: Bool
    let sharingIntentEnabled, dhcpServerEnabled: Bool

    func usable(at now: Date, final: Bool = false) -> Bool {
        guard guardianVersion == 2, let observed = ISO8601DateFormatter().date(from: observedAt),
              (0...45).contains(now.timeIntervalSince(observed)), carrierActive, addressReady, routeReady,
              sharingRunning, sharingConfigured, upstreamReachable, managementAddressReady,
              bridgeUsesDHCP, sharingIntentEnabled, dhcpServerEnabled else { return false }
        if forwardingEnabled { return !final && state == "ready" }
        // An unreadable address, stopped DHCP, etc. must not be treated as forwarding-only.
        let reason = "kernel forwarding is disabled"
        if state == "sharingRecovering" { return !final && lastError == reason }
        return state == "sharingManualPending" &&
            lastError == reason + "; toggle Internet Sharing off and on in System Settings"
    }
}

struct LiveSharing: Decodable {
    let protocolVersion: Int
    let configured, bridgeUsesDHCP, upstreamActive, sharingConfigured, sharingIntentEnabled: Bool
    let dhcpServerEnabled, sharingProcessRunning, forwardingEnabled, evidenceConflict: Bool
    let serviceIPv4, gatewayIPv4: String?
    let upstreamDevice: String
    let guardian: SharingFacts
    func confirmed(at now: Date) -> Bool {
        protocolVersion == 5 && configured && bridgeUsesDHCP && upstreamActive &&
        sharingConfigured && sharingIntentEnabled && dhcpServerEnabled && sharingProcessRunning &&
        !forwardingEnabled && !evidenceConflict && upstreamDevice == "en0" &&
        serviceIPv4?.isEmpty == false && gatewayIPv4 == serviceIPv4 && guardian.usable(at: now, final: true)
    }
}

enum Facts {
    static let root = "/Library/Application Support/NetBar/"
    static let helper = "/Library/PrivilegedHelperTools/com.zjah.NetBarMiniLinkHelper"
    static let key = "net.inet.ip.forwarding"
    static func output(_ exe: String, _ args: [String], timeout: Double = 3) -> String? {
        let result = BoundedCommand.run(exe, args, timeout: timeout)
        guard result.outcome == .exited, result.exitCode == 0, !result.outputTruncated else { return nil }
        return result.stdout
    }

    static func forwarding() -> Bool? {
        var flag: Int32 = -1
        var size = MemoryLayout.size(ofValue: flag)
        guard sysctlbyname(key, &flag, &size, nil, 0) == 0, size == 4, flag == 0 || flag == 1 else { return nil }
        return flag == 1
    }

    /// No file chosen by a caller. Never follow a symlink, block on a FIFO, or
    /// include user log text in diagnostics. Only complete, bounded reads qualify.
    static func tail(_ path: String, owner: uid_t, limit: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == owner, info.st_nlink == 1, info.st_size > 0 else { return nil }
        let length = min(limit, Int(info.st_size))
        let offset = info.st_size - off_t(length)
        var bytes = Data(count: length)
        guard bytes.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, length, offset) }) == length else { return nil }
        var after = stat()
        guard fstat(fd, &after) == 0, info.st_size == after.st_size,
              info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { return nil }
        if offset > 0 {
            guard let newline = bytes.firstIndex(of: 10) else { return nil }
            return bytes.suffix(from: newline + 1)
        }
        return bytes
    }

    static func history() -> String? {
        struct Profile: Decodable { let miniSSHUser: String }
        guard let bytes = tail(root + "MacMiniLinkProfile.plist", owner: 0, limit: 16384),
              let profile = try? PropertyListDecoder().decode(Profile.self, from: bytes),
              let user = getpwnam(profile.miniSSHUser)?.pointee, user.pw_uid >= 501,
              String(cString: user.pw_dir) == "/Users/" + profile.miniSSHUser,
              let data = tail(String(cString: user.pw_dir) + "/Library/Application Support/aTrust/logs/aTrustHttpServer.log",
                              owner: user.pw_uid, limit: 512 * 1024) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func exitEvidence(through date: Date? = nil) -> Recovery.Evidence? {
        guard let records = history(), let session = VPNHistory.session(in: records, through: date),
              (0...22).contains((date ?? Date()).timeIntervalSince(session.logout)) else { return nil }
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func kernelEvent(at stamp: Date, connecting: Bool) -> String? {
            let predicate = #"process == "kernel" AND eventMessage BEGINSWITH "utun" AND (eventMessage ENDSWITH " detached" OR eventMessage CONTAINS ": attached")"#
            guard let rows = output("/usr/bin/log", ["show", "--style", "ndjson", "--start",
                time.string(from: stamp.addingTimeInterval(-3)), "--end", time.string(from: stamp.addingTimeInterval(3)),
                "--predicate", predicate], timeout: 5) else { return nil }
            return VPNHistory.device(in: rows, at: stamp, attaching: connecting)
        }
        guard let connected = kernelEvent(at: session.preparing, connecting: true),
              let detached = kernelEvent(at: session.logout, connecting: false),
              connected == detached else { return nil }
        return Recovery.Evidence(logout: session.logout, detached: detached)
    }

    static func guardian() -> SharingFacts? {
        guard let bytes = tail(root + "MiniGuardian/status.json", owner: 0, limit: 32768) else { return nil }
        return try? JSONDecoder().decode(SharingFacts.self, from: bytes)
    }

    static func managedTunnels() -> Set<String>? {
        var names = Set<String>()
        for tag in ["wg0", "wg-nkg", "wg-bwg"] {
            guard let data = tail("/private/var/run/wireguard/" + tag + ".name", owner: 0, limit: 32),
                  let name = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  name.wholeMatch(of: #/utun[0-9]+/#) != nil, names.insert(name).inserted else { return nil }
        }
        return names
    }

    // Retain link-local Apple interfaces in the identity set too, so a new
    // tunnel still fails the equality check before it receives an address.
    static func network(managed: Set<String>) -> Set<String>? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }
        var identity = Set<String>(), addressed = Set<String>()
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = ptr.pointee
            let name = String(cString: item.ifa_name)
            if ["ppp", "ipsec", "tun", "tap"].contains(where: name.hasPrefix) { return nil }
            guard name.hasPrefix("utun") || name == "en0" || name == "bridge0" else { continue }
            identity.insert(name)
            guard let address = item.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            let ip = String(cString: buffer)
            if family == AF_INET6 && ip.hasPrefix("fe80:") { continue }
            if name.hasPrefix("utun") {
                guard family == AF_INET, managed.contains(name) else { return nil }
                addressed.insert(name)
            }
            identity.insert(name + "=" + ip)
        }
        guard addressed == managed, identity.contains("en0"), identity.contains("bridge0") else { return nil }
        return identity
    }

    static func offline(_ evidence: Recovery.Evidence) -> Bool {
        guard (0...180).contains(Date().timeIntervalSince(evidence.logout)),
              let listing = output("/usr/sbin/scutil", ["--nc", "list"]),
              listing.contains("Available network connection services"),
              !listing.split(separator: "\n").dropFirst().contains(where: { !$0.contains("(Disconnected)") }),
              let nwi = output("/usr/sbin/scutil", ["--nwi"]),
              nwi.split(separator: "\n").last == "Network interfaces: en0",
              let records = history(), VPNHistory.session(in: records)?.logout == evidence.logout else { return false }
        return true
    }

    static func preflight(_ evidence: Recovery.Evidence, baseline: Set<String>) -> Bool {
        guard let json = output(helper, ["status"], timeout: 5),
              let live = try? JSONDecoder().decode(LiveSharing.self, from: Data(json.utf8)),
              live.confirmed(at: Date()), let address = live.serviceIPv4, baseline.contains("bridge0=" + address),
              let route = output("/sbin/route", ["-n","get","default"]), route.contains("interface: en0\n"),
              offline(evidence), let names = managedTunnels(), network(managed: names) == baseline,
              guardian()?.usable(at: Date(), final: true) == true, forwarding() == false else { return false }
        return true
    }
}
