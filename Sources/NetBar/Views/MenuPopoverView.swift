import Cocoa
import SwiftUI

struct MenuPopoverView: View {
    private let maxTableApps = 20
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ObservedObject var networkMonitor: NetworkMonitor
    @ObservedObject var proxyDetector: ProxyDetector
    @ObservedObject var processTrafficMonitor: ProcessTrafficMonitor
    @ObservedObject var networkInfoProvider: NetworkInfoProvider
    @ObservedObject var egressIPMonitor: EgressIPMonitor
    @ObservedObject var vpsTrafficMonitor: VPSTrafficMonitor
    @ObservedObject var appIconResolver: AppIconResolver
    @ObservedObject var networkModeController: NetworkModeController
    @ObservedObject var clashNetworkModeController: ClashNetworkModeController
    @ObservedObject private var appConfig = AppConfig.shared
    let coordinator: MonitorCoordinator

    @State private var selectedSection = AppConfig.shared.selectedPopoverSection
    @State private var selectedTrafficTab = 0

    init(coordinator: MonitorCoordinator) {
        self.coordinator = coordinator
        networkMonitor = coordinator.networkMonitor
        proxyDetector = coordinator.proxyDetector
        processTrafficMonitor = coordinator.processTrafficMonitor
        networkInfoProvider = coordinator.networkInfoProvider
        egressIPMonitor = coordinator.egressIPMonitor
        vpsTrafficMonitor = coordinator.vpsTrafficMonitor
        appIconResolver = coordinator.appIconResolver
        networkModeController = coordinator.networkModeController
        clashNetworkModeController = coordinator.clashNetworkModeController
    }

    private var experience: ExperiencePresentation {
        ExperiencePresentation(proof: networkModeController.connectivityProofLevel,
            mode: networkModeController.snapshot?.effectiveMode,
            hasPhysicalSample: networkModeController.snapshot != nil,
            physicalError: networkModeController.errorMessage,
            clash: clashNetworkModeController.snapshot, probe: clashNetworkModeController.probe,
            previousProbe: clashNetworkModeController.previousProbe, probing: clashNetworkModeController.isProbing)
    }

    private var availableSections: [PopoverSection] {
        PopoverSection.available(for: DistributionFlavor.current)
    }

    private var statusPresentation: PopoverStatusPresentation {
        PopoverStatusPresentation(
            proofLevel: networkModeController.connectivityProofLevel,
            effectiveMode: networkModeController.snapshot?.effectiveMode,
            overlay: clashNetworkModeController.overlaySummary,
            dnsFacts: networkModeController.dnsPathFacts,
            primaryReason: primaryReason,
            outletFault: networkModeController.requiresManualRecovery ||
                (networkModeController.errorMessage?.isEmpty == false)
        )
    }

    private var primaryReason: String? {
        if networkModeController.requiresManualRecovery {
            return networkModeController.errorMessage ?? "需要手动恢复网络路由"
        }
        return networkModeController.errorMessage ??
            clashNetworkModeController.snapshot.reason ??
            networkModeController.policyMessage
    }

    private var visibleIconNames: [String] {
        guard DistributionFlavor.current.supportsProcessTraffic else { return [] }
        let names = processTrafficMonitor.appSpeeds.prefix(maxTableApps).map(\.name) +
            processTrafficMonitor.cumulativeRanking.prefix(maxTableApps).map(\.name)
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            Divider()

            contentSection
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: selectedSection)

