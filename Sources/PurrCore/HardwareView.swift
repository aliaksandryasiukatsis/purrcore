import AppKit
import PurrCoreCore
import SwiftUI

private struct TopologyAnchorKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGPoint>] { [:] }
    static func reduce(value: inout [String: Anchor<CGPoint>], nextValue: () -> [String: Anchor<CGPoint>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct HardwareDashboard: View {
    @ObservedObject var model: AppModel
    @AppStorage(AppDefaults.appLanguage) private var appLanguage = AppLanguage.system.rawValue

    @State private var selection: HardwareSelection?
    @State private var peripheralsExpanded = false
    @State private var powerExpanded = false
    @State private var dockCableChanged = false
    @State private var currentAudioOutput: String?

    @State private var showHAConfig = false
    @State private var haBaseURL = ""
    @State private var haEntityID = ""
    @State private var haDisplayName = ""
    @State private var haToken = ""
    @State private var haTokenEdited = false
    @State private var haSaveError: String?
    @State private var haEnabled = false

    init(model: AppModel) {
        self.model = model
        _selection = State(initialValue: HardwareSelection.initial(in: model.hardware, focus: model.requestedHardwareFocus))
    }

    private var hardware: HardwareSnapshot { model.hardware }

    var body: some View {
        GeometryReader { proxy in
            let wideLayout = proxy.size.width >= 740
            Group {
                if !model.hasHardwareSnapshot {
                    ProgressView(tr("Собираю подробный срез…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if wideLayout {
                    HStack(spacing: 0) {
                        leftColumn
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        inspectorColumn
                            .frame(width: 324)
                            .frame(maxHeight: .infinity)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            leftColumnContent
                            Divider()
                            inspectorContent
                                .padding(18)
                        }
                    }
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .id(appLanguage)
        .onAppear {
            syncHAFieldsFromModel()
            if model.requestedHardwareFocus != nil || selection?.isPresent(in: hardware) != true {
                applyInitialSelection()
            }
        }
        .onChange(of: model.requestedHardwareFocus) { _, newValue in
            guard newValue != nil else { return }
            applyInitialSelection()
        }
        .onChange(of: model.hardware) { _, _ in
            if model.requestedHardwareFocus != nil || selection?.isPresent(in: hardware) != true {
                applyInitialSelection()
            }
        }
    }

    private func applyInitialSelection() {
        guard model.hasHardwareSnapshot else { return }
        let focus = model.requestedHardwareFocus
        var pending = focus
        selection = HardwareSelection.initial(in: hardware, consuming: &pending)
        if pending != focus { model.requestedHardwareFocus = pending }
        if focus == .peripherals { peripheralsExpanded = true }
        if focus == .power { powerExpanded = true }
    }

    private func syncHAFieldsFromModel() {
        haEnabled = model.haPowerConfig.enabled
        haBaseURL = model.haPowerConfig.baseURL
        haEntityID = model.haPowerConfig.entityID
        haDisplayName = model.haPowerConfig.displayName
        haToken = HomeAssistantTokenStore.loadToken(origin: haBaseURL)
        haTokenEdited = false
        haSaveError = nil
    }

    // MARK: - Left Column: Topology Map + Two Quiet Disclosure Rows

    private var leftColumn: some View {
        ScrollView {
            leftColumnContent
        }
    }

    private var leftColumnContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            topologyMapSection
                .padding(.horizontal, 18)
                .padding(.vertical, 16)

            Divider()

            peripheralsDisclosureRow
                .padding(.horizontal, 18)
                .padding(.vertical, 11)

            Divider()

            powerDisclosureRow
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
        }
    }

    private var unmappedDisplays: [DisplayInspection] {
        hardware.displays.filter { $0.matchedPortID == nil }
    }

    private func linkedDisplay(for port: USBCPortInspection) -> DisplayInspection? {
        hardware.displays.first(where: { $0.matchedPortID == port.id })
    }

    private var topologyMapSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Схема подключений"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                if !hardware.ports.isEmpty {
                    let active = hardware.ports.filter(\.isConnected).count
                    Text(tr("%@ из %@ портов заняты", String(active), String(hardware.ports.count)))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if hardware.ports.isEmpty {
                Text(tr("macOS не публикует карту портов на этом Mac"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if hardware.ports.isEmpty && hardware.displays.isEmpty {
                Text(tr("Нет данных о портах или дисплеях."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                HStack(alignment: .center, spacing: 34) {
                    macRootNode
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(hardware.ports) { port in
                            portBranchRow(port)
                        }
                        ForEach(unmappedDisplays) { display in
                            unmappedDisplayRow(display)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 6)
                .backgroundPreferenceValue(TopologyAnchorKey.self) { anchors in
                    GeometryReader { geo in
                        topologyCurves(anchors: anchors, in: geo)
                    }
                }
            }
        }
    }

    private var externalDisplays: [DisplayInspection] {
        hardware.displays.filter { !$0.isBuiltIn }
    }

    private func isExternalDisplaySelected(_ display: DisplayInspection) -> Bool {
        if case let .display(id) = selection, id == display.id { return true }
        if case let .port(portID) = selection, display.matchedPortID == portID { return true }
        return false
    }

    private var macRootNode: some View {
        let externals = externalDisplays
        let externalCount = externals.count
        let anyExternalSelected = externals.contains(where: isExternalDisplaySelected)
        let isMacBook = hardware.macFormFactor == .macBook

        return VStack(spacing: 7) {
            if externalCount == 0 {
                MacDeviceSilhouette(formFactor: hardware.macFormFactor)
                    .frame(width: 78, height: 50)
                    .frame(width: 82)
                    .anchorPreference(key: TopologyAnchorKey.self, value: .trailing) { anchor in
                        ["mac-root": anchor]
                    }
            } else if isMacBook {
                ZStack(alignment: .bottomLeading) {
                    Group {
                        if externalCount == 1 {
                            ExternalMonitorSilhouette(
                                screenSize: CGSize(width: 48, height: 28),
                                stemSize: CGSize(width: 4, height: 4),
                                footWidth: 14,
                                isHighlighted: anyExternalSelected
                            )
                        } else {
                            HStack(spacing: 3) {
                                ForEach(Array(externals.prefix(2).enumerated()), id: \.offset) { _, disp in
                                    ExternalMonitorSilhouette(
                                        screenSize: CGSize(width: 30, height: 18),
                                        stemSize: CGSize(width: 3, height: 3),
                                        footWidth: 10,
                                        isHighlighted: isExternalDisplaySelected(disp)
                                    )
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)

                    MacDeviceSilhouette(formFactor: .macBook)
                        .frame(width: 64, height: 40)
                        .frame(width: 82, alignment: .leading)
                        .anchorPreference(key: TopologyAnchorKey.self, value: .trailing) { anchor in
                            ["mac-root": anchor]
                        }
                }
                .frame(width: 82, height: 76)
            } else {
                // Desktop Mac (Mac mini / Mac Studio / Mac Pro / iMac) with 1 or 2+ external displays above chassis.
                VStack(spacing: 4) {
                    if externalCount == 1 {
                        ExternalMonitorSilhouette(
                            screenSize: CGSize(width: 64, height: 37),
                            stemSize: CGSize(width: 5, height: 4.5),
                            footWidth: 18,
                            isHighlighted: anyExternalSelected
                        )
                    } else {
                        HStack(spacing: 4) {
                            ForEach(Array(externals.prefix(2).enumerated()), id: \.offset) { _, disp in
                                ExternalMonitorSilhouette(
                                    screenSize: CGSize(width: 39, height: 23),
                                    stemSize: CGSize(width: 3.5, height: 3.5),
                                    footWidth: 12,
                                    isHighlighted: isExternalDisplaySelected(disp)
                                )
                            }
                        }
                    }

                    MacDeviceSilhouette(formFactor: hardware.macFormFactor)
                        .frame(width: 78, height: hardware.macFormFactor == .macMini ? 28 : 42)
                        .frame(width: 82)
                        .anchorPreference(key: TopologyAnchorKey.self, value: .trailing) { anchor in
                            ["mac-root": anchor]
                        }
                }
            }

            Text(hardware.macModelLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: 82)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(macRootAccessibilityLabel(externalCount: externalCount))
    }

    private func macRootAccessibilityLabel(externalCount: Int) -> String {
        guard externalCount > 0 else { return hardware.macModelLabel }
        if externalCount == 1 {
            return tr("%@ и внешний монитор", hardware.macModelLabel)
        }
        return tr("%@ и внешние мониторы (%@)", hardware.macModelLabel, String(externalCount))
    }

    private func topologyCurves(anchors: [String: Anchor<CGPoint>], in geo: GeometryProxy) -> some View {
        guard let rootAnchor = anchors["mac-root"] else {
            return AnyView(EmptyView())
        }
        let start = geo[rootAnchor]
        return AnyView(
            ZStack {
                ForEach(hardware.ports) { port in
                    if let targetAnchor = anchors["port-\(port.id)"] {
                        let end = geo[targetAnchor]
                        let selected = isPortSelected(port)
                        bezierLine(from: start, to: end)
                            .stroke(
                                selected
                                    ? Color.accentColor
                                    : (port.isConnected ? Color.primary.opacity(0.24) : Color.primary.opacity(0.09)),
                                style: StrokeStyle(
                                    lineWidth: selected ? 2 : (port.isConnected ? 1.25 : 1),
                                    dash: port.isConnected ? [] : [3, 3]
                                )
                            )
                    }
                }
            }
            .allowsHitTesting(false)
        )
    }

    private func bezierLine(from start: CGPoint, to end: CGPoint) -> Path {
        Path { path in
            let midX = start.x + (end.x - start.x) * 0.52
            path.move(to: start)
            path.addCurve(
                to: end,
                control1: CGPoint(x: midX, y: start.y),
                control2: CGPoint(x: midX, y: end.y)
            )
        }
    }

    private func isPortSelected(_ port: USBCPortInspection) -> Bool {
        if case let .port(id) = selection { return id == port.id }
        if case let .display(dispID) = selection, let linked = linkedDisplay(for: port) {
            return linked.id == dispID
        }
        return false
    }

    private func portBranchRow(_ port: USBCPortInspection) -> some View {
        let selected = isPortSelected(port)
        let display = linkedDisplay(for: port)
        let warningText = displayBranchWarning(display)

        return Button {
            selection = .port(port.id)
        } label: {
            HStack(spacing: 9) {
                Circle()
                    .fill(port.isConnected ? (selected ? Color.accentColor : Color.green) : Color.secondary.opacity(0.32))
                    .frame(width: 6, height: 6)

                Text(portDisplayTitle(port))
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(port.isConnected ? .primary : .secondary)
                    .frame(width: 66, alignment: .leading)

                if port.isConnected {
                    Image(systemName: deviceSymbol(for: port, linkedDisplay: display))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .frame(width: 16)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(primaryDeviceName(for: port, linkedDisplay: display))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let watts = port.emarker?.maxRatedWatts {
                                Text("\(watts) \(tr("Вт"))")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                        }

                        if let warningText {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.orange)
                                Text(warningText)
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }
                        } else if let subtitle = secondaryBranchLabel(for: port, linkedDisplay: display) {
                            Text(subtitle)
                                .font(.system(size: 10.5))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } else {
                    Text(tr("свободен"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.11) : Color.clear)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anchorPreference(key: TopologyAnchorKey.self, value: .leading) { anchor in
            ["port-\(port.id)": anchor]
        }
        .accessibilityLabel("\(portDisplayTitle(port)), \(primaryDeviceName(for: port, linkedDisplay: display))")
    }

    private func displayTitle(_ display: DisplayInspection) -> String {
        display.isBuiltIn ? tr("Встроенный дисплей") : display.name
    }

    private func unmappedDisplayRow(_ display: DisplayInspection) -> some View {
        let selected = selection == .display(display.id)
        let warningText = displayBranchWarning(display)
        return Button {
            selection = .display(display.id)
        } label: {
            HStack(spacing: 9) {
                Circle()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)

                Text(tr("Дисплей"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 66, alignment: .leading)

                Image(systemName: "display")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle(display))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if let warningText {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                            Text(warningText)
                                .font(.system(size: 10.5))
                                .monospacedDigit()
                                .foregroundStyle(.orange)
                        }
                    } else {
                        let prefix = display.isBuiltIn ? "" : tr("Порт не определён") + " · "
                        Text(prefix + resolutionText(display.physicalWidth, display.physicalHeight))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.11) : Color.clear)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(display.isBuiltIn ? displayTitle(display) : "\(display.name), \(tr("Порт не определён"))")
    }

    // MARK: - Quiet Disclosure Rows Below Map (Peripherals & Honest Power)

    private var peripheralsDisclosureRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    peripheralsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: peripheralsExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Image(systemName: "battery.75percent")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(tr("Батареи периферии"))
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Text(peripheralsSummaryInline)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if peripheralsExpanded {
                if hardware.peripherals.isEmpty {
                    Text(tr("Подключённые беспроводные устройства (HID / Bluetooth) не найдены."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 18)
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(hardware.peripherals) { device in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(device.isConnected ? Color.green : Color.secondary.opacity(0.4))
                                    .frame(width: 5.5, height: 5.5)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(device.name)
                                        .font(.system(size: 12, weight: .medium))
                                    Text(peripheralSubtitle(device))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let pct = device.batteryPercent {
                                    Text("\(pct)%")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(pct <= 15 && device.hasFreshBattery(at: .now) ? .orange : .primary)
                                } else {
                                    Text(tr("не передаётся"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(.leading, 18)
                    .padding(.top, 2)
                }
            }
        }
    }

    private var peripheralsSummaryInline: String {
        let withPct = hardware.peripherals.compactMap { item -> (String, Int)? in
            guard item.hasFreshBattery(at: .now), let pct = item.batteryPercent else { return nil }
            return (item.name, pct)
        }
        if let low = withPct.min(by: { $0.1 < $1.1 }) {
            return "\(low.0) · \(low.1)%"
        }
        let connected = hardware.peripherals.filter(\.isConnected).count
        return connected > 0 ? tr("%@ подключено", String(connected)) : tr("нет устройств")
    }

    private var powerDisclosureRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    powerExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: powerExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Image(systemName: "bolt")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(tr("Питание"))
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Text(powerSummaryInline)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if powerExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    builtInPowerBlock
                    Divider()
                    homeAssistantPlugBlock
                }
                .padding(.leading, 18)
                .padding(.top, 2)
            }
        }
    }

    private var powerSummaryInline: String {
        switch hardware.builtInPower {
        case let .batteryFlow(watts, isCharging, _):
            if hardware.builtInPower.isIdle { return tr("Батарея не расходуется") }
            let dir = isCharging ? tr("заряд") : tr("разряд")
            return "\(dir) \(String(format: "%.1f", watts)) \(tr("Вт"))"
        case .unavailableOnDesktop, .unavailable:
            if let plug = hardware.externalPlug, plug.errorMessage == nil {
                return "\(plug.label) · \(String(format: "%.1f", plug.watts)) \(tr("Вт"))"
            }
            return hardware.builtInPower == .unavailable ? tr("Данные о питании недоступны") : tr("нет встроенного датчика")
        }
    }

    @ViewBuilder
    private var builtInPowerBlock: some View {
        switch hardware.builtInPower {
        case let .batteryFlow(watts, isCharging, adapterWatts):
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(hardware.builtInPower.isIdle ? tr("Батарея не расходуется") : (isCharging ? tr("Батарея заряжается") : tr("Батарея отдаёт")))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.1f %@", watts, tr("Вт")))
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                }
                if let adapterWatts {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tr("Номинал адаптера"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("\(adapterWatts) \(tr("Вт"))")
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                    }
                }
            }
            Text(tr("Поток через батарею из одного снимка напряжения и тока (V × I), не суммарный расход от розетки."))
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .unavailable:
            Text(tr("Данные о питании недоступны"))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .unavailableOnDesktop:
            Text(tr("Встроенное измерение энергопотребления недоступно на настольном Mac без root — PurrCore не выдаёт сумму CPU+GPU за расход всего Mac."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var homeAssistantPlugBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("Внешняя розетка Home Assistant"))
                        .font(.caption.weight(.medium))
                    if let plug = hardware.externalPlug {
                        if let err = plug.errorMessage {
                            Text(haErrorText(err))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        } else {
                            Text(tr("%@ · %@ Вт · пик 60 с: %@ Вт · %@", plug.label,
                                    String(format: "%.1f", plug.watts), String(format: "%.1f", plug.peak60sWatts),
                                    relativeAgeString(since: plug.fetchedAt)))
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                        }
                    } else {
                        Text(tr("Отдельная строка замера у розетки, не подменяет мощность Mac."))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(showHAConfig ? tr("Скрыть") : tr("Настроить")) {
                    showHAConfig.toggle()
                }
                .controlSize(.mini)
            }

            if showHAConfig {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(tr("Читать датчик мощности из Home Assistant"), isOn: $haEnabled)
                        .controlSize(.small)
                    TextField("http://homeassistant.local:8123", text: Binding(get: { haBaseURL }, set: { value in
                        // Clear synchronously, before a Save action can see the new URL and the old token.
                        if HomeAssistantTokenStore.normalizedOrigin(value) != HomeAssistantTokenStore.normalizedOrigin(haBaseURL) {
                            haToken = ""
                            haTokenEdited = false
                        }
                        haSaveError = nil
                        haBaseURL = value
                    }))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    HStack(spacing: 6) {
                        TextField("sensor.desk_plug_power", text: $haEntityID)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        TextField(tr("Подпись (например, Розетка стола)"), text: $haDisplayName)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                    }
                    HStack(spacing: 6) {
                        SecureField(tr("Токен HA (в Keychain)"), text: Binding(get: { haToken }, set: { value in
                            haToken = value
                            haTokenEdited = true
                            haSaveError = nil
                        }))
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        Button(tr("Сохранить")) {
                            let cfg = HomeAssistantPlugConfig(
                                enabled: haEnabled,
                                baseURL: haBaseURL,
                                entityID: haEntityID,
                                displayName: haDisplayName
                            )
                            if (haEnabled || haTokenEdited) && HomeAssistantTokenStore.normalizedOrigin(haBaseURL) == nil {
                                haSaveError = tr("Некорректный URL Home Assistant.")
                            } else if model.saveHomeAssistantPowerConfig(cfg, token: haTokenEdited ? haToken : nil) {
                                haTokenEdited = false
                                haSaveError = nil
                                showHAConfig = false
                            } else {
                                haSaveError = tr("Не удалось сохранить токен в Связке ключей.")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if let haSaveError {
                        Text(haSaveError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(8)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    // MARK: - Right Column: Selected Node Inspector (324 pt)

    private var inspectorColumn: some View {
        ScrollView {
            inspectorContent
                .padding(18)
        }
    }

    @ViewBuilder
    private var inspectorContent: some View {
        switch selection {
        case let .port(portID):
            if let port = hardware.ports.first(where: { $0.id == portID }) {
                portInspector(port, linkedDisplay: linkedDisplay(for: port))
            } else {
                emptyInspector
            }
        case let .display(displayID):
            if let display = hardware.displays.first(where: { $0.id == displayID }) {
                if let portID = display.matchedPortID, let port = hardware.ports.first(where: { $0.id == portID }) {
                    portInspector(port, linkedDisplay: display)
                } else {
                    displayOnlyInspector(display)
                }
            } else {
                emptyInspector
            }
        case nil:
            emptyInspector
        }
    }

    private var emptyInspector: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("Выбери порт или монитор"))
                .font(.system(size: 14, weight: .semibold))
            Text(tr("Нажми на любую ветвь слева, чтобы увидеть детали подключения, частоту EDID и схему контактов."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func displayOnlyInspector(_ display: DisplayInspection) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle(display))
                    .font(.system(size: 16, weight: .semibold))
                if !display.isBuiltIn {
                    Text(tr("Порт не определён"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            displayHeadline(display)
            Divider()
            displayComparisonRows(display)
            if !display.isBuiltIn {
                Divider()
                dockCheckBlock(for: display)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func portInspector(_ port: USBCPortInspection, linkedDisplay: DisplayInspection?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(linkedDisplay?.name ?? portDisplayTitle(port))
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Text(port.isConnected ? tr("Подключён") : tr("Свободен"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(port.isConnected ? .green : .secondary)
                }
                Text(portInspectorSubtitle(port, linkedDisplay: linkedDisplay))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let display = linkedDisplay {
                displayHeadline(display)
                Divider()
                displayComparisonRows(display)
                displayDiagnosisBanner(display)
                if !display.isBuiltIn {
                    Divider()
                    dockCheckBlock(for: display)
                }
            } else {
                portHeroMetrics(port)
            }

            if port.portKind == .usbC {
                Divider()
                emarkerBlock(port)
                usbCOvalConnectorDiagram(for: port)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resolutionText(_ width: Int?, _ height: Int?) -> String {
        guard let width, let height else { return tr("разрешение неизвестно") }
        return "\(width)×\(height)"
    }

    private func displayHeadline(_ display: DisplayInspection) -> some View {
        let resolution = resolutionText(display.physicalWidth, display.physicalHeight)
        let active = display.activeHz.map { tr("%@ сейчас", formatHz($0)) } ?? tr("частота неизвестна")
        let evidence: String? = switch display.diagnosis {
        case let .higherModeInMacOS(_, offered):
            tr("macOS предлагает %@", formatHz(offered))
        case let .edidExceedsMacOS(declared, _):
            tr("для этого режима заявлено %@", formatHz(declared))
        case .optimal, .unknown:
            nil
        }
        return Text([resolution, active, evidence].compactMap { $0 }.joined(separator: " · "))
            .font(.callout.weight(.medium))
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }

    private func portHeroMetrics(_ port: USBCPortInspection) -> some View {
        let transportText = port.activeTransports.filter { $0.uppercased() != "CC" }.joined(separator: " / ")
        let primaryTransport = transportText.isEmpty ? (port.isConnected ? "CC" : "—") : transportText
        let ratingText = port.emarker?.maxRatedWatts.map { "\($0) \(tr("Вт"))" } ?? "—"
        let orientShort: String = switch port.plugOrientation {
        case .normal: tr("Прямая")
        case .flipped: tr("Перевёрн.")
        case nil: "—"
        }
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            heroMetricCell(value: primaryTransport, label: tr("Транспорт"))
            heroSeparator
            heroMetricCell(value: ratingText, label: tr("Кабель"))
            heroSeparator
            heroMetricCell(value: orientShort, label: tr("Штекер"))
        }
    }

    private func heroMetricCell(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.68)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heroSeparator: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.10))
            .frame(width: 1, height: 28)
            .padding(.horizontal, 8)
    }

    // MARK: - Display EDID Table & Dock Check

    private func displayComparisonRows(_ display: DisplayInspection) -> some View {
        VStack(spacing: 6) {
            kvRow(tr("Заявлено (EDID)"), display.edidMaxHz.map(formatHz) ?? tr("недоступно"))
            kvRow(tr("Доступно в macOS"), display.macOSMaxOfferedHz.map(formatHz) ?? tr("недоступно"))
            kvRow(tr("Видеолиния"), display.linkSummary ?? tr("недоступно"))
            if let hdr = display.supportsHDR {
                kvRow("HDR", hdr ? tr("поддерживается") : tr("нет"))
            }
            if let vrr = display.supportsVRR {
                kvRow("VRR", vrr ? tr("поддерживается") : tr("нет"))
            }
        }
    }

    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private func displayDiagnosisBanner(_ display: DisplayInspection) -> some View {
        switch display.diagnosis {
        case let .higherModeInMacOS(currentHz, offeredHz):
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("Выбрано %@, но macOS уже предлагает %@ при этом же разрешении — кабель менять не нужно.", formatHz(currentHz), formatHz(offeredHz)))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Button(tr("Открыть настройки дисплеев")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        case let .edidExceedsMacOS(edidHz, offeredHz):
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(tr("EDID монитора заявляет %@, но macOS предлагает до %@. Проверь через «Запомнить подключение A» в обход дока.", formatHz(edidHz), formatHz(offeredHz)))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        case .optimal, .unknown:
            EmptyView()
        }
    }

    private func dockCheckBlock(for display: DisplayInspection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("Проверка дока (A → B)"))
                    .font(.caption.weight(.semibold))
                Spacer()
                if model.dockBaseline == nil {
                    Button(tr("Запомнить подключение A")) {
                        model.saveDockBaseline(for: display)
                    }
                    .controlSize(.small)
                    .disabled(!display.canIdentifyForDockCheck)
                } else {
                    Button(tr("Сбросить A")) {
                        model.clearDockBaseline()
                    }
                    .controlSize(.mini)
                }
            }

            if !display.canIdentifyForDockCheck {
                Text(tr("Не удалось однозначно определить монитор. Сравнение недоступно."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let baseline = model.dockBaseline {
                let currentSnap = DockComparisonSnapshot(from: display, defaultAudioOutputName: currentAudioOutput)
                let diff = DockComparisonResult.compare(
                    baseline: baseline,
                    current: currentSnap,
                    cableAlsoChanged: dockCableChanged
                )
                VStack(alignment: .leading, spacing: 5) {
                    kvRow(tr("Снимок A"), "\(resolutionText(baseline.physicalWidth, baseline.physicalHeight)) · \(baseline.macOSMaxOfferedHz.map(formatHz) ?? "—")")
                    kvRow(tr("Сейчас (B)"), "\(resolutionText(currentSnap.physicalWidth, currentSnap.physicalHeight)) · \(currentSnap.macOSMaxOfferedHz.map(formatHz) ?? "—")")
                    if let audio = diff.audioSwitch {
                        Text(tr("Звук переключился: %@ → %@", audio.from, audio.to))
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Toggle(tr("Кабель тоже менялся"), isOn: $dockCableChanged)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                    Text(dockOutcomeText(diff))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .task(id: hardware.capturedAt) {
                    currentAudioOutput = nil
                    let name = await Task.detached { DockComparisonSnapshot.readDefaultAudioOutputName() }.value
                    if !Task.isCancelled { currentAudioOutput = name }
                }
            } else {
                Text(tr("Запомни текущее подключение (например, через док), затем переткни монитор напрямую для сравнения."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - USB-C E-Marker & Realistic Oval Type-C Connector Diagram

    @ViewBuilder
    private func emarkerBlock(_ port: USBCPortInspection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let emarker = port.emarker {
                Text(tr("E-Marker (номинал кабеля)"))
                    .font(.caption.weight(.semibold))
                let details = [
                    emarker.productTypeDescription,
                    emarker.maxRatedWatts.map { "\(emarker.maxCurrentAmps ?? 0) A / \($0) \(tr("Вт"))" },
                    emarker.speedDescription
                ].compactMap { $0 }.joined(separator: " · ")
                Text(details)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if port.isConnected {
                Text(tr("Ответ E-Marker не получен (само по себе это не предупреждение и не доказывает лимит 60 Вт)."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func usbCOvalConnectorDiagram(for port: USBCPortInspection) -> some View {
        let rows = TypeCPinoutMapper.rows(for: port)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("Разъём USB-C"))
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(tr("Схема контактов, не измерение"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // Realistic oval metallic USB-C receptacle: outer Capsule shell -> dark inner cavity -> tongue -> 2x12 pins.
            ZStack {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .overlay {
                        Capsule(style: .continuous)
                            .stroke(Color.primary.opacity(0.24), lineWidth: 1.5)
                    }

                Capsule(style: .continuous)
                    .fill(Color.black.opacity(0.78))
                    .padding(5)

                VStack(spacing: 4) {
                    ovalPinRow(rows.top, labelsOnTop: true)
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.18))
                        .frame(height: 3)
                        .padding(.horizontal, 14)
                    ovalPinRow(rows.bottom, labelsOnTop: false)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .frame(height: 76)

            if port.isConnected && port.plugOrientation == nil {
                Text(tr("Ориентация штекера неизвестна — сигнальные пары не выделены."))
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            pinLegendGrid
        }
    }

    private func ovalPinRow(_ pins: [TypeCPinSpec], labelsOnTop: Bool) -> some View {
        HStack(spacing: 2.5) {
            ForEach(pins) { pin in
                VStack(spacing: 1.5) {
                    if labelsOnTop {
                        Text(pin.pinName)
                            .font(.system(size: 7.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.55))
                    }
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(pin.isActive ? pinColor(pin.role) : Color.white.opacity(0.14))
                        .frame(height: 11)
                        .overlay {
                            Text(pinShortCode(pin))
                                .font(.system(size: 6.5, weight: .bold))
                                .foregroundStyle(pin.isActive ? Color.white : Color.white.opacity(0.38))
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        }
                    if !labelsOnTop {
                        Text(pin.pinName)
                            .font(.system(size: 7.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.55))
                    }
                }
                .frame(maxWidth: .infinity)
                .help("\(pin.pinName): \(pin.signalLabel)")
            }
        }
    }

    private var pinLegendGrid: some View {
        let items: [(TypeCPinRole, String)] = [
            (.vbus, "VBUS"),
            (.cc, "CC/VC"),
            (.displayPort, "DP"),
            (.usb3, "USB3"),
            (.usb4, "USB4"),
            (.usb2, "USB2"),
            (.sbuAux, "AUX")
        ]
        return HStack(spacing: 7) {
            ForEach(items, id: \.1) { role, title in
                HStack(spacing: 3) {
                    Circle().fill(pinColor(role)).frame(width: 5, height: 5)
                    Text(title)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
    }

    private func pinShortCode(_ pin: TypeCPinSpec) -> String {
        switch pin.role {
        case .gnd: "G"
        case .vbus: "V"
        case .cc: "CC"
        case .vconn: "VC"
        case .usb2: "U2"
        case .usb3: "U3"
        case .displayPort: "DP"
        case .usb4: "U4"
        case .sbuAux: "AX"
        case .inactive: "·"
        }
    }

    private func pinColor(_ role: TypeCPinRole) -> Color {
        switch role {
        case .gnd: Color(white: 0.48)
        case .vbus: .red
        case .cc, .vconn: .orange
        case .usb2: .teal
        case .usb3: .blue
        case .displayPort: .green
        case .usb4: .indigo
        case .sbuAux: .purple
        case .inactive: Color(white: 0.35)
        }
    }

    // MARK: - Formatting Helpers

    private func portDisplayTitle(_ port: USBCPortInspection) -> String {
        switch port.portKind {
        case .hdmi: return "HDMI \(port.portNumber)"
        case .usbC: return "USB-C #\(port.portNumber)"
        case .other: return port.name
        }
    }

    private func primaryDeviceName(for port: USBCPortInspection, linkedDisplay: DisplayInspection?) -> String {
        if let display = linkedDisplay { return display.name }
        if let dpName = port.dpDisplayName, !dpName.isEmpty { return dpName }
        if !port.connectedDeviceNames.isEmpty { return port.connectedDeviceNames.joined(separator: " · ") }
        if !port.isConnected { return tr("свободен") }
        let transports = port.activeTransports.filter { $0.uppercased() != "CC" }
        return transports.isEmpty ? tr("Подключённое устройство") : transports.joined(separator: " · ")
    }

    private func secondaryBranchLabel(for port: USBCPortInspection, linkedDisplay: DisplayInspection?) -> String? {
        if let display = linkedDisplay {
            var parts = [resolutionText(display.physicalWidth, display.physicalHeight)]
            if let hz = display.activeHz { parts.append(formatHz(hz)) }
            if let link = display.linkSummary { parts.append(link) }
            return parts.joined(separator: " · ")
        }
        let nonCC = port.activeTransports.filter { $0.uppercased() != "CC" }
        if !nonCC.isEmpty {
            return nonCC.joined(separator: " · ")
        }
        return nil
    }

    private func displayBranchWarning(_ display: DisplayInspection?) -> String? {
        guard let display, display.matchedPortID != nil else { return nil }
        switch display.diagnosis {
        case let .higherModeInMacOS(currentHz, offeredHz):
            return tr("%@ · доступно %@", formatHz(currentHz), formatHz(offeredHz))
        case let .edidExceedsMacOS(edidHz, offeredHz):
            return tr("ограничено %@ (EDID %@)", formatHz(offeredHz), formatHz(edidHz))
        case .optimal, .unknown:
            return nil
        }
    }

    private func deviceSymbol(for port: USBCPortInspection, linkedDisplay: DisplayInspection?) -> String {
        if linkedDisplay != nil || port.dpMode != .none || port.portKind == .hdmi {
            return "display"
        }
        let joined = port.connectedDeviceNames.joined(separator: " ").lowercased()
        if joined.contains("ipad") { return "ipad" }
        if joined.contains("iphone") { return "iphone" }
        if joined.contains("ssd") || joined.contains("sc750") || joined.contains("nvme") || joined.contains("disk") {
            return "externaldrive"
        }
        if joined.contains("hub") || joined.contains("dock") { return "rectangle.connected.to.line.below" }
        return "cable.connector"
    }

    private func portInspectorSubtitle(_ port: USBCPortInspection, linkedDisplay: DisplayInspection?) -> String {
        var parts: [String] = []
        if linkedDisplay != nil {
            parts.append(portDisplayTitle(port))
        }
        if !port.connectedDeviceNames.isEmpty {
            parts.append(port.connectedDeviceNames.joined(separator: ", "))
        }
        if port.dpMode == .usb4Tunnel {
            parts.append(tr("DP в туннеле USB4"))
        } else if port.dpMode == .dpAltMode && port.portKind == .usbC {
            parts.append("DP Alt Mode")
        }
        return parts.isEmpty ? (port.isConnected ? tr("Активное подключение") : tr("Порт свободен")) : parts.joined(separator: " · ")
    }

    private func formatHz(_ hz: Double) -> String {
        if abs(hz - hz.rounded()) < 0.1 {
            return "\(Int(hz.rounded())) \(tr("Гц"))"
        }
        return String(format: "%.1f %@", hz, tr("Гц"))
    }

    private func dockOutcomeText(_ result: DockComparisonResult) -> String {
        switch result.outcome {
        case let .directUnlockedHigherMode(beforeHz, afterHz, whereChanged):
            let cableNote = result.cableAlsoChanged ? tr(" (кабель также менялся)") : ""
            return tr("Сейчас доступно %@ вместо %@ (изменилось: %@)%@. В обход прежней цепочки режим появился.", formatHz(afterHz), formatHz(beforeHz), whereChanged, cableNote)
        case let .baselineHadHigherMode(beforeHz, afterHz):
            return tr("В снимке A было доступно %@, сейчас — %@.", formatHz(beforeHz), formatHz(afterHz))
        case .identical:
            return tr("Максимальная частота на этом разрешении не изменилась. Переподключи монитор напрямую и нажми «Обновить».")
        case .insufficientEvidence:
            return tr("Недостаточно данных о мониторе или частоте. Запомни подключение A заново.")
        case .mismatchWarning(reason: "display"):
            return tr("Мониторы не совпадают. Запомни подключение A заново на том же мониторе.")
        case .mismatchWarning:
            return tr("Сравниваются разные разрешения — для честной проверки выстави одинаковое разрешение, HDR и VRR.")
        }
    }

    private func peripheralSubtitle(_ device: PeripheralBatteryItem) -> String {
        if !device.isConnected {
            let age = relativeAgeString(since: device.lastSeenAt)
            return device.batteryPercent != nil
                ? tr("отключено · последнее известное · %@", age)
                : tr("отключено · %@", age)
        }
        if device.batteryPercent == nil {
            return "\(device.transport) · " + tr("устройство не публикует процент заряда в IOKit")
        }
        if let changedAt = device.reportChangedAt {
            return "\(device.transport) · " + tr("отчёт обновлён %@", relativeAgeString(since: changedAt))
        }
        return "\(device.transport) · " + tr("давность измерения неизвестна")
    }

    private func relativeAgeString(since date: Date) -> String {
        let sec = max(0, Int(Date().timeIntervalSince(date)))
        if sec < 60 { return tr("%@ с назад", String(sec)) }
        let min = sec / 60
        if min < 60 { return tr("%@ мин назад", String(min)) }
        let hrs = min / 60
        return tr("%@ ч назад", String(hrs))
    }

    private func haErrorText(_ code: String) -> String {
        switch code {
        case "token_missing": tr("Добавь долгоживущий токен Home Assistant.")
        case "invalid_url": tr("Некорректный URL Home Assistant.")
        case "parse_error": tr("Датчик не вернул числовое значение в ваттах.")
        default: tr("Не удалось получить данные от Home Assistant.")
        }
    }
}

/// Tactile native hardware silhouette distinguishing MacBook, Mac mini, Mac Studio, iMac, and Mac Pro
/// at a glance in both Light and Dark Mode without external photo assets.
private struct MacDeviceSilhouette: View {
    let formFactor: MacFormFactor
    @Environment(\.colorScheme) private var colorScheme

    private var bodyGradient: LinearGradient {
        if colorScheme == .dark {
            return LinearGradient(
                colors: [Color(white: 0.56), Color(white: 0.42), Color(white: 0.34)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [Color(white: 0.94), Color(white: 0.85), Color(white: 0.77)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var edgeStroke: Color {
        colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.22)
    }

    private var recessColor: Color {
        colorScheme == .dark ? Color(white: 0.14) : Color(white: 0.24)
    }

    var body: some View {
        switch formFactor {
        case .macMini:
            macMiniView
        case .macBook:
            macBookView
        case .macStudio:
            macStudioView
        case .iMac:
            iMacView
        case .macPro:
            macProView
        case .macDesktop:
            iMacView
        }
    }

    private var macMiniView: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(bodyGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(edgeStroke, lineWidth: 0.9)
                    )
                    .overlay(alignment: .top) {
                        Capsule()
                            .fill(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.7))
                            .frame(height: 1)
                            .padding(.horizontal, 6)
                            .padding(.top, 1)
                    }

                // Front USB-C pair, audio jack, and power LED (M4 Mac mini silhouette).
                HStack(spacing: 3.5) {
                    Capsule()
                        .fill(recessColor)
                        .frame(width: 5.5, height: 2.2)
                    Capsule()
                        .fill(recessColor)
                        .frame(width: 5.5, height: 2.2)
                    Circle()
                        .fill(recessColor)
                        .frame(width: 2.5, height: 2.5)
                        .padding(.leading, 1.5)
                    Spacer()
                    Circle()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 2.4, height: 2.4)
                        .shadow(color: Color.white.opacity(0.6), radius: 1)
                }
                .padding(.horizontal, 9)
                .padding(.top, 4)
            }
            .frame(width: 68, height: 22)

            // Recessed pedestal foot.
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(recessColor.opacity(0.82))
                .frame(width: 50, height: 3.5)
                .offset(y: -0.5)
        }
    }

    private var macBookView: some View {
        VStack(spacing: 0) {
            // Open display lid with thin dark bezel and subtle notch.
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color(white: colorScheme == .dark ? 0.16 : 0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(edgeStroke, lineWidth: 1)
                    )
                // Inner glowing screen pane.
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color(white: 0.28), Color(white: 0.20)]
                                : [Color(red: 0.84, green: 0.89, blue: 0.95), Color(red: 0.72, green: 0.79, blue: 0.88)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .padding(2.8)
                // Camera notch.
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(Color(white: 0.12))
                    .frame(width: 9, height: 2.5)
                    .padding(.top, 2.5)
            }
            .frame(width: 60, height: 38)

            // Aluminum base deck with centered thumb-scoop notch.
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(
                    topLeadingRadius: 1,
                    bottomLeadingRadius: 3.5,
                    bottomTrailingRadius: 3.5,
                    topTrailingRadius: 1
                )
                .fill(bodyGradient)
                .overlay(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 1,
                        bottomLeadingRadius: 3.5,
                        bottomTrailingRadius: 3.5,
                        topTrailingRadius: 1
                    )
                    .strokeBorder(edgeStroke, lineWidth: 0.8)
                )
                Capsule()
                    .fill(recessColor.opacity(0.45))
                    .frame(width: 11, height: 1.8)
                    .padding(.top, 0.5)
            }
            .frame(width: 74, height: 5.5)
        }
    }

    private var macStudioView: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(bodyGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(edgeStroke, lineWidth: 0.9)
                    )
                HStack(spacing: 3) {
                    Capsule().fill(recessColor).frame(width: 5, height: 2)
                    Capsule().fill(recessColor).frame(width: 5, height: 2)
                    RoundedRectangle(cornerRadius: 0.8).fill(recessColor).frame(width: 9, height: 2)
                    Spacer()
                    Circle().fill(Color.white.opacity(0.9)).frame(width: 2.2, height: 2.2)
                }
                .padding(.horizontal, 8)
                .padding(.top, 15)
            }
            .frame(width: 62, height: 36)

            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(recessColor.opacity(0.8))
                .frame(width: 48, height: 3)
                .offset(y: -0.5)
        }
    }

    private var iMacView: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color(white: 0.27), Color(white: 0.19)]
                                : [Color(red: 0.84, green: 0.89, blue: 0.95), Color(red: 0.72, green: 0.79, blue: 0.88)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .padding(.horizontal, 2.5)
                    .padding(.top, 2.5)
                    .padding(.bottom, 1)
                Rectangle()
                    .fill(bodyGradient)
                    .frame(height: 6.5)
            }
            .background(Color(white: 0.14))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(edgeStroke, lineWidth: 0.9)
            )
            .frame(width: 64, height: 39)

            Rectangle()
                .fill(bodyGradient)
                .frame(width: 12, height: 7)
                .overlay(Rectangle().stroke(edgeStroke, lineWidth: 0.5))

            Capsule()
                .fill(bodyGradient)
                .frame(width: 28, height: 2.5)
                .overlay(Capsule().stroke(edgeStroke, lineWidth: 0.5))
        }
    }

    private var macProView: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(bodyGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(edgeStroke, lineWidth: 0.9)
                    )
                VStack(spacing: 4) {
                    ForEach(0..<5, id: \.self) { _ in
                        HStack(spacing: 4) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle()
                                    .fill(recessColor.opacity(0.32))
                                    .frame(width: 2.5, height: 2.5)
                            }
                        }
                    }
                }
            }
            .frame(width: 30, height: 42)
            HStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 1).fill(recessColor).frame(width: 3, height: 3.5)
                RoundedRectangle(cornerRadius: 1).fill(recessColor).frame(width: 3, height: 3.5)
            }
        }
    }
}

/// Minimalist external display silhouette paired with Mac mini / MacBook in the desk scene.
private struct ExternalMonitorSilhouette: View {
    let screenSize: CGSize
    let stemSize: CGSize
    let footWidth: CGFloat
    let isHighlighted: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var standGradient: LinearGradient {
        if colorScheme == .dark {
            return LinearGradient(
                colors: [Color(white: 0.54), Color(white: 0.36)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [Color(white: 0.88), Color(white: 0.74)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var bezelStroke: Color {
        if isHighlighted {
            return Color.accentColor.opacity(0.75)
        }
        return colorScheme == .dark ? Color.white.opacity(0.24) : Color.black.opacity(0.24)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(Color(white: colorScheme == .dark ? 0.14 : 0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .strokeBorder(bezelStroke, lineWidth: isHighlighted ? 1.25 : 0.9)
                    )
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color(white: 0.28), Color(white: 0.19)]
                                : [Color(red: 0.84, green: 0.89, blue: 0.96), Color(red: 0.71, green: 0.78, blue: 0.88)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .padding(2.2)
            }
            .frame(width: screenSize.width, height: screenSize.height)

            Rectangle()
                .fill(standGradient)
                .frame(width: stemSize.width, height: stemSize.height)

            Capsule()
                .fill(standGradient)
                .frame(width: footWidth, height: 2.2)
                .overlay(
                    Capsule()
                        .stroke(colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.18), lineWidth: 0.5)
                )
        }
    }
}
