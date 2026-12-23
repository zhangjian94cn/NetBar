import Darwin
import Foundation
import os

@main
struct PostVPNService {
    static let installed = "/Library/PrivilegedHelperTools/com.zjah.NetBarMiniPostVPN"
    static let log = Logger(subsystem: "com.zjah.NetBarMiniPostVPN", category: "recovery")

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--check"] {
            let interfaces = Facts.managedTunnels().flatMap { Facts.network(managed: $0) }
            let snapshot = Facts.guardian()
            let sharing = snapshot?.state == "ready" && snapshot?.usable(at: Date()) == true
            let history = Facts.history() != nil
            let on = Facts.forwarding() == true
            print("guardian=\(sharing) forwarding=\(on) historyReadable=\(history) knownNetwork=\(interfaces != nil)")
            exit(sharing && history && on && interfaces != nil ? 0 : 1)
        }
        if args.count == 2, args[0] == "--inspect-exit", let when = ISO8601DateFormatter().date(from: args[1]) {
            // Historical, read-only validation. No entry to the recovery loop or write path.
            let matched = Facts.exitEvidence(through: when) != nil
            print("exitAndKernelDetach=\(matched)")
            exit(matched ? 0 : 1)
        }
        guard args == ["--watch"], getuid() == 0, getppid() == 1,
              Bundle.main.executablePath == installed else { exit(64) }
        var policy = Recovery()
        var last: Recovery.Outcome?
        var verifying = false
        log.notice("Started; waiting for healthy sharing baseline")
        while true {
            autoreleasepool {
                let now = Date()
                let forwarding = Facts.forwarding()
                let guardian = Facts.guardian()
                let healthy = guardian?.usable(at: now) == true &&
                    (forwarding != true || guardian?.state == "ready")
                let environment = Facts.managedTunnels().flatMap { Facts.network(managed: $0) }
                if verifying, forwarding == true, healthy, guardian?.state == "ready" {
                    log.notice("Guardian confirmed sharing ready after restore")
                    verifying = false
                }
                let sample = Recovery.Sample(wall: now, uptime: ProcessInfo.processInfo.systemUptime,
                    forwarding: forwarding, healthy: healthy,
                    confirmedLoss: guardian?.usable(at: now, final: true) == true, environment: environment)
                let outcome = policy.sample(sample, confirmExit: { Facts.exitEvidence() },
                    stillOffline: Facts.offline, preflight: Facts.preflight, restore: restoreOnce)
                if outcome != last {
                    log.notice("Post-VPN state=\(outcome.rawValue, privacy: .public)")
                    last = outcome
                }
                if outcome == .attempted { verifying = true }
                if outcome == .failed || forwarding == false && outcome != .waiting && outcome != .attempted {
                    verifying = false
                }
            }
            Thread.sleep(forTimeInterval: 10)
        }
    }

    private static func restoreOnce() -> Bool {
        guard Facts.forwarding() == false else { return false }
        var enabled: Int32 = 1
        guard sysctlbyname(Facts.key, nil, nil, &enabled, MemoryLayout<Int32>.size) == 0 else { return false }
        return Facts.forwarding() == true
    }
}