            if availableSections.count > 1 {
                Divider()
                bottomTabBar
            }
        }
        .frame(width: PopoverVisualStyle.Metrics.panelWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: PopoverVisualStyle.Radius.shell, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: PopoverVisualStyle.Radius.shell, style: .continuous)
                .stroke(PopoverVisualStyle.hairline, lineWidth: 0.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: PopoverVisualStyle.Radius.shell, style: .continuous))
        .onAppear {
            normalizeSelectedSection()
            coordinator.setVisibleConsumer("popover", visible: selectedSection == .applications)
            preloadVisibleIcons()
            if DistributionFlavor.current.supportsNetworkModeSwitch {
                networkModeController.beginObserving()
            }
            if DistributionFlavor.current.supportsClashDiagnostics {
                clashNetworkModeController.refresh()
            }
        }
        .onDisappear {
            networkModeController.endObserving()
        }
        .onChange(of: selectedSection) { section in
            coordinator.setVisibleConsumer("popover", visible: section == .applications)
            appConfig.selectedPopoverSection = section
            refreshOnSelection(section)
        }
        .onChange(of: visibleIconNames) { _ in
            preloadVisibleIcons()
        }
    }

    /// The header carries the overview.
    ///
    /// The previous layout stacked an app wordmark on top of a permanently
    /// tinted status band, so the panel announced an alarm on every open. The
    /// state now lives on one line, and the pages that own a problem show the
    /// actionable banner themselves.
    private var headerSection: some View {
        HStack(spacing: PopoverVisualStyle.Spacing.sm) {
            PopoverStatusDot(state: experience.state, diameter: 6)

            Text(DistributionFlavor.current == .directFull ? experience.headline : "网络监控")
                .font(PopoverVisualStyle.Typography.title)
                .foregroundColor(PopoverVisualStyle.primaryText)

            Text(DistributionFlavor.current == .directFull ? statusPresentation.outletText : "Lite")
                .font(PopoverVisualStyle.Typography.body)
                .foregroundColor(PopoverVisualStyle.secondaryText)
                .lineLimit(1)

            Spacer(minLength: PopoverVisualStyle.Spacing.sm)

            Button(action: refreshSelectedSection) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundColor(PopoverVisualStyle.secondaryText)
            .frame(width: 20, height: 20)
            .help("刷新当前页面")

            Menu {
                Button("设置…") {
                    coordinator.openSettings()
                }
                Divider()
                Button("退出 NetBar") {
                    NSApplication.shared.terminate(nil)
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 20, height: 20)
            .foregroundColor(PopoverVisualStyle.secondaryText)
            .help("设置与退出")
        }
        .padding(.horizontal, PopoverVisualStyle.contentInset)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var contentSection: some View {
        switch selectedSection {
        case .outlet:
            NetworkModeCard(controller: networkModeController)

        case .clash:
            ClashModeTabView(
                controller: clashNetworkModeController,
                applicationFacts: networkModeController.applicationPathFacts
            )
        case .applications:
            ApplicationsTabView(
                networkMonitor: networkMonitor,
                processTrafficMonitor: processTrafficMonitor,
                appIconResolver: appIconResolver,
                selectedTrafficTab: $selectedTrafficTab,
                maxTableApps: maxTableApps
            )
        case .monitoring:
            MonitoringTabView(
                networkInfoProvider: networkInfoProvider,
                egressIPMonitor: egressIPMonitor,
                vpsTrafficMonitor: vpsTrafficMonitor,
                statusPresentation: statusPresentation,
                dnsFacts: networkModeController.dnsPathFacts,
                companyVPNMonitor: coordinator.companyVPNDiagnosticMonitor,
                managementPanels: coordinator.managementPanels,
                appConfig: appConfig
            )
        }
    }

    /// Tab bar shares the content inset so navigation and content edges align,
    /// and marks selection with the system accent instead of a grey pill that
    /// sat only 0.04 alpha above its own container.
    private var bottomTabBar: some View {
        HStack(spacing: PopoverVisualStyle.Spacing.xs) {
            ForEach(availableSections, id: \.self) { section in
                Button {
                    selectedSection = section
                } label: {
                    tabLabel(section)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.title)
                .accessibilityAddTraits(selectedSection == section ? .isSelected : [])
            }
        }
        .padding(.horizontal, PopoverVisualStyle.contentInset)
        .padding(.vertical, PopoverVisualStyle.Spacing.xs + 2)
    }

    private func tabLabel(_ section: PopoverSection) -> some View {
        let isSelected = selectedSection == section
        return VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20, height: 17)
                if tabNeedsAttention(section) {
                    Circle()
                        .fill(PopoverVisualStyle.warning)
                        .frame(width: 6, height: 6)
                        .offset(x: 3, y: -1)
                }
            }
            Text(section.title).font(PopoverVisualStyle.Typography.captionStrong)
        }
        .foregroundColor(isSelected ? PopoverVisualStyle.accent : PopoverVisualStyle.secondaryText)
        .frame(maxWidth: .infinity, minHeight: 39)
        .background {
            RoundedRectangle(cornerRadius: PopoverVisualStyle.Radius.control, style: .continuous)
                .fill(isSelected ? PopoverVisualStyle.accent.opacity(0.09) : Color.clear)
        }
        .contentShape(Rectangle())
    }

    private func tabNeedsAttention(_ section: PopoverSection) -> Bool {
        switch section {
        case .monitoring: return egressIPMonitor.errorMessage != nil || vpsTrafficMonitor.vpsList.contains { $0.error != nil }
        case .clash: return experience.probeState == .failed || clashNetworkModeController.snapshot.reason != nil
        case .outlet:
            return networkModeController.requiresManualRecovery || networkModeController.errorMessage != nil ||
                networkModeController.routeSafetyHealth.message != nil || networkModeController.sharingAdvice != nil
        case .applications: return false
        }
    }

    private func normalizeSelectedSection() {
        guard availableSections.contains(selectedSection) else {
            selectedSection = PopoverSection.defaultSection(for: DistributionFlavor.current)
            return
        }
        appConfig.selectedPopoverSection = selectedSection
    }

    private func refreshOnSelection(_ section: PopoverSection) {
        switch section {
        case .outlet:
            networkModeController.refresh()
        case .clash:
            clashNetworkModeController.refresh()
        case .applications where selectedTrafficTab == 1:
            processTrafficMonitor.requestCumulativeRefresh()
        case .applications, .monitoring:
            break
        }
    }

    private func refreshSelectedSection() {
        proxyDetector.checkProxySettings()
        networkInfoProvider.refresh()
        if DistributionFlavor.current.supportsNetworkModeSwitch {
            networkModeController.refresh()
        }
        if DistributionFlavor.current.supportsClashDiagnostics {
            clashNetworkModeController.refresh()
        }

        switch selectedSection {
        case .outlet:
            networkModeController.refreshWiFiCandidates()
        case .clash:
            break
        case .applications:
            if selectedTrafficTab == 1 {
                processTrafficMonitor.requestCumulativeRefresh()
            }
        case .monitoring:
            egressIPMonitor.refresh(force: true)
            vpsTrafficMonitor.refresh()
            coordinator.companyVPNDiagnosticMonitor.refresh()
        }
    }

    private func preloadVisibleIcons() {
        appIconResolver.preloadIcons(for: visibleIconNames)
    }
}

