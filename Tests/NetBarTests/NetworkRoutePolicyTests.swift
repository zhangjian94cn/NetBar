import Foundation
import XCTest
@testable import NetBar
import NetworkExecution

final class NetworkRoutePolicyTests: XCTestCase {
    func testPreferenceDefaultsToMiniAndManualWiFiSelectionPersists() throws {
        let suite = "netbar-policy-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let provider = PolicySnapshotProvider()
        let routeSafety = PolicyRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: defaults
        )

        XCTAssertEqual(controller.routePreference, .miniPreferred)
        controller.switchMode(to: .localWiFi)
        XCTAssertEqual(controller.routePreference, .localWiFi)

        let reloaded = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: defaults
        )
        XCTAssertEqual(reloaded.routePreference, .localWiFi)
        defaults.removePersistentDomain(forName: suite)
    }

    func testMiniPreferredIsDefaultAndStabilityRequiresThirtySeconds() {
        let start = Date(timeIntervalSince1970: 1_000)
        var state = NetworkRoutePolicyState(preference: .miniPreferred)

        state.recordHealthy(at: start)

        XCTAssertEqual(state.stableDuration(at: start.addingTimeInterval(29)), 29)
        XCTAssertEqual(state.stableDuration(at: start.addingTimeInterval(30)), 30)
        state.recordFailure()
        XCTAssertEqual(state.stableDuration(at: start.addingTimeInterval(31)), 0)
        XCTAssertEqual(state.consecutiveFailures, 1)
    }

    func testTwoFailedAutomaticReturnsWithinTenMinutesOpenCircuitForTenMinutes() {
        let start = Date(timeIntervalSince1970: 2_000)
        var state = NetworkRoutePolicyState(preference: .miniPreferred)

        state.recordAutomaticFallback(at: start)
        XCTAssertTrue(state.automaticFallbacks.isEmpty, "首次降级前没有自动切回，不应计入抖动")
        state.recordAutomaticReturn(at: start.addingTimeInterval(60))
        state.recordAutomaticFallback(at: start.addingTimeInterval(120))
        XCTAssertNil(state.circuitBreakerUntil)
        state.recordAutomaticReturn(at: start.addingTimeInterval(240))
        state.recordAutomaticFallback(at: start.addingTimeInterval(300))

        XCTAssertEqual(state.circuitBreakerUntil, start.addingTimeInterval(900))
        state.clearExpiredCircuitBreaker(at: start.addingTimeInterval(899))
        XCTAssertNotNil(state.circuitBreakerUntil)
        state.clearExpiredCircuitBreaker(at: start.addingTimeInterval(900))
        XCTAssertNil(state.circuitBreakerUntil)
    }

    func testFailedAutomaticReturnRequiresRequalificationAndSecondFailureOpensCircuit() {
        let start = Date(timeIntervalSince1970: 2_500)
        var state = NetworkRoutePolicyState(preference: .miniPreferred)

        state.recordHealthy(at: start)
        XCTAssertEqual(state.stableDuration(at: start.addingTimeInterval(30)), 30)

        state.recordFailedAutomaticReturn(at: start.addingTimeInterval(30))
        XCTAssertEqual(state.stableDuration(at: start.addingTimeInterval(31)), 0)
        XCTAssertEqual(state.automaticFallbacks, [start.addingTimeInterval(30)])
        XCTAssertNil(state.circuitBreakerUntil)

        state.recordFailedAutomaticReturn(at: start.addingTimeInterval(90))
        XCTAssertEqual(state.circuitBreakerUntil, start.addingTimeInterval(690))
        XCTAssertEqual(state.phase, .routeFlapping)
    }

    func testControllerFallsBackImmediatelyForDefinitiveCarrierLoss() throws {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let defaults = isolatedDefaults()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: defaults,
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { routeSafety.appliedModes == [.localWiFi] })
    }

    func testDefinitiveMiniFailureCommitsRouteEligibleWiFiEvenWhenDNSOrOverlayIsDegraded() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let degraded = ConnectivityProbeResult(
            interfaceName: "en0",
            carrierActive: true,
            ipv4Address: "192.168.0.2",
            gateway: "192.168.0.1",
            directHTTPSReachable: false,
            clashControllerReachable: true,
            clashHTTPSReachable: false,
            systemHTTPSReachable: false,
            physicalDefaultInterface: "en0",
            dnsPath: DNSPathFacts(
                serviceName: "Wi-Fi",
                interfaceName: "en0",
                configurationSource: .manual,
                dependency: .miniDependent,
                resolverCount: 1,
                systemResolutionReady: false,
                generation: 1,
                observedAt: Date()
            )
        )
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { _ in degraded },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
        XCTAssertEqual(routeSafety.appliedModes, [.localWiFi])
        XCTAssertEqual(routeSafety.rollbackCount, 0, "不得回滚到已经确认失效的 Mini 路径")
        XCTAssertTrue(waitUntil { controller.connectivityProofLevel == .degradedActive })
    }

    func testAuditWiFiFallbackWaitsForDelayedPhysicalRoute() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown, intendedMode: .localWiFi),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let degraded = ConnectivityProbeResult(
            interfaceName: "en0",
            carrierActive: true,
            ipv4Address: "192.168.0.2",
            gateway: "192.168.0.1",
            directHTTPSReachable: false,
            clashControllerReachable: true,
            clashHTTPSReachable: false,
            systemHTTPSReachable: false,
            physicalDefaultInterface: "en0",
            dnsPath: DNSPathFacts(
                serviceName: "Wi-Fi",
                interfaceName: "en0",
                configurationSource: .manual,
                dependency: .miniDependent,
                resolverCount: 1,
                systemResolutionReady: false,
                generation: 1,
                observedAt: Date()
            )
        )
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { _ in degraded },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
        XCTAssertEqual(routeSafety.appliedModes, [.localWiFi])
        XCTAssertEqual(routeSafety.rollbackCount, 0, "不得回滚到已经确认失效的 Mini 路径")
        XCTAssertTrue(waitUntil { controller.connectivityProofLevel == .degradedActive })
    }

#if !APP_STORE
    // 路由切换是 DIRECT_FULL 专有能力（DistributionFlavor.supportsNetworkModeSwitch），
    // App Store Lite 下控制器直接早退，因此该用例只在 direct 构建中成立。
    func testWiFiMiniDependentDNSRepairCommitsOnlyAfterAutomaticDNSAndDataPlaneVerify() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .carrierDown, intendedMode: .localWiFi)
        ])
        let routeSafety = DNSRouteSafetyController()
        let lock = NSLock()
        var calls = 0
        let prober = PolicyConnectivityProber { _ in
            lock.lock()
            calls += 1
            let currentCall = calls
            lock.unlock()
            let repaired = currentCall >= 4
            return ConnectivityProbeResult(
                interfaceName: "en0",
                carrierActive: true,
                ipv4Address: "192.168.0.2",
                gateway: "192.168.0.1",
                directHTTPSReachable: repaired,
                clashControllerReachable: true,
                clashHTTPSReachable: repaired,
                systemHTTPSReachable: repaired,
                physicalDefaultInterface: "en0",
                dnsPath: DNSPathFacts(
                    serviceName: "Wi-Fi",
                    interfaceName: "en0",
                    configurationSource: repaired ? .automatic : .manual,
                    dependency: repaired ? .independent : .miniDependent,
                    resolverCount: 1,
                    systemResolutionReady: repaired,
                    generation: UInt64(currentCall),
                    observedAt: Date()
                ),
                applicationPath: ApplicationPathFacts(
                    systemProxyAwareHTTPSReady: repaired,
                    explicitClashHTTPSReady: repaired,
                    proxyUnawareHTTPSReady: repaired,
                    zcodeDiagnosticReady: repaired,
                    zcodeHTTPStatus: repaired ? 404 : nil
                )
            )
        }
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: prober,
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.dnsPathFacts?.dependency == .miniDependent })
        controller.repairWiFiDNS()

        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
        XCTAssertEqual(routeSafety.repairCount, 1)
        XCTAssertEqual(routeSafety.rollbackCount, 0)
        XCTAssertTrue(waitUntil { controller.connectivityProofLevel == .activeVerified })
    }
#endif

