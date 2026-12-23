import Foundation
import XCTest
@testable import NetBarMiniPostVPN

final class MiniPostVPNTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000)
    private var attempts = 0
    private var state = Recovery()

    @discardableResult private func step(
        _ t: Int, on: Bool? = false, healthy: Bool = true, network: Set<String>? = ["en0", "utun1"],
        loggedOut: Bool = true, offline: Bool = true, confirmed: Bool = true, preflight: Bool = true,
        restoreOK: Bool = true, wallOffset: Double = 0, exitOffset: Double = -1
    ) -> Recovery.Outcome {
        let sample = Recovery.Sample(wall: start.addingTimeInterval(Double(t) + wallOffset), uptime: Double(t),
                                     forwarding: on, healthy: healthy, confirmedLoss: confirmed, environment: network)
        let event = Recovery.Evidence(logout: start.addingTimeInterval(exitOffset), detached: "utun7")
        return state.sample(sample, confirmExit: { loggedOut ? event : nil },
            stillOffline: { _ in offline }, preflight: { _, _ in preflight },
            restore: { self.attempts += 1; return restoreOK })
    }

    func testOneAttemptOnlyAfterStableExitAndGuardianGrace() {
        step(-10, on: true)
        for t in stride(from: 0, through: 80, by: 10) { XCTAssertEqual(step(t), .waiting) }
        XCTAssertEqual(step(90, confirmed: false), .waiting)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(step(100), .attempted)
        for t in stride(from: 110, through: 600, by: 10) { step(t) }
        XCTAssertEqual(attempts, 1)
    }

    func testFailedWriteAndRestartCannotRetryOrReuseExit() {
        step(-10, on: true)
        for t in stride(from: 0, through: 80, by: 10) { step(t) }
        XCTAssertEqual(step(90, restoreOK: false), .failed)
        for t in stride(from: 100, through: 220, by: 10) { step(t) }
        state = Recovery()
        for t in stride(from: 0, through: 110, by: 10) { step(t) }
        step(115, on: true)
        for t in stride(from: 120, through: 240, by: 10) { step(t) }
        XCTAssertEqual(attempts, 1)
    }

    func testUserDisabledSharingTransientFailuresAndReconnectionAllStopWrites() {
        for cause in 0...12 {
            state = Recovery()
            if cause != 0 { step(-10, on: true) }
            for t in stride(from: 0, through: 160, by: 10) {
                if t == 0 && cause == 1 { step(t, loggedOut: false); continue }
                if t == 0 && cause == 2 { step(t, exitOffset: -25); continue }
                if t == 0 && cause == 3 { step(t, exitOffset: 1); continue }
                if (30...60).contains(t) && cause == 4 { continue }
                if t == 40 {
                    switch cause {
                    case 5: step(t, on: nil); continue
                    case 6: step(t, network: nil); continue
                    case 7: step(t, network: ["en0", "utun1", "utun7"]); continue
                    case 8: step(t, offline: false); continue
                    case 9: step(t, healthy: false); continue
                    case 10: step(t, on: true); continue
                    case 11: step(t, wallOffset: 100); continue
                    default: break
                    }
                }
                step(t, preflight: cause != 12)
            }
            XCTAssertEqual(attempts, 0, "cause \(cause)")
        }
    }

    private func event(_ n: Int, _ name: String, _ status: String, _ tunnel: String) -> String {
        #"{"time":"2026-12-23 11:20:3\#(n).000","content":{"path":"/v1/service/events","data":{"events":[{"event":"\#(name)","data":{"status":"\#(status)","data":{"tunnelStatus":"\#(tunnel)"}}}]}}}"#
    }

    func testLogoutRequiresPreparationOnlineAndExplicitExitAndRejectsNewActivity() {
        let opening = event(0, "enterOnlineRun", "online", "tunnelPreparing")
        let online = event(1, "status", "online", "tunnelAvailable")
        let logout = event(2, "enterInitial", "logout", "tunnelUnavailable")
        let trace = [opening,online,logout].joined(separator: "\n")
        XCTAssertNotNil(VPNHistory.session(in: trace))
        XCTAssertNil(VPNHistory.session(in: online + "\n" + logout))
        XCTAssertNil(VPNHistory.session(in: opening + "\n" + logout))
        XCTAssertNil(VPNHistory.session(in: opening + "\n" + online))
        XCTAssertNil(VPNHistory.session(in: trace + "\n" + event(3, "login", "online", "tunnelPreparing")))
        XCTAssertNil(VPNHistory.session(in: trace + "\n" + event(3, "status", "unknown", "tunnelUnavailable")))
        XCTAssertNil(VPNHistory.session(in: trace + "\n{\"path\":\"/v1/service/events\""))
        let workspace = #"{"time":"2026-12-23 11:20:34.000","content":{"path":"/v1/service/events","data":{"events":[{"code":0,"data":{"currentProcessWorkspace":0,"resourceReady":true}}]}}}"#
        XCTAssertNotNil(VPNHistory.session(in: trace + "\n" + workspace))
    }

    func testKernelEventsMustBeUniqueAndTimeAligned() throws {
        let stamp = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-23T11:20:30+08:00"))
        let row = #"{"processImagePath":"/kernel","processID":0,"timestamp":"2026-12-23 11:20:31.097450+0800","eventMessage":"utun7 detached"}"#
        XCTAssertEqual(VPNHistory.device(in: row, at: stamp, attaching: false), "utun7")
        XCTAssertNil(VPNHistory.device(in: row, at: stamp, attaching: true))
        XCTAssertNil(VPNHistory.device(in: row + "\n" + row, at: stamp, attaching: false))
        XCTAssertNil(VPNHistory.device(in: row, at: stamp.addingTimeInterval(5), attaching: false))
        XCTAssertNil(VPNHistory.device(in: row.replacingOccurrences(of: "/kernel", with: "/app"), at: stamp, attaching: false))
    }

    func testOnlyFreshForwardingOnlyFailureIsEligible() throws {
        let now = Date()
        let time = ISO8601DateFormatter().string(from: now)
        let row = #"{"state":"sharingManualPending","guardianVersion":2,"observedAt":"\#(time)","lastError":"kernel forwarding is disabled; toggle Internet Sharing off and on in System Settings","carrierActive":true,"addressReady":true,"routeReady":true,"sharingRunning":true,"forwardingEnabled":false,"sharingConfigured":true,"upstreamReachable":true,"managementAddressReady":true,"bridgeUsesDHCP":true,"sharingIntentEnabled":true,"dhcpServerEnabled":true}"#
        let envelope = #"{"protocolVersion":5,"configured":true,"bridgeUsesDHCP":true,"upstreamActive":true,"sharingConfigured":true,"sharingIntentEnabled":true,"dhcpServerEnabled":true,"sharingProcessRunning":true,"forwardingEnabled":false,"evidenceConflict":false,"serviceIPv4":"192.168.3.1","gatewayIPv4":"192.168.3.1","upstreamDevice":"en0","guardian":\#(row)}"#
        func confirmed(_ text: String, delta: Double = 0) throws -> Bool {
            try JSONDecoder().decode(LiveSharing.self, from: Data(text.utf8)).confirmed(at: now.addingTimeInterval(delta))
        }
        XCTAssertTrue(try confirmed(envelope))
        XCTAssertFalse(try confirmed(envelope, delta: 46))
        XCTAssertFalse(try confirmed(envelope, delta: -10))
        for key in ["sharingIntentEnabled", "sharingRunning", "upstreamReachable", "carrierActive",
                    "bridgeUsesDHCP", "dhcpServerEnabled", "routeReady", "sharingProcessRunning", "configured"] {
            XCTAssertFalse(try confirmed(envelope.replacingOccurrences(of: "\"\(key)\":true", with: "\"\(key)\":false")), key)
        }
        for key in ["forwardingEnabled", "evidenceConflict"] {
            XCTAssertFalse(try confirmed(envelope.replacingOccurrences(of: "\"\(key)\":false", with: "\"\(key)\":true")), key)
        }
        XCTAssertFalse(try confirmed(envelope.replacingOccurrences(of: "kernel forwarding", with: "no shared IPv4; kernel forwarding")))
    }
}