private struct ApplicationsTabView: View {
    @ObservedObject var networkMonitor: NetworkMonitor
    @ObservedObject var processTrafficMonitor: ProcessTrafficMonitor
    @ObservedObject var appIconResolver: AppIconResolver
    @Binding var selectedTrafficTab: Int
    let maxTableApps: Int
    @State private var search = ""
    @State private var route = "全部路由"
    @State private var sort = ApplicationTrafficQuery.Sort.total
    @State private var selectedApp: ProcessTrafficMonitor.AppTraffic?
    @FocusState private var searchFocused: Bool
    private var rows: [ProcessTrafficMonitor.AppTraffic] {
        Array(ApplicationTrafficQuery.rows(selectedTrafficTab == 0 ? processTrafficMonitor.appSpeeds : processTrafficMonitor.cumulativeRanking,
            search: search, route: route, sort: sort, cumulative: selectedTrafficTab == 1).prefix(maxTableApps))
    }


    var body: some View {
        VStack(alignment: .leading, spacing: PopoverVisualStyle.Spacing.sm) {
            speedSection
            trafficSelector
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("搜索应用", text: $search).textFieldStyle(.plain).focused($searchFocused)
                }.font(PopoverVisualStyle.Typography.caption).padding(6).popoverSurface(radius: 6)
                Menu {
                    Picker("路由", selection: $route) {
                        Text("全部路由").tag("全部路由")
                        ForEach([ProcessTrafficMonitor.AppProxyStatus.direct, .proxied, .mixed, .unknown], id: \.label) { Text($0 == .unknown ? "待确认" : $0.label).tag($0.label) }
                    }
                    Picker("排序", selection: $sort) {
                        ForEach(ApplicationTrafficQuery.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 13)).foregroundColor(route == "全部路由" ? .secondary : PopoverVisualStyle.accent) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("筛选路由与排序")
            }


            if selectedTrafficTab == 0 {
                TrafficTable(
                    isEmpty: rows.isEmpty,
                    emptyText: !search.isEmpty || route != "全部路由" ? "没有匹配的应用" : (processTrafficMonitor.samplingMessage ?? (processTrafficMonitor.lastSampleAt == nil ? "正在取得有效采样…" : L10n.Table.noActiveApps)),
                    emptyDetail: !search.isEmpty || route != "全部路由"
                        ? "请更换关键词，或在筛选菜单选择全部路由。"
                        : processTrafficMonitor.samplingMessage == nil
                        ? "打开应用并产生网络请求后，实时流量会显示在这里。"
                        : "菜单栏总网速仍正常更新，历史流量记录保留。"
                ) {
                    ForEach(rows) { app in
                        TrafficTableRow(
                            app: app,
                            iconResolver: appIconResolver,
                            downloadText: app.formattedDownload,
                            uploadText: app.formattedUpload,
                            share: PopoverMeter.fraction(app.totalSpeed, of: peakSpeed)
                        ).contentShape(Rectangle()).onTapGesture { selectedApp = app }
                    }
                }
            } else {
                HStack {
                    Spacer()
                    TimePeriodPopUpButton(selection: $processTrafficMonitor.selectedPeriod)
                        .frame(width: 94, height: 22)
                }
                TrafficTable(
                    isEmpty: rows.isEmpty,
                    emptyText: !search.isEmpty || route != "全部路由" ? "没有匹配的应用" : L10n.Table.noTrafficRecords,
                    emptyDetail: "选择时间范围后，累计使用量会显示在这里。"
                ) {
                    ForEach(rows) { app in
                        TrafficTableRow(
                            app: app,
                            iconResolver: appIconResolver,
                            downloadText: app.formattedCumulativeDown,
                            uploadText: app.formattedCumulativeUp,
                            share: PopoverMeter.fraction(app.totalCumulative, of: peakCumulative)
                        ).contentShape(Rectangle()).onTapGesture { selectedApp = app }
                    }
                }
            }
            if let selectedApp {
                HStack(alignment: .top) {
                    Text(selectedApp.name + " · " + selectedApp.routeEvidence)
                        .font(PopoverVisualStyle.Typography.caption).foregroundColor(.secondary)
                        .lineLimit(2).help(selectedApp.routeEvidence)
                    Button { self.selectedApp = nil } label: { Image(systemName: "xmark").font(.system(size: 9)) }.buttonStyle(.plain).help("收起路由依据")
                }
            }
        }
        .padding(.horizontal, PopoverVisualStyle.contentInset)
        .padding(.vertical, PopoverVisualStyle.Spacing.sm)
        .onReceive(NotificationCenter.default.publisher(for: .netbarFind)) { _ in searchFocused = true }
    }

    private var peakSpeed: Double {
        processTrafficMonitor.appSpeeds.prefix(maxTableApps).map(\.totalSpeed).max() ?? 0
    }

    private var peakCumulative: UInt64 {
        processTrafficMonitor.cumulativeRanking.prefix(maxTableApps).map(\.totalCumulative).max() ?? 0
    }

    private var speedSection: some View {
        VStack(spacing: PopoverVisualStyle.Spacing.xs) {
            HStack(spacing: 0) {
                speedValue(
                    title: L10n.Speed.download,
                    value: networkMonitor.currentSpeed.formattedDownload,
                    icon: "arrow.down"
                )
                Rectangle()
                    .fill(PopoverVisualStyle.hairline)
                    .frame(width: 1, height: 28)
                speedValue(
                    title: L10n.Speed.upload,
                    value: networkMonitor.currentSpeed.formattedUpload,
                    icon: "arrow.up"
                )
            }

            PopoverSparkline(samples: networkMonitor.speedHistory.map(\.total), height: 16)
                .padding(.horizontal, PopoverVisualStyle.Spacing.xs)
        }
    }

    private func speedValue(title: String, value: String, icon: String) -> some View {
        VStack(spacing: 2) {
            Label(title, systemImage: icon)
                .font(PopoverVisualStyle.Typography.captionStrong)
                .foregroundColor(PopoverVisualStyle.secondaryText)
            Text(value)
                .font(PopoverVisualStyle.Typography.metric)
                .foregroundColor(PopoverVisualStyle.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .popoverNumericTransition()
        }
        .frame(maxWidth: .infinity)
    }

    private var trafficSelector: some View {
        HStack(spacing: 0) {
            PopoverSegmentedOption(
                title: L10n.Tab.realtime,
                icon: "bolt.fill",
                isSelected: selectedTrafficTab == 0,
                isEnabled: true
            ) {
                selectedTrafficTab = 0
            }
            PopoverSegmentedOption(
                title: L10n.Tab.cumulative,
                icon: "chart.bar.fill",
                isSelected: selectedTrafficTab == 1,
                isEnabled: true
            ) {
                selectedTrafficTab = 1
                processTrafficMonitor.requestCumulativeRefresh()
            }
        }
        .popoverSegmentedTrack()
    }
}