#if !APP_STORE
    // 路由切换是 DIRECT_FULL 专有能力（DistributionFlavor.supportsNetworkModeSwitch），
    // App Store Lite 下控制器直接早退，因此该用例只在 direct 构建中成立。
    func testLegacyMiniDNSCleanupPreservesHealthyManualDNSAndCommitsAfterVerification() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .carrierDown, intendedMode: .localWiFi)
        ])
        let routeSafety = DNSRouteSafetyController()
        let lock = NSLock()
        var calls = 0
        let prober = PolicyConnectivityProber { _ in
            lock.lock(); calls += 1; let current = calls; lock.unlock()
            let cleaned = current >= 2
            return ConnectivityProbeResult(
                interfaceName: "en0",
                carrierActive: true,
                ipv4Address: "192.168.0.2",
                gateway: "192.168.0.1",
                directHTTPSReachable: true,
                clashControllerReachable: true,
                clashHTTPSReachable: true,
                systemHTTPSReachable: true,
                physicalDefaultInterface: "en0",
                dnsPath: DNSPathFacts(
                    serviceName: "Wi-Fi",
                    interfaceName: "en0",
                    configurationSource: .manual,
                    dependency: .independent,
                    resolverCount: cleaned ? 2 : 3,
                    hasLegacyMiniResolver: !cleaned,
                    systemResolutionReady: true,
                    generation: UInt64(current),
                    observedAt: Date()
                ),
                applicationPath: ApplicationPathFacts(
                    systemProxyAwareHTTPSReady: true,
                    explicitClashHTTPSReady: true,
                    proxyUnawareHTTPSReady: true,
                    zcodeDiagnosticReady: true,
                    zcodeHTTPStatus: 404
                )
            )
        }
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: prober,
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.dnsPathFacts?.hasLegacyMiniResolver == true })
        controller.removeLegacyMiniDNS()

        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
        XCTAssertEqual(routeSafety.cleanupCount, 1)
        XCTAssertEqual(routeSafety.rollbackCount, 0)
        XCTAssertTrue(waitUntil { controller.dnsPathFacts?.hasLegacyMiniResolver == false })
    }