private struct MonitoringTabView: View {
    @ObservedObject var networkInfoProvider: NetworkInfoProvider
    @ObservedObject var egressIPMonitor: EgressIPMonitor
    @ObservedObject var vpsTrafficMonitor: VPSTrafficMonitor
    let statusPresentation: PopoverStatusPresentation
    let dnsFacts: DNSPathFacts?
    @ObservedObject var companyVPNMonitor: CompanyVPNDiagnosticMonitor
    @ObservedObject var managementPanels: ManagementPanelsStore
    @ObservedObject var appConfig: AppConfig

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: PopoverVisualStyle.blockSpacing) {
                ManagementPanelsCard(store: managementPanels)
                Text("本机网络").font(PopoverVisualStyle.Typography.caption).foregroundColor(.secondary)
                networkFacts.padding(PopoverVisualStyle.cardPadding).popoverSurface()

                if DistributionFlavor.current == .directFull {
                    companyVPNSection
                }

                if appConfig.ipCheckEnabled {
                    EgressIPCard(monitor: egressIPMonitor)
                }

                ForEach(vpsTrafficMonitor.vpsList) { vps in
                    VPSTrafficCard(vps: vps)
                }
            }
            .padding(.horizontal, PopoverVisualStyle.contentInset)
            .padding(.vertical, PopoverVisualStyle.Spacing.sm)
        }
    }

    private var companyVPNSection: some View {
        let snapshot = companyVPNMonitor.snapshot
        let state: PopoverFactState
        switch snapshot.health {
        case .ready: state = .ok
        case .degraded: state = .warning
        case .unavailable: state = .fault
        case .unknown: state = .unknown
        }
        return VStack(alignment: .leading, spacing: PopoverVisualStyle.Spacing.sm) {
            HStack {
                Image(systemName: "building.2")
                    .foregroundColor(PopoverVisualStyle.secondaryText)
                Text("公司 VPN")
                    .font(PopoverVisualStyle.Typography.section)
                Spacer()
                PopoverStatusDot(state: state)
                Text(snapshot.health == .ready ? "正常" : snapshot.health == .unknown ? "状态未确认" : "需关注")
                    .font(PopoverVisualStyle.Typography.captionStrong)
            }

            HStack(spacing: PopoverVisualStyle.Spacing.md) {
                PopoverFactTile(
                    title: "aTrust / 企业路由",
                    value: snapshot.aTrustRunning ? "客户端运行" : "未检测到",
                    detail: snapshot.protectedRouteInterface,
                    state: .unknown
                )
                PopoverFactTile(
                    title: "OAVPN 入口",
                    value: snapshot.portalStatus,
                    detail: snapshot.portalEndpoint,
                    state: state
                )
            }

            Text(snapshot.baselineStatus)
                .font(PopoverVisualStyle.Typography.caption)
                .foregroundColor(PopoverVisualStyle.secondaryText)
                .lineLimit(2)

            HStack(spacing: PopoverVisualStyle.Spacing.xs) {
                Text(snapshot.overlayMode)
                    .font(PopoverVisualStyle.Typography.captionStrong)
                if let reason = snapshot.overlayReason {
                    Text("· \(reason)")
                        .font(PopoverVisualStyle.Typography.caption)
                        .foregroundColor(PopoverVisualStyle.warning)
                        .lineLimit(2)
                }
            }

            if let message = companyVPNMonitor.errorMessage {
                Text(message)
                    .font(PopoverVisualStyle.Typography.caption)
                    .foregroundColor(PopoverVisualStyle.warning)
            }

            HStack {
                Button(companyVPNMonitor.isRunningOwnerDiagnostic ? "正在诊断…" : "运行公司 VPN 诊断") {
                    companyVPNMonitor.runOwnerDiagnostic()
                }
                .buttonStyle(.link)
                .disabled(companyVPNMonitor.isRunningOwnerDiagnostic)

                Spacer()
                if let observedAt = snapshot.observedAt {
                    Text(observedAt, style: .relative)
                        .font(PopoverVisualStyle.Typography.caption)
                        .foregroundColor(PopoverVisualStyle.tertiaryText)
                }
            }
        }
        .padding(PopoverVisualStyle.cardPadding)
        .popoverSurface()
    }

    @ViewBuilder
    private var networkFacts: some View {
        if DistributionFlavor.current == .appStoreLite {
            PopoverFactRow(title: "本机地址 · en0", value: networkInfoProvider.localIP)
        } else {
        VStack(spacing: PopoverVisualStyle.blockSpacing) {
            HStack(spacing: PopoverVisualStyle.Spacing.md) {
                PopoverFactTile(
                    title: "当前物理出口",
                    icon: "arrow.triangle.branch",
                    value: statusPresentation.outletText
                )
                PopoverFactTile(
                    title: "Wi-Fi",
                    icon: "wifi",
                    value: NetworkIdentityFormatter.wifiText(
                        ssid: networkInfoProvider.wifiSSID,
                        hideWiFiName: appConfig.hideWiFiName
                    )
                )
            }
            HStack(spacing: PopoverVisualStyle.Spacing.md) {
                PopoverFactTile(
                    title: "本机地址 · en0",
                    icon: "pc",
                    value: networkInfoProvider.localIP,
                    monospacedValue: true
                )
                PopoverFactTile(
                    title: "DNS",
                    icon: "server.rack",
                    value: statusPresentation.dnsText,
                    state: statusPresentation.monitoringNeedsAttention ? .warning : (dnsFacts?.effectiveDNSReady == true ? .ok : .unknown)
                )
            }
        }
        }
    }
}