#endif

    func testCarrierLossRepairsWiFiServiceOrderAfterMacOSAlreadyChangedDefaultRoute() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(
                interface: "en0",
                gateway: .carrierDown,
                intendedMode: .macMiniGateway
            ),
            policySnapshot(
                interface: "en0",
                gateway: .carrierDown,
                intendedMode: .macMiniGateway
            ),
            policySnapshot(
                interface: "en0",
                gateway: .carrierDown,
                intendedMode: .localWiFi
            )
        ])
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { routeSafety.appliedModes == [.localWiFi] })
    }

    func testControllerUsesBoundedHTTPSConfirmationBeforeFallback() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .boundEgressUnavailable),
            policySnapshot(interface: "bridge0", gateway: .boundEgressUnavailable),
            policySnapshot(interface: "en0", gateway: .boundEgressUnavailable)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: interface == "en0")
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { routeSafety.appliedModes == [.localWiFi] })
    }

    func testActiveMiniEndToEndProofOverridesBlockedDirectBypass() {
        let observedAt = Date()
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .boundEgressUnavailable)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                ConnectivityProbeResult(
                    interfaceName: interface,
                    carrierActive: true,
                    ipv4Address: "192.168.2.2",
                    gateway: "192.168.2.1",
                    directHTTPSReachable: false,
                    clashControllerReachable: true,
                    clashHTTPSReachable: true,
                    systemHTTPSReachable: true,
                    physicalDefaultInterface: "bridge0",
                    dnsPath: DNSPathFacts(
                        serviceName: "Thunderbolt Bridge",
                        interfaceName: "bridge0",
                        configurationSource: .manual,
                        dependency: .overlayOnly,
                        resolverCount: 1,
                        systemResolutionReady: true,
                        generation: 1,
                        observedAt: observedAt
                    ),
                    applicationPath: ApplicationPathFacts(
                        systemProxyAwareHTTPSReady: true,
                        explicitClashHTTPSReady: true,
                        proxyUnawareHTTPSReady: true,
                        zcodeDiagnosticReady: true,
                        zcodeHTTPStatus: 404,
                        generation: 1,
                        observedAt: observedAt
                    )
                )
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { controller.policyMessage == "Mac mini 优先 · 当前出口正常" })
        XCTAssertTrue(routeSafety.appliedModes.isEmpty)
        XCTAssertEqual(controller.connectivityProofLevel, .activeVerified)
    }

    // Spec 003 FR-004：出口失败只做本地回退，不再向 Mini 上报——上报的唯一消费者是已删除的重启路径。
    func testDownstreamFailureStartsOneEpisodeWithoutTouchingTheMini() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .boundEgressUnavailable)
        ])
        let logger = RecordingPolicyEventLogger()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: SequencedWiFiCandidateController(
                names: ["Unavailable"],
                results: [.unavailable, .unavailable]
            ),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: false)
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: logger,
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.failoverPhase == .temporaryWiFi })
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { provider.readCount >= 2 })

        XCTAssertEqual(logger.events.filter { $0 == "wifi_fallback_started" }.count, 1)
        XCTAssertFalse(logger.events.contains("mini_downstream_egress_report"))
    }

    func testInactiveMiniPreflightFailureDoesNotConsultTheRemoteGuardian() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .boundEgressUnavailable)
        ])
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: SequencedWiFiCandidateController(
                names: ["Unavailable"],
                results: [.unavailable]
            ),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: interface == "en0")
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { provider.readCount == 1 })
        XCTAssertEqual(provider.helperReadCount, 0)
    }

    func testHealthyMiniDoesNotRequestASecondHelperReadAfterQualification() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults()
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { provider.readCount == 1 })
        XCTAssertEqual(provider.helperReadCount, 0)
    }

    func testManagedMiniRouteStaysActiveWhenDirectHTTPSIsBlocked() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: true, directReady: false)
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { controller.policyMessage == "Mac mini 优先 · 当前出口正常" })
        XCTAssertTrue(routeSafety.appliedModes.isEmpty)
        XCTAssertEqual(controller.failoverPhase, .miniActive)
    }

    func testMiniPreferredRepairsServiceOrderWhileEffectiveRouteIsAlreadyMini() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .ready, intendedMode: .localWiFi),
            policySnapshot(interface: "bridge0", gateway: .ready, intendedMode: .macMiniGateway)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: true, directReady: false)
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { routeSafety.appliedModes == [.macMiniGateway] })
        XCTAssertTrue(waitUntil { controller.snapshot?.isConsistent == true })
        XCTAssertEqual(controller.snapshot?.effectiveMode, .macMiniGateway)
        XCTAssertEqual(controller.policyMessage, "Mac mini 优先 · 当前出口正常")
        XCTAssertEqual(routeSafety.commitCount, 1)
    }

    func testWiFiFallbackSkipsFailedCandidateAndUsesNextPinnedNetwork() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let wifi = SequencedWiFiCandidateController(
            names: ["Primary", "Backup"],
            results: [.failed("authentication failed"), .connected]
        )
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: wifi,
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { controller.activeCandidateName == "Backup" })
        XCTAssertEqual(wifi.associationAttempts, ["Primary", "Backup"])
        XCTAssertEqual(routeSafety.appliedModes, [.localWiFi])
        XCTAssertEqual(routeSafety.commitCount, 1)
    }

    func testWiFiFallbackClosesMihomoConnectionsOnceThenRevalidates() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let degraded = Self.probe(interface: "en0", ready: false, directReady: true)
        let prober = SequencedConnectivityProber(results: [
            degraded,
            degraded,
            Self.probe(interface: "en0", ready: true)
        ])
        let mihomo = CountingMihomoRecovery()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: prober,
            mihomoRecovery: mihomo,
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { controller.lastClashAction == "物理出口已变化，Mihomo 连接已自动刷新" })
        XCTAssertEqual(mihomo.closeCount, 1)
        XCTAssertEqual(controller.activeCandidateName, "Test WiFi")
    }

    func testManagedWiFiFallbackAcceptsHealthyClashDataPlaneWithoutDirectHTTPS() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let managed = ConnectivityProbeResult(
            interfaceName: "en0",
            carrierActive: true,
            ipv4Address: "192.168.219.173",
            gateway: "192.168.219.194",
            directHTTPSReachable: false,
            clashControllerReachable: true,
            clashHTTPSReachable: true,
            systemHTTPSReachable: true,
            physicalDefaultInterface: "en0"
        )
        let mihomo = CountingMihomoRecovery()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: SequencedConnectivityProber(results: [managed, managed]),
            mihomoRecovery: mihomo,
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { controller.policyMessage == "Wi-Fi 已保网 · 直连受限，Clash/TUN 正常" })
        XCTAssertEqual(mihomo.closeCount, 1)
    }

    func testRedactedCurrentWiFiCanBeUsedWithoutScanningOrAssociation() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "bridge0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let wifi = EmptyWiFiCandidateController()
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: wifi,
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { controller.activeCandidateName == "当前已连接 Wi-Fi" })
        XCTAssertEqual(wifi.associationAttempts, 0)
        XCTAssertEqual(routeSafety.appliedModes, [.localWiFi])
    }

    func testAlreadyHealthyWiFiDoesNotRepeatRouteFallbackOrOpenCircuit() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .carrierDown),
            policySnapshot(interface: "en0", gateway: .carrierDown)
        ])
        let routeSafety = RecordingRouteSafetyController()
        let mihomo = CountingMihomoRecovery()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: mihomo,
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { provider.readCount == 1 })
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { provider.readCount == 2 })

        XCTAssertTrue(routeSafety.appliedModes.isEmpty)
        XCTAssertNotEqual(controller.failoverPhase, .routeFlapping)
        XCTAssertEqual(mihomo.closeCount, 0, "同一物理出口的重复检查不得清理现有连接")
    }

    func testWiFiPreferredPolicyStillRebindsMihomoWhenPhysicalOutletChanges() throws {
        let defaults = isolatedDefaults()
        defaults.set(NetworkRoutePreference.localWiFi.rawValue, forKey: "networkRoutePreference")
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        let mihomo = CountingMihomoRecovery()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: mihomo,
            eventLogger: PolicyEventLogger(),
            userDefaults: defaults,
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { provider.readCount == 1 })
        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { mihomo.closeCount == 1 })
        XCTAssertEqual(controller.lastClashAction, "物理出口已变化，Mihomo 连接已自动刷新")
    }

    func testControllerSwitchesBackOnlyAfterThirtyStableSeconds() throws {
        var currentTime = Date(timeIntervalSince1970: 3_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(31))
        let routeSafety = RecordingRouteSafetyController()
        let mihomo = CountingMihomoRecovery()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: mihomo,
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })
        XCTAssertTrue(routeSafety.appliedModes.isEmpty)

        provider.repeatCurrentSnapshot(times: 5)
        for tick in 1...5 {
            currentTime = currentTime.addingTimeInterval(5)
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 - tick * 5 })
        }
        currentTime = currentTime.addingTimeInterval(6)
        controller.runPolicyCheckNow()

        XCTAssertTrue(
            waitUntil { routeSafety.appliedModes == [.macMiniGateway] },
            "modes=\(routeSafety.appliedModes) reads=\(provider.readCount) message=\(controller.policyMessage ?? "nil")"
        )
        XCTAssertTrue(waitUntil { mihomo.closeCount == 1 })
        XCTAssertEqual(controller.lastClashAction, "物理出口已变化，Mihomo 连接已自动刷新")
        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
    }

    // 审核 R2：两轮软失败确认必须各自取证。共用同一 evidence root 时，第二轮会命中
    // boundDirectEgressReady 缓存下来的 false，"两轮确认"退化成一次采样。
    func testSoftFailureConfirmationRoundsDoNotShareAnEvidenceScope() throws {
        let currentTime = Date(timeIntervalSince1970: 11_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .boundEgressUnavailable)
        ])
        let prober = ScopeRecordingProber()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: prober,
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { prober.scopes(for: "bridge0").count >= 2 })
        let scopes = prober.scopes(for: "bridge0")
        XCTAssertFalse(
            scopes[0] === scopes[1],
            "两轮确认复用了同一 evidence root，第二轮只会读到第一轮缓存的结论"
        )
    }

    // 现场回归：apply() 引发的网络变化会 supersede 掉正在执行切换的那一轮，
    // 于是收敛等待、Clash 读取、数据面探测全被当场取消，切换被判失败并回滚。
    func testTrialSwitchSurvivesBeingSupersededByItsOwnRouteChange() throws {
        var currentTime = Date(timeIntervalSince1970: 10_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(31))
        let routeSafety = SelfCancellingRouteSafetyController()
        routeSafety.contextToCancel = { [weak provider] in provider?.lastLocalReadContext }
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: CancellationAwareProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })
        provider.repeatCurrentSnapshot(times: 5)
        for tick in 1...5 {
            currentTime = currentTime.addingTimeInterval(5)
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 - tick * 5 })
        }
        currentTime = currentTime.addingTimeInterval(6)
        controller.runPolicyCheckNow()

        XCTAssertTrue(
            waitUntil { routeSafety.commitCount == 1 },
            "本轮被自己引发的网络变化取消后，事务仍必须走完并提交：modes=\(routeSafety.appliedModes) message=\(controller.policyMessage ?? "nil")"
        )
        XCTAssertEqual(routeSafety.rollbackCount, 0)
        XCTAssertEqual(routeSafety.appliedModes, [.macMiniGateway])
    }

    // 现场回归：打开 popover 会触发 refresh()，而本地快照按设计不查共享。
    // 直接发布它会把策略轮询的结论抹掉，卡片间断闪成「共享状态未知 / 受限在线」。
    func testRefreshDoesNotEraseTheQualifiedGatewayVerdict() throws {
        let currentTime = Date(timeIntervalSince1970: 9_000)
        let provider = SplitQualificationProvider(
            local: policySnapshot(interface: "bridge0", gateway: .unknown),
            qualified: policySnapshot(interface: "bridge0", gateway: .ready)
        )
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(
            waitUntil { controller.snapshot?.gatewayState == .ready },
            "策略轮询应先发布已资格化的快照"
        )

        let readsBeforeRefresh = provider.localReadCount
        controller.refresh()
        XCTAssertTrue(
            waitUntil { provider.localReadCount > readsBeforeRefresh },
            "refresh 应真的重新读取本地事实"
        )
        XCTAssertTrue(
            waitUntil { controller.snapshot?.gatewayState == .ready },
            "refresh 只带本地事实，不能把共享判定退回未知：gateway=\(String(describing: controller.snapshot?.gatewayState))"
        )
    }

    // 现场回归：一轮资格检查实测约 10 秒，若把连续性写死成 10 秒，
    // 稳定窗口每轮清零，Mini healthy 也永远切不回去。
    func testSlowQualificationRoundsStillAccumulateStability() throws {
        var currentTime = Date(timeIntervalSince1970: 6_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(40))
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })

        // 12 秒一轮，共 3 轮到 36 秒：既满足 30 秒时长，也满足最少采样数。
        // 补足 en0 快照，使试切后的验证读恰好落在 bridge0。
        provider.repeatCurrentSnapshot(times: 2)
        for tick in 1...2 {
            currentTime = currentTime.addingTimeInterval(12)
            controller.runPolicyCheckNow()
            XCTAssertTrue(
                waitUntil { controller.stabilizationRemaining == 30 - tick * 12 },
                "慢轮次不应清零稳定窗口：remaining=\(String(describing: controller.stabilizationRemaining))"
            )
        }
        currentTime = currentTime.addingTimeInterval(12)
        controller.runPolicyCheckNow()

        XCTAssertTrue(
            waitUntil { routeSafety.appliedModes == [.macMiniGateway] },
            "modes=\(routeSafety.appliedModes) message=\(controller.policyMessage ?? "nil")"
        )
        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
    }

    // 现场回归：切换动作本身会让 Clash 控制端口短暂重载，
    // 紧接着的那一次探测必然不 ready；只探一次就等于每次试切都判失败。
    func testTrialSwitchWaitsForTheDataPlaneToConverge() throws {
        var currentTime = Date(timeIntervalSince1970: 8_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(31))
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: SequencedConnectivityProber(results: [
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                // 切换刚落地：控制端口重载中，这一次判定为不可用
                Self.probe(interface: "bridge0", ready: false),
                // 收敛之后
                Self.probe(interface: "bridge0", ready: true)
            ]),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })
        provider.repeatCurrentSnapshot(times: 5)
        for tick in 1...5 {
            currentTime = currentTime.addingTimeInterval(5)
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 - tick * 5 })
        }
        currentTime = currentTime.addingTimeInterval(6)
        controller.runPolicyCheckNow()

        XCTAssertTrue(
            waitUntil { routeSafety.appliedModes == [.macMiniGateway] },
            "收敛窗口内应确认成功并保持 Mini：modes=\(routeSafety.appliedModes) message=\(controller.policyMessage ?? "nil")"
        )
        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
        XCTAssertEqual(routeSafety.rollbackCount, 0, "不能因为切换瞬间的一次探测失败就回滚")
    }

    // 采样真的停过（休眠/卡死）时，两个远隔的样本不能凑成 30 秒。
    func testSamplesFarApartDoNotAddUpToAStableWindow() throws {
        var currentTime = Date(timeIntervalSince1970: 7_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(40))
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })

        provider.repeatCurrentSnapshot(times: 2)
        currentTime = currentTime.addingTimeInterval(40)
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })

        currentTime = currentTime.addingTimeInterval(40)
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })
        XCTAssertEqual(
            routeSafety.appliedModes,
            [],
            "采样中断过就不能算连续稳定：message=\(controller.policyMessage ?? "nil")"
        )
    }

    func testManagedNetworkSwitchesToMiniUsingGuardianAndRoutedDataPlane() {
        var currentTime = Date(timeIntervalSince1970: 3_500)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(31))
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: true, directReady: false)
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })
        XCTAssertTrue(routeSafety.appliedModes.isEmpty)

        provider.repeatCurrentSnapshot(times: 5)
        for tick in 1...5 {
            currentTime = currentTime.addingTimeInterval(5)
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 - tick * 5 })
        }
        currentTime = currentTime.addingTimeInterval(6)
        controller.runPolicyCheckNow()

        XCTAssertTrue(waitUntil { routeSafety.appliedModes == [.macMiniGateway] })
        XCTAssertFalse(routeSafety.appliedModes.contains(.localWiFi))
    }

    func testCircuitBreakerExplainsControllerFailureAndHealthyMiniClearsIt() {
        let currentTime = Date(timeIntervalSince1970: 20_000)
        let defaults = isolatedDefaults()
        defaults.set(currentTime.addingTimeInterval(600), forKey: "networkCircuitBreakerUntil")
        defaults.set("Clash 控制端不可达，且直连验证失败", forKey: "networkLastMiniReturnFailure")
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: defaults,
            now: { currentTime }, sleeper: { _ in }
        )
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.policyMessage?.contains("Clash 控制端不可达") == true })
        XCTAssertTrue(controller.policyMessage?.contains("600 秒后重试") == true)
        XCTAssertFalse(controller.policyMessage?.contains("上游反复抖动") == true)
        XCTAssertEqual(NetworkFailoverPhase.routeFlapping.displayName, "自动切回暂缓")
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.policyMessage == "Mac mini 优先 · 当前出口正常" })
        XCTAssertNil(defaults.string(forKey: "networkLastMiniReturnFailure"))
    }

    func testMiniReturnFailureDistinguishesControllerFromInternetAndCommit() {
        let unavailable = ConnectivityProbeResult(interfaceName: "bridge0", carrierActive: true,
            ipv4Address: "192.168.3.2", gateway: "192.168.3.1", directHTTPSReachable: false,
            clashControllerReachable: false, clashHTTPSReachable: false,
            systemHTTPSReachable: false, physicalDefaultInterface: "bridge0")
        XCTAssertEqual(NetworkModeController.miniReturnFailureReason(applied: true, verifies: true, probe: unavailable),
                       "Clash 控制端不可达，且直连验证失败")
        let internetFailed = ConnectivityProbeResult(interfaceName: "bridge0", carrierActive: true,
            ipv4Address: "192.168.3.2", gateway: "192.168.3.1", directHTTPSReachable: false,
            clashControllerReachable: true, clashHTTPSReachable: false,
            systemHTTPSReachable: false, physicalDefaultInterface: "bridge0")
        XCTAssertEqual(NetworkModeController.miniReturnFailureReason(applied: true, verifies: true, probe: internetFailed),
                       "经 Mac mini 的上网验证失败")
        XCTAssertEqual(NetworkModeController.miniReturnFailureReason(applied: true, verifies: true,
            probe: Self.probe(interface: "bridge0", ready: true)), "路由提交失败")
        XCTAssertEqual(NetworkModeController.miniReturnFailureReason(applied: false, verifies: false, probe: nil),
                       "路由切换未成功")
        XCTAssertEqual(NetworkModeController.miniReturnFailureReason(applied: true, verifies: false, probe: nil),
                       "路由未收敛到 Mac mini")
    }

    func testControllerRestoresWiFiWhenAutomaticSwitchVerificationFails() throws {
        var currentTime = Date(timeIntervalSince1970: 4_000)
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "en0", gateway: .ready),
            policySnapshot(interface: "bridge0", gateway: .boundEgressUnavailable),
            policySnapshot(interface: "bridge0", gateway: .boundEgressUnavailable),
            policySnapshot(interface: "en0", gateway: .boundEgressUnavailable),
            policySnapshot(interface: "en0", gateway: .ready)
        ])
        provider.helperStatus = readyHelperStatus(observedAt: currentTime.addingTimeInterval(31))
        let routeSafety = RecordingRouteSafetyController()
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: SequencedConnectivityProber(results: [
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: true),
                Self.probe(interface: "bridge0", ready: false),
                Self.probe(interface: "en0", ready: true),
                Self.probe(interface: "en0", ready: true)
            ]),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            now: { currentTime },
            sleeper: { _ in }
        )

        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 })
        provider.repeatCurrentSnapshot(times: 5)
        for tick in 1...5 {
            currentTime = currentTime.addingTimeInterval(5)
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { controller.stabilizationRemaining == 30 - tick * 5 })
        }
        currentTime = currentTime.addingTimeInterval(6)
        controller.runPolicyCheckNow()

        XCTAssertTrue(
            waitUntil { routeSafety.appliedModes == [.macMiniGateway, .localWiFi] },
            "modes=\(routeSafety.appliedModes) reads=\(provider.readCount) message=\(controller.policyMessage ?? "nil")"
        )
        XCTAssertTrue(waitUntil { routeSafety.rollbackCount == 1 })
        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })

        currentTime = currentTime.addingTimeInterval(10)
        controller.runPolicyCheckNow()
        // The published state lands on the main queue; assert after it drains,
        // otherwise the stale fallback countdown from the failed return is read.
        XCTAssertTrue(
            waitUntil { controller.stabilizationRemaining == 30 },
            "remaining=\(String(describing: controller.stabilizationRemaining)) message=\(controller.policyMessage ?? "nil") reads=\(provider.readCount)"
        )
        XCTAssertTrue(waitUntil { provider.readCount >= 6 })
        XCTAssertEqual(
            routeSafety.appliedModes,
            [.macMiniGateway, .localWiFi],
            "首次试切失败后必须重新累计 30 秒健康窗口，不能立即再次切换"
        )
    }

    func testHelperV5DecodesRawFactsAndClassifiesSpecificFailure() throws {
        let json = """
        {
          "protocolVersion": 5,
          "configured": true,
          "serviceIPv4": "192.168.3.1",
          "gatewayIPv4": "192.168.3.1",
          "managementIPv4": "10.254.254.1",
          "managementPeerIPv4": "10.254.254.2",
          "bridgeUsesDHCP": true,
          "sharingIntentEnabled": true,
          "hotspotAPConfigured": true,
          "hotspotAPActive": true,
          "hotspotClientObserved": false,
          "upstreamDevice": "en0",
          "upstreamActive": false,
          "sharingConfigured": true,
          "sharingProcessRunning": false,
          "forwardingEnabled": false,
          "guardianObservedAt": "2026-08-27T08:39:00Z",
          "guardianGeneration": 17,
          "evidenceConflict": false,
          "guardian": {
            "state": "carrierDown",
            "observedAt": "2026-08-27T08:39:00Z",
            "generation": 17,
            "lastTransition": "2026-08-25T17:47:11Z",
            "lastCarrierChange": "2026-08-25T17:47:11Z",
            "lastAction": "carrier inactive",
            "lastError": null,
            "carrierActive": false,
            "addressReady": false,
            "routeReady": false,
            "sharingRunning": false,
            "forwardingEnabled": false,
            "sharingConfigured": true,
            "upstreamReachable": false,
            "nextRetryAt": null,
            "managementAddressReady": true,
            "bridgeUsesDHCP": true,
            "sharingIntentEnabled": true,
            "hotspotAPConfigured": true
          }
        }
        """

        let status = try JSONDecoder().decode(MacMiniHelperStatus.self, from: Data(json.utf8))

        XCTAssertEqual(status.protocolVersion, 5)
        XCTAssertEqual(status.gatewayState, .carrierDown)
        XCTAssertEqual(status.hotspotAPActive, true)
        XCTAssertEqual(status.hotspotClientObserved, false)

        let disabledDHCPJSON = json
            .replacingOccurrences(of: "\"upstreamActive\": false", with: "\"upstreamActive\": true")
            .replacingOccurrences(
                of: "\"sharingIntentEnabled\": true,",
                with: "\"sharingIntentEnabled\": true, \"dhcpServerEnabled\": false,"
            )
        let disabledDHCPStatus = try JSONDecoder().decode(
            MacMiniHelperStatus.self,
            from: Data(disabledDHCPJSON.utf8)
        )
        XCTAssertEqual(disabledDHCPStatus.gatewayState, .sharingManualPending)
        XCTAssertEqual(status.guardian?.lastCarrierChange, "2026-08-25T17:47:11Z")
        XCTAssertEqual(status.guardian?.lastAction, "carrier inactive")
    }

    func testRunningSharingProcessWithoutForwardingCannotBeReady() {
        var status = readyHelperStatus()
        status = MacMiniHelperStatus(
            protocolVersion: status.protocolVersion,
            configured: status.configured,
            serviceIPv4: status.serviceIPv4,
            gatewayIPv4: status.gatewayIPv4,
            managementIPv4: status.managementIPv4,
            managementPeerIPv4: status.managementPeerIPv4,
            bridgeUsesDHCP: status.bridgeUsesDHCP,
            sharingIntentEnabled: status.sharingIntentEnabled,
            hotspotAPConfigured: status.hotspotAPConfigured,
            upstreamDevice: status.upstreamDevice,
            upstreamActive: status.upstreamActive,
            sharingConfigured: status.sharingConfigured,
            sharingProcessRunning: true,
            forwardingEnabled: false,
            guardianObservedAt: status.guardianObservedAt,
            guardianGeneration: status.guardianGeneration,
            evidenceConflict: false,
            guardian: nil
        )

        XCTAssertEqual(status.gatewayState, .sharingForwardingUnavailable)
    }

    // MARK: Spec 003 US3 — Guardian 拥有共享阶段判定，MacBook 只否决

    func testFreshGuardianVerdictIsAdoptedWhenLiveFactsAgree() {
        let now = Date()
        // 2026-09-14：Apple 重建的 20 秒里 DHCP 短暂关闭，Guardian 说「恢复中」，MacBook 不能自己抢答需人工。
        let recovering = helperStatus(
            guardianState: .sharingRecovering, sharingProcessRunning: false, dhcpServerEnabled: false, observedAt: now
        )
        XCTAssertEqual(recovering.gatewayState(at: now), .sharingRecovering)

        let stuck = helperStatus(
            guardianState: .sharingManualPending, sharingProcessRunning: false, dhcpServerEnabled: false, observedAt: now
        )
        XCTAssertEqual(stuck.gatewayState(at: now), .sharingManualPending)

        let upstream = helperStatus(guardianState: .upstreamUnreachable, observedAt: now)
        XCTAssertEqual(upstream.gatewayState(at: now), .upstreamUnreachable)

        XCTAssertEqual(helperStatus(guardianState: .ready, observedAt: now).gatewayState(at: now), .ready)
    }

    func testGuardianVerdictThatContradictsLiveFactsIsAConflictNeverReady() {
        let now = Date()
        // Guardian 进程死了、status.json 冻结在 ready；helper 实时看到进程不在。
        let frozenProcess = helperStatus(
            guardianState: .ready, sharingProcessRunning: false, guardianSharingRunning: true, observedAt: now
        )
        XCTAssertEqual(frozenProcess.gatewayState(at: now), .remoteEvidenceConflict)

        let frozenDHCP = helperStatus(
            guardianState: .ready, dhcpServerEnabled: false, guardianDHCP: true, observedAt: now
        )
        XCTAssertEqual(frozenDHCP.gatewayState(at: now), .remoteEvidenceConflict)

        let frozenCarrier = helperStatus(
            guardianState: .carrierDown, upstreamActive: true, guardianCarrier: false, observedAt: now
        )
        XCTAssertEqual(frozenCarrier.gatewayState(at: now), .remoteEvidenceConflict)
    }

    func testStaleOrMissingGuardianNeverYieldsReadyAndRawFactsOnlyExplainFailures() {
        let now = Date()
        let stale = helperStatus(guardianState: .ready, observedAt: now.addingTimeInterval(-120))
        XCTAssertEqual(stale.gatewayState(at: now), .guardianStale)

        let staleDHCPOff = helperStatus(
            guardianState: .ready, dhcpServerEnabled: false, guardianDHCP: false, observedAt: now.addingTimeInterval(-120)
        )
        XCTAssertEqual(staleDHCPOff.gatewayState(at: now), .sharingManualPending)

        let staleNoProcess = helperStatus(
            guardianState: .ready, sharingProcessRunning: false, guardianSharingRunning: false,
            observedAt: now.addingTimeInterval(-120)
        )
        XCTAssertEqual(staleNoProcess.gatewayState(at: now), .sharingRecovering)

        XCTAssertEqual(helperStatus(guardianState: nil, observedAt: now).gatewayState(at: now), .unknown)
    }

    func testGuardianVersionGatesTheUpdateButton() {
        let now = Date()
        XCTAssertTrue(helperStatus(guardianState: .ready, guardianVersion: nil, observedAt: now).guardianNeedsUpdate,
                      "不报版本的就是会重启共享的老 Guardian")
        XCTAssertTrue(helperStatus(guardianState: .ready, guardianVersion: 1, observedAt: now).guardianNeedsUpdate)
        XCTAssertFalse(helperStatus(guardianState: .ready, guardianVersion: 2, observedAt: now).guardianNeedsUpdate)
        XCTAssertFalse(helperStatus(guardianState: nil, observedAt: now).guardianNeedsUpdate)
    }

    // 已经在 Mini 出口时切回门槛不会跑，更新按钮只能靠 refresh 读到的 helper 状态来点亮/熄灭。
    func testRefreshFlagsAnOldGuardianForUpdateEvenWhileMiniIsTheOutlet() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        provider.helperStatus = helperStatus(guardianState: .ready, guardianVersion: 2, observedAt: Date())
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: RecordingRouteSafetyController(),
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                Self.probe(interface: interface, ready: true)
            },
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.refresh()
        XCTAssertTrue(waitUntil { controller.miniGuardianAvailable })

        provider.helperStatus = helperStatus(guardianState: .ready, guardianVersion: nil, observedAt: Date())
        controller.refresh()
        XCTAssertTrue(
            waitUntil { !controller.miniGuardianAvailable },
            "不报版本的 Guardian 还会重启共享，卡片必须重新显示「安装/更新 Mini 自愈组件」"
        )
    }

    private func helperStatus(
        guardianState: MacMiniGatewayState?,
        sharingProcessRunning: Bool = true,
        forwardingEnabled: Bool = true,
        dhcpServerEnabled: Bool? = true,
        upstreamActive: Bool = true,
        guardianSharingRunning: Bool? = nil,
        guardianDHCP: Bool? = nil,
        guardianCarrier: Bool? = nil,
        guardianVersion: Int? = 2,
        observedAt: Date
    ) -> MacMiniHelperStatus {
        let timestamp = ISO8601DateFormatter().string(from: observedAt)
        let guardian = guardianState.map { state in
            MacMiniGuardianStatus(
                state: state,
                observedAt: timestamp,
                generation: 1,
                lastTransition: nil,
                lastCarrierChange: nil,
                lastAction: nil,
                lastError: nil,
                carrierActive: guardianCarrier ?? upstreamActive,
                addressReady: true,
                routeReady: true,
                sharingRunning: guardianSharingRunning ?? sharingProcessRunning,
                forwardingEnabled: forwardingEnabled,
                sharingConfigured: true,
                upstreamReachable: true,
                nextRetryAt: nil,
                managementAddressReady: true,
                bridgeUsesDHCP: true,
                sharingIntentEnabled: true,
                dhcpServerEnabled: guardianDHCP ?? dhcpServerEnabled,
                hotspotAPConfigured: true,
                guardianVersion: guardianVersion
            )
        }
        return MacMiniHelperStatus(
            protocolVersion: 5,
            configured: true,
            serviceIPv4: "192.168.3.1",
            gatewayIPv4: "192.168.3.1",
            managementIPv4: "10.254.254.1",
            managementPeerIPv4: "10.254.254.2",
            bridgeUsesDHCP: true,
            sharingIntentEnabled: true,
            dhcpServerEnabled: dhcpServerEnabled,
            hotspotAPConfigured: true,
            upstreamDevice: "en0",
            upstreamActive: upstreamActive,
            sharingConfigured: true,
            sharingProcessRunning: sharingProcessRunning,
            forwardingEnabled: forwardingEnabled,
            guardianObservedAt: timestamp,
            guardianGeneration: 1,
            evidenceConflict: false,
            guardian: guardian
        )
    }

    func testRouteSafetyHelperHasExactNoArgumentContract() throws {
        let bundle = Bundle.module
        let helper = try XCTUnwrap(bundle.url(
            forResource: "netbar-route-safety-helper",
            withExtension: nil,
            subdirectory: "RouteSafetyHelper"
        ))
        let installer = try XCTUnwrap(bundle.url(
            forResource: "install-netbar-route-safety-helper",
            withExtension: "command",
            subdirectory: "RouteSafetyHelper"
        ))
        let sudoers = try XCTUnwrap(bundle.url(
            forResource: "com.zjah.NetBarRouteSafetyHelper",
            withExtension: "sudoers",
            subdirectory: "RouteSafetyHelper"
        ))

        XCTAssertNotEqual(run("/bin/zsh", [helper.path, "unknown"]).exitCode, 0)
        XCTAssertNotEqual(run("/bin/zsh", [helper.path, "status", "extra"]).exitCode, 0)

        let helperSource = try String(contentsOf: helper)
        let installerSource = try String(contentsOf: installer)
        let sudoersSource = try String(contentsOf: sudoers)
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let controllerSource = try String(contentsOf: repo.appendingPathComponent("Sources/NetBar/Monitors/NetworkModeController.swift"))
        for command in ["status", "prefer-wifi", "prefer-mini", "ensure-management-alias", "remove-legacy-mini-dns", "repair-wifi-dns", "commit", "rollback"] {
            XCTAssertTrue(sudoersSource.contains("com.zjah.NetBarRouteSafetyHelper \(command)"))
        }
        XCTAssertFalse(sudoersSource.contains("com.zjah.NetBarRouteSafetyHelper *"))
        XCTAssertTrue(installerSource.contains("visudo -cf"))
        XCTAssertTrue(installerSource.contains("LEGACY_BACKUP"))
        XCTAssertTrue(installerSource.contains("PENDING_TARGET"))
        XCTAssertTrue(helperSource.contains("-setdnsservers \"$WIFI_SERVICE\" Empty"))
        XCTAssertFalse(helperSource.contains("-setdnsservers \"$MINI_SERVICE\""))
        XCTAssertTrue(helperSource.contains("wifi-dns-backup.sha256"))
        XCTAssertFalse(helperSource.contains("ifconfig utun"))
        XCTAssertTrue(helperSource.contains("for attempt in {1..12}"))
        XCTAssertTrue(helperSource.contains("mode_from_order"))
        XCTAssertTrue(helperSource.contains("(( mini_index > wifi_index ))"))
        XCTAssertTrue(helperSource.contains("(( wifi_index > mini_index ))"))
        XCTAssertTrue(helperSource.contains("\\\"protocolVersion\\\":5"))
        XCTAssertTrue(helperSource.contains("pendingTransaction"))
        XCTAssertEqual(run("/bin/zsh", ["-n", helper.path]).exitCode, 0)
        XCTAssertEqual(
            controllerSource.components(separatedBy: "switchEngine.switchMode").count - 1,
            1,
            "普通出口切换必须使用免密受限 Helper；AppleScript 授权回退只保留给一次性固定链路初始化"
        )
    }

#if !APP_STORE
    // 路由切换是 DIRECT_FULL 专有能力（DistributionFlavor.supportsNetworkModeSwitch），
    // App Store Lite 下控制器直接早退，因此该用例只在 direct 构建中成立。
    func testStartupCommitsPendingRouteTransactionOnlyAfterDataPlaneVerification() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready)
        ])
        let routeSafety = RecordingRouteSafetyController(pendingTarget: "wifi")
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.startPolicyMonitoring()
        defer { controller.stopPolicyMonitoring() }

        XCTAssertTrue(waitUntil { routeSafety.commitCount == 1 })
        XCTAssertEqual(routeSafety.rollbackCount, 0)
    }
#endif

#if !APP_STORE
    // 路由切换是 DIRECT_FULL 专有能力（DistributionFlavor.supportsNetworkModeSwitch），
    // App Store Lite 下控制器直接早退，因此该用例只在 direct 构建中成立。
    func testStartupRollsBackPendingRouteTransactionWhenTargetIsNotVerified() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "bridge0", gateway: .ready)
        ])
        let routeSafety = RecordingRouteSafetyController(pendingTarget: "wifi")
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.startPolicyMonitoring()
        defer { controller.stopPolicyMonitoring() }

        XCTAssertTrue(waitUntil { routeSafety.rollbackCount == 1 })
        XCTAssertEqual(routeSafety.commitCount, 0)
    }
#endif

#if !APP_STORE
    // 路由切换是 DIRECT_FULL 专有能力（DistributionFlavor.supportsNetworkModeSwitch），
    // App Store Lite 下控制器直接早退，因此该用例只在 direct 构建中成立。
    func testStartupRollsBackCorruptedPendingRouteTargetWithoutGuessing() {
        let provider = SequencedPolicyProvider(snapshots: [
            policySnapshot(interface: "en0", gateway: .ready)
        ])
        let routeSafety = RecordingRouteSafetyController(pendingTarget: "corrupted")
        let controller = NetworkModeController(
            provider: provider,
            routeSafetyController: routeSafety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(),
            eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(),
            sleeper: { _ in }
        )

        controller.startPolicyMonitoring()
        defer { controller.stopPolicyMonitoring() }

        XCTAssertTrue(waitUntil { routeSafety.rollbackCount == 1 })
        XCTAssertEqual(routeSafety.commitCount, 0)
    }
#endif

    private func run(_ executable: String, _ arguments: [String]) -> NetworkModeCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return .init(exitCode: process.terminationStatus, standardOutput: "", standardError: "")
        } catch {
            return .init(exitCode: -1, standardOutput: "", standardError: error.localizedDescription)
        }
    }



    private func policySnapshot(
        interface: String,
        gateway: MacMiniGatewayState,
        intendedMode: NetworkRouteMode? = nil
    ) -> NetworkModeSnapshot {
        let wifi = NetworkServiceEntry(
            name: "Wi-Fi",
            hardwarePort: "Wi-Fi",
            device: "en0",
            isDisabled: false
        )
        let thunderbolt = NetworkServiceEntry(
            name: "Thunderbolt Bridge",
            hardwarePort: "Thunderbolt Bridge",
            device: "bridge0",
            isDisabled: false
        )
        let intended = intendedMode ?? (interface == "bridge0" ? .macMiniGateway : .localWiFi)
        return NetworkModeSnapshot(
            services: intended == .macMiniGateway ? [thunderbolt, wifi] : [wifi, thunderbolt],
            wifiServiceName: "Wi-Fi",
            wifiDevice: "en0",
            thunderboltServiceName: "Thunderbolt Bridge",
            thunderboltDevice: "bridge0",
            bridgeIPv4: "192.168.2.2",
            miniGateway: "192.168.2.1",
            physicalDefaultInterface: interface,
            linkState: .connected,
            gatewayState: gateway
        )
    }

    private func readyHelperStatus(observedAt: Date = Date()) -> MacMiniHelperStatus {
        let timestamp = ISO8601DateFormatter().string(from: observedAt)
        return MacMiniHelperStatus(
            protocolVersion: 5,
            configured: true,
            serviceIPv4: "192.168.3.1",
            gatewayIPv4: "192.168.3.1",
            managementIPv4: "10.254.254.1",
            managementPeerIPv4: "10.254.254.2",
            bridgeUsesDHCP: true,
            sharingIntentEnabled: true,
            hotspotAPConfigured: true,
            upstreamDevice: "en0",
            upstreamActive: true,
            sharingConfigured: true,
            sharingProcessRunning: true,
            forwardingEnabled: true,
            guardianObservedAt: timestamp,
            guardianGeneration: 1,
            evidenceConflict: false,
            guardian: MacMiniGuardianStatus(
                state: .ready,
                observedAt: timestamp,
                generation: 1,
                lastTransition: nil,
                lastCarrierChange: nil,
                lastAction: nil,
                lastError: nil,
                carrierActive: true,
                addressReady: true,
                routeReady: true,
                sharingRunning: true,
                forwardingEnabled: true,
                sharingConfigured: true,
                upstreamReachable: true,
                nextRetryAt: nil,
                managementAddressReady: true,
                bridgeUsesDHCP: true,
                sharingIntentEnabled: true,
                hotspotAPConfigured: true
            )
        )
    }

    fileprivate static func probe(
        interface: String,
        ready: Bool,
        directReady: Bool? = nil
    ) -> ConnectivityProbeResult {
        makeProbeResult(interface: interface, ready: ready, directReady: directReady)
    }
}

private final class PolicyWiFiCandidateController: WiFiCandidateControlling {
    func snapshot(pinnedSSIDs: [String]) -> WiFiCandidateSnapshot {
        let candidate = NetworkAccessCandidate(
            id: WiFiCandidateSelector.candidateID(for: "Test WiFi"),
            kind: .wifi,
            displayName: "Test WiFi",
            interfaceName: "en0",
            state: .internetReady,
            signalStrength: -45,
            isPinned: true,
            isCurrent: true
        )
        return .init(
            candidates: [candidate],
            currentSSID: "Test WiFi",
            savedSSIDs: ["Test WiFi"],
            visibleSSIDs: ["Test WiFi"],
            locationAccess: .allowed
        )
    }

    func associate(ssid: String) -> WiFiAssociationResult { .connected }
    func requestLocationAccess() {}
    func startMonitoring(onChange: @escaping () -> Void) {}
    func stopMonitoring() {}
}

private final class SequencedWiFiCandidateController: WiFiCandidateControlling {
    private let names: [String]
    private var results: [WiFiAssociationResult]
    private(set) var associationAttempts: [String] = []

    init(names: [String], results: [WiFiAssociationResult]) {
        self.names = names
        self.results = results
    }

    func snapshot(pinnedSSIDs: [String]) -> WiFiCandidateSnapshot {
        let candidates = names.map {
            NetworkAccessCandidate(
                id: WiFiCandidateSelector.candidateID(for: $0),
                kind: .wifi,
                displayName: $0,
                interfaceName: "en0",
                state: .localOnly,
                signalStrength: -55,
                isPinned: true,
                isCurrent: false
            )
        }
        return .init(
            candidates: candidates,
            currentSSID: nil,
            savedSSIDs: Set(names),
            visibleSSIDs: Set(names),
            locationAccess: .allowed
        )
    }

    func associate(ssid: String) -> WiFiAssociationResult {
        associationAttempts.append(ssid)
        return results.isEmpty ? .unavailable : results.removeFirst()
    }
    func requestLocationAccess() {}
    func startMonitoring(onChange: @escaping () -> Void) {}
    func stopMonitoring() {}
}

private final class EmptyWiFiCandidateController: WiFiCandidateControlling {
    private(set) var associationAttempts = 0

    func snapshot(pinnedSSIDs: [String]) -> WiFiCandidateSnapshot {
        .init(
            candidates: [],
            currentSSID: nil,
            savedSSIDs: [],
            visibleSSIDs: [],
            locationAccess: .notDetermined
        )
    }

    func associate(ssid: String) -> WiFiAssociationResult {
        associationAttempts += 1
        return .failed("must not associate a redacted SSID")
    }
    func requestLocationAccess() {}
    func startMonitoring(onChange: @escaping () -> Void) {}
    func stopMonitoring() {}
}

private final class PolicyConnectivityProber: ConnectivityProbing {
    private let result: (String) -> ConnectivityProbeResult

    init(result: @escaping (String) -> ConnectivityProbeResult = {
        NetworkRoutePolicyTests.probe(interface: $0, ready: true)
    }) {
        self.result = result
    }

    func probe(interfaceName: String) -> ConnectivityProbeResult { result(interfaceName) }
}

private final class SequencedConnectivityProber: ConnectivityProbing {
    private let lock = NSLock()
    private var results: [ConnectivityProbeResult]

    init(results: [ConnectivityProbeResult]) { self.results = results }

    func probe(interfaceName: String) -> ConnectivityProbeResult {
        lock.lock()
        defer { lock.unlock() }
        if results.count > 1 { return results.removeFirst() }
        return results.first ?? NetworkRoutePolicyTests.probe(interface: interfaceName, ready: false)
    }
}

private final class PolicyMihomoRecovery: MihomoRouteRecovering {
    func isControllerAvailable() -> Bool { true }
    func probeHTTPS() -> Bool { true }
    func closeAllConnections() -> Bool { true }
}

private final class CountingMihomoRecovery: MihomoRouteRecovering {
    private(set) var closeCount = 0
    func isControllerAvailable() -> Bool { true }
    func probeHTTPS() -> Bool { false }
    func closeAllConnections() -> Bool {
        closeCount += 1
        return true
    }
}

private final class PolicyEventLogger: NetworkEventLogging {
    func record(event: String, detail: String, candidateSSID: String?) {}
}

private final class RecordingPolicyEventLogger: NetworkEventLogging {
    private let lock = NSLock()
    private var recorded: [String] = []
    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    func record(event: String, detail: String, candidateSSID: String?) {
        lock.lock()
        recorded.append(event)
        lock.unlock()
    }
}

private final class PolicySnapshotProvider: NetworkModeSystemProviding {
    func readSnapshot() throws -> NetworkModeSnapshot {
        NetworkModeSnapshot(
            services: [
                .init(name: "Wi-Fi", hardwarePort: "Wi-Fi", device: "en0", isDisabled: false),
                .init(name: "Thunderbolt Bridge", hardwarePort: "Thunderbolt Bridge", device: "bridge0", isDisabled: false)
            ],
            wifiServiceName: "Wi-Fi",
            wifiDevice: "en0",
            thunderboltServiceName: "Thunderbolt Bridge",
            thunderboltDevice: "bridge0",
            bridgeIPv4: "192.168.2.2",
            miniGateway: "192.168.2.1",
            physicalDefaultInterface: "en0",
            linkState: .connected,
            gatewayState: .ready
        )
    }

    func setServiceOrder(_ serviceNames: [String]) -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }
}

private final class PolicyRouteSafetyController: RouteSafetyControlling {
    func status() -> RouteSafetyHelperStatus? { nil }
    func apply(_ mode: NetworkRouteMode) -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func repairWiFiDNS() -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func commit() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
    func rollback() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
    func openInstaller() -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }
}

/// 记录每次探测所处的 evidence root，用来验证"两轮确认"确实各自取证。
private final class ScopeRecordingProber: ConnectivityProbing {
    private let lock = NSLock()
    // 必须持有 context 本身：一旦释放，下一个 context 可能落在同一地址，
    // 用 ObjectIdentifier 比较会误判成"同一个 scope"。
    private var recorded: [(String, ProbeContext)] = []

    func scopes(for interfaceName: String) -> [ProbeContext] {
        lock.lock(); defer { lock.unlock() }
        return recorded.filter { $0.0 == interfaceName }.map(\.1)
    }

    func probe(interfaceName: String) -> ConnectivityProbeResult {
        if let root = ProbeContext.current?.root {
            lock.lock(); recorded.append((interfaceName, root)); lock.unlock()
        }
        return NetworkRoutePolicyTests.probe(interface: interfaceName, ready: false)
    }
    func probeLocal(interfaceName: String) -> ConnectivityProbeResult {
        NetworkRoutePolicyTests.probe(interface: interfaceName, ready: true)
    }
}

/// apply() 触发的网络变化会让上层 supersede 掉当前轮次，这里直接模拟那次取消。
private final class SelfCancellingRouteSafetyController: RouteSafetyControlling {
    private let lock = NSLock()
    private var modes: [NetworkRouteMode] = []
    private var commits = 0
    private var rollbacks = 0
    var contextToCancel: (() -> ProbeContext?)?

    var appliedModes: [NetworkRouteMode] { lock.lock(); defer { lock.unlock() }; return modes }
    var commitCount: Int { lock.lock(); defer { lock.unlock() }; return commits }
    var rollbackCount: Int { lock.lock(); defer { lock.unlock() }; return rollbacks }

    func status() -> RouteSafetyHelperStatus? {
        .init(
            protocolVersion: 5,
            mode: "wifi",
            wifiService: "Wi-Fi",
            wifiDevice: "en0",
            miniService: "Thunderbolt Bridge",
            pendingTransaction: false,
            pendingKind: nil,
            pendingTarget: "",
            wifiDNSMode: "automatic",
            wifiDNSMiniDependent: false,
            managementAddressReady: true,
            bridgeUsesDHCP: true
        )
    }
    func apply(_ mode: NetworkRouteMode) -> NetworkModeCommandResult {
        lock.lock(); modes.append(mode); lock.unlock()
        contextToCancel?()?.cancel()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func ensureManagementAlias() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
    func removeLegacyMiniDNS() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
    func repairWiFiDNS() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
    func commit() -> NetworkModeCommandResult {
        lock.lock(); commits += 1; lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func rollback() -> NetworkModeCommandResult {
        lock.lock(); rollbacks += 1; lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func openInstaller() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
}

private final class SplitQualificationProvider: NetworkModeSystemProviding {
    private let local: NetworkModeSnapshot
    private let qualified: NetworkModeSnapshot
    var helperStatus: MacMiniHelperStatus?

    init(local: NetworkModeSnapshot, qualified: NetworkModeSnapshot) {
        self.local = local
        self.qualified = qualified
    }

    private let lock = NSLock()
    private(set) var localReadCount = 0
    func readLocalSnapshot() throws -> NetworkModeSnapshot {
        lock.lock(); localReadCount += 1; lock.unlock()
        return local
    }
    func qualifySnapshot(_ local: NetworkModeSnapshot) throws -> NetworkModeSnapshot { qualified }
    func readSnapshot() throws -> NetworkModeSnapshot { qualified }
    func setServiceOrder(_ serviceNames: [String]) -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func readMacMiniHelperStatus() -> MacMiniHelperStatus? { helperStatus }
}

private final class SequencedPolicyProvider: NetworkModeSystemProviding {
    private let lock = NSLock()
    private var snapshots: [NetworkModeSnapshot]
    var helperStatus: MacMiniHelperStatus?
    private(set) var readCount = 0
    private(set) var helperReadCount = 0

    init(snapshots: [NetworkModeSnapshot]) {
        self.snapshots = snapshots
    }

    func repeatCurrentSnapshot(times: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let current = snapshots.first else { return }
        snapshots.insert(contentsOf: Array(repeating: current, count: times), at: 0)
    }

    private(set) var lastLocalReadContext: ProbeContext?

    func readLocalSnapshot() throws -> NetworkModeSnapshot {
        lock.lock(); lastLocalReadContext = ProbeContext.current; lock.unlock()
        return try readSnapshot()
    }

    func readSnapshot() throws -> NetworkModeSnapshot {
        lock.lock()
        defer { lock.unlock() }
        readCount += 1
        guard !snapshots.isEmpty else { throw NetworkModeSystemError.commandFailed("no snapshot") }
        return snapshots.count == 1 ? snapshots[0] : snapshots.removeFirst()
    }

    func setServiceOrder(_ serviceNames: [String]) -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }

    func readMacMiniHelperStatus() -> MacMiniHelperStatus? {
        lock.lock()
        helperReadCount += 1
        lock.unlock()
        return helperStatus
    }
}

private final class RecordingRouteSafetyController: RouteSafetyControlling {
    private let lock = NSLock()
    private var modes: [NetworkRouteMode] = []
    var appliedModes: [NetworkRouteMode] {
        lock.lock()
        defer { lock.unlock() }
        return modes
    }
    private var commits = 0
    private var rollbacks = 0
    private let pendingTarget: String?
    var failure: RouteSafetyHealth?
    var rollbackFails = false
    func inspect() -> RouteSafetyInspection {
        if let failure { return RouteSafetyInspection(nil, failure: failure) }
        return RouteSafetyInspection(status())
    }

    init(pendingTarget: String? = nil) {
        self.pendingTarget = pendingTarget
    }
    var commitCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return commits
    }
    var rollbackCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rollbacks
    }

    func status() -> RouteSafetyHelperStatus? {
        .init(
            protocolVersion: 5,
            mode: "wifi",
            wifiService: "Wi-Fi",
            wifiDevice: "en0",
            miniService: "Thunderbolt Bridge",
            pendingTransaction: pendingTarget != nil,
            pendingKind: pendingTarget == nil ? nil : "route",
            pendingTarget: pendingTarget ?? "",
            wifiDNSMode: "automatic",
            wifiDNSMiniDependent: false,
            managementAddressReady: true,
            bridgeUsesDHCP: true
        )
    }

    func apply(_ mode: NetworkRouteMode) -> NetworkModeCommandResult {
        lock.lock()
        modes.append(mode)
        lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }

    func repairWiFiDNS() -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }

    func commit() -> NetworkModeCommandResult {
        lock.lock()
        commits += 1
        lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func rollback() -> NetworkModeCommandResult {
        lock.lock()
        rollbacks += 1
        lock.unlock()
        return .init(exitCode: rollbackFails ? 1 : 0, standardOutput: "", standardError: "")
    }

    func openInstaller() -> NetworkModeCommandResult {
        .init(exitCode: 0, standardOutput: "", standardError: "")
    }
}

private final class DNSRouteSafetyController: RouteSafetyControlling {
    private let lock = NSLock()
    private var repairs = 0
    private var commits = 0
    private var rollbacks = 0
    private var cleanups = 0

    var repairCount: Int { locked { repairs } }
    var commitCount: Int { locked { commits } }
    var rollbackCount: Int { locked { rollbacks } }
    var cleanupCount: Int { locked { cleanups } }

    func status() -> RouteSafetyHelperStatus? {
        .init(
            protocolVersion: 5,
            mode: "wifi",
            wifiService: "Wi-Fi",
            wifiDevice: "en0",
            miniService: "Thunderbolt Bridge",
            pendingTransaction: false,
            pendingKind: nil,
            pendingTarget: "",
            wifiDNSMode: "manual",
            wifiDNSMiniDependent: true,
            wifiDNSLegacyMiniResolverPresent: true,
            managementAddressReady: true,
            bridgeUsesDHCP: true
        )
    }

    func apply(_ mode: NetworkRouteMode) -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }
    func repairWiFiDNS() -> NetworkModeCommandResult {
        lock.lock(); repairs += 1; lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func removeLegacyMiniDNS() -> NetworkModeCommandResult {
        lock.lock(); cleanups += 1; lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func commit() -> NetworkModeCommandResult {
        lock.lock(); commits += 1; lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func rollback() -> NetworkModeCommandResult {
        lock.lock(); rollbacks += 1; lock.unlock()
        return .init(exitCode: 0, standardOutput: "", standardError: "")
    }
    func openInstaller() -> NetworkModeCommandResult { .init(exitCode: 0, standardOutput: "", standardError: "") }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

#if !APP_STORE
extension NetworkRoutePolicyTests {
    func testConfirmedForwardingLossRescuesBothGuardianStages() {
        let now = Date()
        for stage in [MacMiniGatewayState.sharingRecovering, .sharingManualPending] {
            var down = policySnapshot(interface: "bridge0", gateway: stage)
            down.miniEvidence = helperStatus(guardianState: stage, forwardingEnabled: false, observedAt: now)
            let provider = SequencedPolicyProvider(snapshots: [
                down, down, policySnapshot(interface: "en0", gateway: stage)
            ])
            let safety = RecordingRouteSafetyController()
            let controller = NetworkModeController(provider: provider, routeSafetyController: safety,
                wifiCandidateController: PolicyWiFiCandidateController(),
                connectivityProber: PolicyConnectivityProber { interface in
                    XCTAssertEqual(interface, "en0", "A confirmed loss needs no further Mini probe")
                    return Self.probe(interface: interface, ready: true)
                }, mihomoRecovery: PolicyMihomoRecovery(), eventLogger: PolicyEventLogger(),
                userDefaults: isolatedDefaults(), sleeper: { _ in })
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { safety.commitCount == 1 && controller.snapshot?.effectiveMode == .localWiFi })
            XCTAssertEqual(safety.appliedModes, [.localWiFi])
            XCTAssertEqual(safety.rollbackCount, 0)
            XCTAssertEqual(controller.sharingAdvice?.contains("系统设置"), stage == .sharingManualPending)
        }
    }

    func testConfirmedForwardingLossRejectsStaleAndInconsistentEvidence() {
        let now = Date()
        let lost = helperStatus(guardianState: .sharingRecovering, forwardingEnabled: false, observedAt: now)
        XCTAssertTrue(lost.confirmedForwardingLoss(at: now))
        XCTAssertFalse(lost.confirmedForwardingLoss(at: now.addingTimeInterval(46)))
        XCTAssertFalse(lost.confirmedForwardingLoss(at: now.addingTimeInterval(-10)))
        XCTAssertFalse(helperStatus(guardianState: nil, forwardingEnabled: false, observedAt: now).confirmedForwardingLoss(at: now))
        XCTAssertFalse(helperStatus(guardianState: .sharingRecovering, forwardingEnabled: false,
            guardianSharingRunning: false, observedAt: now).confirmedForwardingLoss(at: now))
    }

    func testManualSwitchStopsWhenRollbackIsUnconfirmed() {
        let provider = SequencedPolicyProvider(snapshots: [policySnapshot(interface: "en0", gateway: .carrierDown)])
        let safety = RecordingRouteSafetyController()
        safety.rollbackFails = true
        let controller = NetworkModeController(provider: provider, routeSafetyController: safety,
            wifiCandidateController: PolicyWiFiCandidateController(), connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(), eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(), sleeper: { _ in })
        controller.switchMode(to: .macMiniGateway)
        XCTAssertTrue(waitUntil { !controller.isSwitching && controller.requiresManualRecovery })
        XCTAssertEqual(safety.appliedModes, [.macMiniGateway])
        XCTAssertEqual(safety.rollbackCount, 1)
        XCTAssertEqual(safety.commitCount, 0)
        XCTAssertTrue(controller.errorMessage?.contains("回滚") == true)
    }

    func testStaleGuardianInterruptsMiniReturnAndWiFiRemainsTheMeasuredOutlet() {
        var clock = Date()
        let ready = policySnapshot(interface: "en0", gateway: .ready)
        var stale = ready
        stale.miniEvidence = helperStatus(guardianState: .ready, observedAt: clock.addingTimeInterval(-60))
        let provider = SequencedPolicyProvider(snapshots: [ready, ready, stale, ready])
        let safety = RecordingRouteSafetyController()
        let controller = NetworkModeController(provider: provider, routeSafetyController: safety,
            wifiCandidateController: PolicyWiFiCandidateController(),
            connectivityProber: PolicyConnectivityProber { interface in
                XCTAssertEqual(interface, "en0")
                return Self.probe(interface: interface, ready: true)
            }, mihomoRecovery: PolicyMihomoRecovery(), eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(), now: { clock }, sleeper: { _ in })
        for expected in [30, 25, nil, 30] as [Int?] {
            controller.runPolicyCheckNow()
            XCTAssertTrue(waitUntil { controller.stabilizationRemaining == expected })
            clock = clock.addingTimeInterval(5)
        }
        XCTAssertTrue(safety.appliedModes.isEmpty)
    }

    func testProtectionCanFailAndRecoverWithWorkingMini() {
        let provider = SequencedPolicyProvider(snapshots: [policySnapshot(interface: "bridge0", gateway: .ready)])
        let safety = RecordingRouteSafetyController()
        safety.failure = .missing
        let controller = NetworkModeController(provider: provider, routeSafetyController: safety,
            wifiCandidateController: PolicyWiFiCandidateController(), connectivityProber: PolicyConnectivityProber(),
            mihomoRecovery: PolicyMihomoRecovery(), eventLogger: PolicyEventLogger(),
            userDefaults: isolatedDefaults(), sleeper: { _ in })
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.routeSafetyHealth == .missing && controller.snapshot?.effectiveMode == .macMiniGateway })
        XCTAssertNil(controller.errorMessage)
        safety.failure = nil
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.routeSafetyHealth == .ready })
        XCTAssertTrue(safety.appliedModes.isEmpty)
    }

    func testProtectionDistinguishesAuthorizationVersionAndTransientFailure() {
        func decode(_ code: Int32, _ out: String = "", _ err: String = "") -> RouteSafetyHealth {
            RouteSafetyInspection.decode(.init(exitCode: code, standardOutput: out, standardError: err)).health
        }
        XCTAssertEqual(decode(1, "", "sudo: a password is required"), .denied)
        XCTAssertEqual(decode(124, "", "timed out"), .unavailable)
        XCTAssertEqual(decode(0, #"{"protocolVersion":4}"#), .incompatible)
        XCTAssertEqual(decode(0, #"{"protocolVersion":5}"#), .unavailable)
        XCTAssertEqual(decode(0, "{"), .unavailable)
        XCTAssertFalse(RouteSafetyHealth.unavailable.offersInstaller)
        XCTAssertTrue(RouteSafetyHealth.denied.offersInstaller)
        XCTAssertEqual(RecordingRouteSafetyController(pendingTarget: "mini").inspect().health, .pending)
    }

    func testBlockedHelperDoesNotTryEveryWiFiOrBlameTheList() {
        let provider = SequencedPolicyProvider(snapshots: [policySnapshot(interface: "bridge0", gateway: .carrierDown)])
        let wifi = SequencedWiFiCandidateController(names: ["One", "Two"], results: [.connected, .connected])
        let controller = NetworkModeController(provider: provider, routeSafetyController: PolicyRouteSafetyController(),
            wifiCandidateController: wifi, connectivityProber: PolicyConnectivityProber { Self.probe(interface: $0, ready: $0 == "en0") },
            mihomoRecovery: PolicyMihomoRecovery(), eventLogger: PolicyEventLogger(), userDefaults: isolatedDefaults(), sleeper: { _ in })
        controller.runPolicyCheckNow()
        XCTAssertTrue(waitUntil { controller.errorMessage != nil })
        XCTAssertTrue(wifi.associationAttempts.isEmpty)
        XCTAssertTrue(controller.errorMessage?.contains("组件") == true)
        XCTAssertFalse(controller.errorMessage?.contains("白名单") == true)
    }
}
#endif
