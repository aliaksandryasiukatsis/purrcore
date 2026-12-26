import Accessibility
import Charts
import PurrCoreCore
import SwiftUI

extension DashboardSection {
    var title: String {
        switch self {
        case .overview: tr("Обзор")
        case .hardware: tr("Оборудование")
        case .services: tr("Службы и туннели")
        case .cpu: tr("Процессор")
        case .memory: tr("Память")
        case .network: tr("Сеть")
        case .disk: tr("Диск")
        case .usage: tr("Время")
        case .tasks: tr("Задачи")
        }
    }

    var symbol: String {
        switch self {
        case .overview: "chart.xyaxis.line"
        case .hardware: "cable.connector.horizontal"
        case .services: "network"
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .network: "arrow.up.arrow.down"
        case .disk: "internaldrive"
        case .usage: "clock.arrow.circlepath"
        case .tasks: "flag.checkered"
        }
    }
}

private enum ProcessScope: String, CaseIterable, Identifiable {
    case live
    case history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .live: tr("Сейчас")
        case .history: tr("За период")
        }
    }
}

struct DashboardView: View {
    @ObservedObject var model: AppModel
    @AppStorage(AppDefaults.appLanguage) private var appLanguage = AppLanguage.system.rawValue
    @State private var selection: DashboardSection?

    init(model: AppModel, initialSection: DashboardSection = .overview) {
        self.model = model
        _selection = State(initialValue: initialSection)
    }

    private var activeSection: DashboardSection {
        selection ?? .overview
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(DashboardSection.allCases) { section in
                    Label(section.title, systemImage: section.symbol)
                        .tag(section)
                }
            }
            .navigationTitle("PurrCore")
            .navigationSplitViewColumnWidth(min: 175, ideal: 200, max: 225)
        } detail: {
            VStack(spacing: 0) {
                if activeSection != .services {
                    dashboardToolbar
                    Divider()
                }
                ProcessWatchStrip(model: model)
                if model.hasChartConsumer, let error = model.error(for: .charts) {
                    Label(tr("Не удалось загрузить историю ресурсов: %@", error), systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 10)
                }
                detail(for: activeSection)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 880, minHeight: 600)
        .environmentObject(model)
        .id(appLanguage)
        .onAppear {
            if let requested = model.requestedDashboardSection {
                selection = requested
                model.requestedDashboardSection = nil
            }
        }
        .onChange(of: activeSection, initial: true) { _, section in
            model.networkServices.setServicesContext(selected: section == .services)
            model.setDashboardContext(section: section)
        }
        .onChange(of: model.requestedDashboardSection) { _, newSection in
            if let newSection {
                selection = newSection
                model.requestedDashboardSection = nil
            }
        }
    }

    private var dashboardToolbar: some View {
        HStack(spacing: 10) {
            Text(activeSection.title)
                .font(.system(size: 15.5, weight: .semibold))
                .fixedSize()

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 14)

            Text(toolbarSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 12)

            if activeSection == .hardware {
                Button {
                    model.refreshHardware(force: true)
                } label: {
                    if model.hardwareLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label(tr("Обновить"), systemImage: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
                .disabled(model.hardwareLoading)
            } else if activeSection != .usage {
                Picker(tr("Период"), selection: $model.selectedRange) {
                    ForEach(HistoryRange.allCases) { range in
                        Text(tr(range.title)).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 186)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 50)
    }

    private var toolbarSubtitle: String {
        switch activeSection {
        case .hardware:
            tr("Дисплеи, порты, периферия и питание без root")
        case .usage:
            tr("Фактическое время работы без сна и выключений")
        default:
            tr("История хранится локально 7 дней")
        }
    }

    @ViewBuilder
    private func detail(for section: DashboardSection) -> some View {
        switch section {
        case .overview:
            OverviewDashboard(model: model)
        case .hardware:
            HardwareDashboard(model: model)
        case .services:
            NetworkServicesView(model: model.networkServices)
        case .cpu:
            ProcessorDashboard(model: model)
        case .memory:
            MemoryDashboard(model: model)
        case .network:
            ThroughputDashboard(model: model, kind: .network)
        case .disk:
            ThroughputDashboard(model: model, kind: .disk)
        case .usage:
            UsageDashboard(model: model)
        case .tasks:
            TaskDashboard(model: model)
        }
    }
}

private struct LedgerItem: Identifiable {
    let id = UUID()
    let title: String
    let value: String
    var subtitle: String? = nil
    var accentColor: Color? = nil
}

private struct LedgerStripCard: View {
    let items: [LedgerItem]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(item.value)
                        .font(.system(size: 21, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if let subtitle = item.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) {
                    if let accent = item.accentColor {
                        Rectangle()
                            .fill(accent)
                            .frame(height: 2)
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.82))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }
}

private extension SystemSnapshot {
    func processLoad(_ sample: ProcessGroupSample) -> String {
        hasMultipleThreadsPerCore ? MetricFormat.percent(sample.cpuPercent) : MetricFormat.processCPU(sample, totalCores: coreCount)
    }

    @ViewBuilder
    func loadStrip(compact: Bool) -> some View {
        let strip = CoreLoadStrip(perCoreCPU: perCoreCPU, coreClusters: coreClusters, coreCount: coreCount, compact: compact)
        if let threadSummary {
            let label = threadSummary + " · " + tr("Активных потоков: %@", String(busyCoreCount()))
            strip.accessibilityLabel(label).help(label)
        } else {
            strip
        }
    }

    var threadSummary: String? {
        guard hasMultipleThreadsPerCore, let physicalCoreCount else { return nil }
        return tr("Ядра: %@ · потоки: %@", String(physicalCoreCount), String(coreCount))
    }
}

private struct OverviewDashboard: View {
    @ObservedObject var model: AppModel

    private var memoryDetail: String {
        let base = tr(
            "из %@ · давление %@",
            String(describing: MetricFormat.bytes(model.snapshot.memory.totalBytes)),
            String(describing: MetricFormat.pressure(model.snapshot.memory.pressure))
        )
        guard model.snapshot.availability.memory else { return "—" }
        guard model.snapshot.availability.swap, model.snapshot.memory.swapUsedBytes > 0 else { return base }
        return "\(base) · Swap \(MetricFormat.shortBytes(model.snapshot.memory.swapUsedBytes))"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if let error = model.error(for: .usage) {
                    UsageUnavailableCard(message: error)
                } else {
                    UsageOverviewCard(report: model.usageReport, showBattery: model.hasInternalBattery)
                }

                MetricHistoryCard(
                    title: tr("Процессор"),
                    value: model.snapshot.availability.cpu ? MetricFormat.percent(model.snapshot.cpuPercent) : "—",
                    detail: model.snapshot.threadSummary ?? tr("доля от всего Mac"),
                    color: .blue,
                    trace: model.chartSeries.cpu,
                    extraHeader: {
                        model.snapshot.loadStrip(compact: true)
                    }
                )

                if let gpu = model.snapshot.gpuPercent {
                    MetricHistoryCard(
                        title: tr("Графика (GPU)"),
                        value: MetricFormat.percent(gpu),
                        detail: tr("аппаратное ускорение"),
                        color: .indigo,
                        trace: model.chartSeries.gpu
                    )
                } else {
                    Text(tr("Драйвер GPU не передаёт загрузку"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                MetricHistoryCard(
                    title: tr("Память"),
                    value: model.snapshot.availability.memory ? MetricFormat.bytes(model.snapshot.memory.usedBytes) : "—",
                    detail: memoryDetail,
                    color: .blue,
                    trace: model.chartSeries.memory
                )

                MetricHistoryCard(
                    title: tr("Сеть"),
                    value: model.snapshot.availability.network ? "↓ \(MetricFormat.compactRate(model.snapshot.network.downloadBytesPerSecond))" : "—",
                    detail: model.snapshot.availability.network ? "↑ \(MetricFormat.compactRate(model.snapshot.network.uploadBytesPerSecond))" : "—",
                    color: .teal,
                    trace: model.chartSeries.network
                )

                MetricHistoryCard(
                    title: tr("Диск"),
                    value: model.snapshot.availability.disk ? tr("чтение %@", MetricFormat.compactRate(model.snapshot.disk.downloadBytesPerSecond)) : "—",
                    detail: model.snapshot.availability.disk ? tr("запись %@", MetricFormat.compactRate(model.snapshot.disk.uploadBytesPerSecond)) : "—",
                    color: .orange,
                    trace: model.chartSeries.disk
                )

                HStack(alignment: .top, spacing: 12) {
                    ConsumerList(
                        title: tr("Больше всего процессора"),
                        samples: Array(model.snapshot.processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(6)),
                        isLive: true,
                        onProcessActionCompleted: { model.requestImmediateProcessRefresh() },
                        value: { model.snapshot.processLoad($0) }
                    )
                    ConsumerList(
                        title: tr("Больше всего памяти"),
                        samples: Array(model.snapshot.processes.sorted { $0.residentBytes > $1.residentBytes }.prefix(6)),
                        isLive: true,
                        onProcessActionCompleted: { model.requestImmediateProcessRefresh() },
                        value: { MetricFormat.bytes($0.residentBytes) }
                    )
                }
            }
            .padding(18)
        }
    }
}

private struct UsageDashboard: View {
    @ObservedObject var model: AppModel

    private var shownBatterySession: BatterySessionRecord? {
        model.usageReport.currentBatterySession ?? model.usageReport.latestBatterySession
    }

    private var maximumHours: Double {
        max(model.usageReport.daily.map { $0.awakeSeconds / 3_600 }.max() ?? 0, 1)
    }

    private var ledgerItems: [LedgerItem] {
        var items = [
            LedgerItem(
                title: tr("Сегодня без сна"),
                value: MetricFormat.duration(model.usageReport.todayAwakeSeconds),
                subtitle: tr("сон и выключение не входят")
            )
        ]
        if model.hasInternalBattery {
            items.append(
                LedgerItem(
                    title: model.usageReport.currentBatterySession == nil ? tr("Последний разряд") : tr("Этот разряд"),
                    value: shownBatterySession.map { MetricFormat.duration($0.awakeSeconds) } ?? "—",
                    subtitle: batterySessionSubtitle
                )
            )
            items.append(
                LedgerItem(
                    title: tr("Оценка 0–100%"),
                    value: model.usageReport.fullChargeEstimate.map { "≈ " + MetricFormat.duration($0.seconds) } ?? "—",
                    subtitle: estimateSubtitle
                )
            )
        }
        return items
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let error = model.error(for: .usage) {
                    UsageUnavailableCard(message: error)
                } else {
                    LedgerStripCard(items: ledgerItems)
                }
                SleepAssertionsCard()
                if model.error(for: .usage) == nil {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tr("Последние 7 дней"))
                                    .font(.system(size: 14, weight: .semibold))
                                Text(model.hasInternalBattery
                                    ? tr("Фактическое бодрствование и его часть от батареи")
                                    : tr("Фактическое время работы без сна и выключений"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.hasInternalBattery {
                                HStack(spacing: 12) {
                                    UsageLegend(label: tr("Всего"), color: .blue)
                                    UsageLegend(label: tr("От батареи"), color: .teal)
                                }
                            }
                        }

                        Chart(model.usageReport.daily) { point in
                            if model.hasInternalBattery {
                                BarMark(
                                    x: .value(tr("День"), point.day, unit: .day),
                                    y: .value(tr("Часы"), point.awakeSeconds / 3_600)
                                )
                                .position(by: .value(tr("Тип"), tr("Всего")))
                                .foregroundStyle(.blue.opacity(0.85))
                                .cornerRadius(3)

                                BarMark(
                                    x: .value(tr("День"), point.day, unit: .day),
                                    y: .value(tr("Часы"), point.batteryAwakeSeconds / 3_600)
                                )
                                .position(by: .value(tr("Тип"), tr("От батареи")))
                                .foregroundStyle(.teal.opacity(0.85))
                                .cornerRadius(3)
                            } else {
                                BarMark(
                                    x: .value(tr("День"), point.day, unit: .day),
                                    y: .value(tr("Часы"), point.awakeSeconds / 3_600)
                                )
                                .foregroundStyle(.blue.opacity(0.85))
                                .cornerRadius(3)
                            }
                        }
                        .chartYScale(domain: 0...(maximumHours * 1.15))
                        .chartYAxis {
                            AxisMarks(position: .leading) { value in
                                AxisGridLine().foregroundStyle(.secondary.opacity(0.14))
                                AxisValueLabel {
                                    if let hours = value.as(Double.self) {
                                        Text(tr("%@ ч", String(describing: hours.formatted(.number.precision(.fractionLength(0...1))))))
                                            .font(.caption2)
                                            .monospacedDigit()
                                    }
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: .stride(by: .day)) { _ in
                                AxisValueLabel(format: .dateTime.weekday(.abbreviated))
                            }
                        }
                        .frame(height: 270)
                    }
                    .cardStyle()

                    Label(
                        tr("Учёт начинается с первого запуска PurrCore на этом Mac. Разрывы наблюдения длиннее 5 секунд считаются сном, выключением или временем без приложения и не добавляются."),
                        systemImage: "checkmark.shield"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardStyle(padding: 12)
                }
            }
            .padding(18)
        }
    }

    private var batterySessionSubtitle: String {
        guard let session = shownBatterySession else { return tr("данные появятся после работы от батареи") }
        let percentRange = "\(Int(session.startPercent.rounded())) → \(Int(session.endPercent.rounded()))%"
        if model.usageReport.currentBatterySession != nil {
            return session.startBoundaryKnown
                ? tr("%@ · с отключения от сети", String(describing: percentRange))
                : tr("%@ · с запуска наблюдения", String(describing: percentRange))
        }
        return tr("%@ · завершённая сессия", String(describing: percentRange))
    }

    private var estimateSubtitle: String {
        guard let estimate = model.usageReport.fullChargeEstimate else {
            return tr("появится после 2 наблюдаемых разрядов")
        }
        return tr("по %@ последним разрядам", String(describing: estimate.sessionCount))
    }
}

private struct SleepAssertionsCard: View {
    @State private var owners: [SleepAssertionOwner]?
    @State private var loading = true
    @State private var refreshID = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("Запросы на бодрствование")).font(.headline)
                Spacer()
                if loading {
                    ProgressView().controlSize(.mini).accessibilityLabel(tr("Проверяю запреты сна"))
                }
                Button { refreshID += 1 } label: {
                    Label(tr("Обновить"), systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(loading)
                .accessibilityLabel(tr("Обновить список запретов сна"))
            }
            if let owners {
                if owners.isEmpty {
                    Text(tr("У видимых процессов нет активных запросов."))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ownerRow(.preventsSystemSleep, title: tr("Не усыплять Mac"))
                    ownerRow(.preventsDisplaySleep, title: tr("Не гасить экран"))
                }
                Text(tr("Запросы на момент проверки. При работе от батареи macOS может их игнорировать."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if !loading {
                Text(tr("Не удалось получить сведения о запретах сна.")).font(.callout).foregroundStyle(.secondary)
            }
        }
        .cardStyle()
        .task(id: refreshID) {
            loading = true
            let result = await Task.detached(priority: .userInitiated) { PowerAssertionsInspector.inspect() }.value
            guard !Task.isCancelled else { return }
            owners = result
            loading = false
        }
    }

    private func ownerRow(_ kind: SleepAssertionKind, title: String) -> some View {
        let names = Set((owners ?? []).filter { $0.kinds.contains(kind) }.map { tr($0.displayName) }).sorted()
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(names.isEmpty ? "—" : names.joined(separator: ", "))
                .multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

private struct UsageOverviewCard: View {
    let report: UsageReport
    let showBattery: Bool

    private var batterySession: BatterySessionRecord? {
        report.currentBatterySession ?? report.latestBatterySession
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(tr("Время работы"), systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Text(tr("сон и выключение исключены"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 24) {
                UsageOverviewValue(
                    label: tr("Сегодня"),
                    value: MetricFormat.duration(report.todayAwakeSeconds)
                )
                if showBattery {
                    UsageOverviewValue(
                        label: report.currentBatterySession == nil ? tr("Последний разряд") : tr("Этот разряд"),
                        value: batterySession.map { MetricFormat.duration($0.awakeSeconds) } ?? "—"
                    )
                    UsageOverviewValue(
                        label: "0–100%",
                        value: report.fullChargeEstimate.map { "≈ " + MetricFormat.duration($0.seconds) } ?? "—"
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }
}

private struct UsageUnavailableCard: View {
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(tr("Учёт времени недоступен"), systemImage: "exclamationmark.triangle")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }
}

private struct UsageOverviewValue: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageLegend: View {
    let label: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ProcessorDashboard: View {
    @State private var powerLimit: Int?
    @ObservedObject var model: AppModel
    @State private var scope: ProcessScope = .live

    private var displayedProcesses: [ProcessGroupSample] {
        switch scope {
        case .live:
            model.snapshot.processes.sorted { $0.cpuPercent > $1.cpuPercent }
        case .history:
            model.historicalCPUProcessGroups
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("Общая загрузка"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(model.snapshot.availability.cpu ? MetricFormat.percent(model.snapshot.cpuPercent) : "—")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                        Text(tr("Кошка ускоряется вместе с этой величиной · доля от всего Mac"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        Text(model.snapshot.threadSummary ?? tr("Загрузка по ядрам"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        model.snapshot.loadStrip(compact: false)
                    }
                }
                .cardStyle()

                if let powerLimit {
                    Text(tr("macOS ограничила доступный бюджет CPU до %@%", String(powerLimit)))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if model.snapshot.gpuPercent == nil {
                    Text(tr("Драйвер GPU не передаёт загрузку"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LargeHistoryChart(
                    trace: model.chartSeries.cpu,
                    color: .blue
                )

                ConsumerList(
                    title: tr("Понятные группы процессов"),
                    subtitle: scope == .history
                        ? tr("Средняя доля CPU за выбранный период (%@)", tr(model.selectedRange.title))
                        : nil,
                    emptyText: scope == .history && !model.isLoading(.historicalCPU)
                        ? model.error(for: .historicalCPU) ?? tr("За выбранный период пока нет сохранённых срезов процессов.")
                        : tr("Собираю подробный срез…"),
                    samples: displayedProcesses,
                    isLive: scope == .live,
                    onProcessActionCompleted: { model.requestImmediateProcessRefresh() },
                    value: { model.snapshot.processLoad($0) },
                    headerAccessory: {
                        Picker(tr("Режим"), selection: $scope) {
                            ForEach(ProcessScope.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .labelsHidden()
                        .frame(width: 180)
                    }
                )
            }
            .padding(18)
        }
        .task {
            powerLimit = nil
            for await limit in CPUPowerLimitInspector.updates() {
                if Task.isCancelled { break }
                powerLimit = limit
            }
        }
        .onChange(of: scope, initial: true) { _, value in
            model.setHistoricalProcesses(value == .history, section: .cpu)
        }
    }
}

private struct MemoryDashboard: View {
    @ObservedObject var model: AppModel
    @State private var scope: ProcessScope = .live

    private var measured: MemorySnapshot? {
        model.snapshot.availability.memory ? model.snapshot.memory : nil
    }

    private var swapActivity: String {
        let memory = model.snapshot.memory
        guard model.snapshot.availability.memory, memory.hasSwapRate else { return tr("Скорость обмена недоступна") }
        if memory.swapInBytesPerSecond == 0, memory.swapOutBytesPerSecond == 0 {
            return tr("Изменений счётчиков не замечено")
        }
        return tr("Из Swap: %@ · В Swap: %@", MetricFormat.compactRate(memory.swapInBytesPerSecond),
                  MetricFormat.compactRate(memory.swapOutBytesPerSecond))
    }

    private var displayedProcesses: [ProcessGroupSample] {
        switch scope {
        case .live:
            model.snapshot.processes.sorted { $0.residentBytes > $1.residentBytes }
        case .history:
            model.historicalMemoryProcessGroups
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(tr("Использовано"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(model.snapshot.availability.memory ? MetricFormat.bytes(model.snapshot.memory.usedBytes) : "—")
                                    .font(.system(size: 26, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .monospacedDigit()
                                Text(tr("из %@", String(describing: MetricFormat.bytes(model.snapshot.memory.totalBytes))))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        Spacer()
                        HStack(spacing: 6) {
                            if let measured {
                                Circle()
                                    .fill(MetricFormat.pressureColor(measured.pressure))
                                    .frame(width: 7, height: 7)
                            }
                            Text(tr("Давление: %@", measured.map { MetricFormat.pressure($0.pressure) } ?? "—"))
                                .font(.callout.weight(.medium))
                                .foregroundStyle(measured.map { $0.pressure == .normal ? Color.secondary
                                    : MetricFormat.pressureColor($0.pressure) } ?? .secondary)
                        }
                    }

                    MemoryBar(memory: model.snapshot.memory)
                        .frame(height: 8)
                        .opacity(measured == nil ? 0 : 1)
                        .accessibilityHidden(measured == nil)

                    HStack(spacing: 0) {
                        MemoryLegend(label: tr("Приложения"), value: measured?.appBytes, color: .blue)
                        MemoryLegendDivider()
                        MemoryLegend(label: tr("Связанная"), value: measured?.wiredBytes, color: .orange)
                        MemoryLegendDivider()
                        MemoryLegend(label: tr("Сжатая"), value: measured?.compressedBytes, color: .teal)
                        MemoryLegendDivider()
                        MemoryLegend(label: tr("Кэш"), value: measured?.cachedBytes, color: .secondary)
                        MemoryLegendDivider()
                        MemoryLegend(label: tr("Занято в Swap"), value: model.snapshot.availability.swap ? model.snapshot.memory.swapUsedBytes : nil, color: .secondary)
                    }
                    .background(Color.primary.opacity(0.03))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(tr("Обмен со Swap сейчас")).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Text(swapActivity).monospacedDigit()
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
                .cardStyle()

                LargeHistoryChart(
                    title: tr("История памяти"),
                    trace: model.chartSeries.memory,
                    color: .blue
                )

                LargeHistoryChart(
                    title: tr("История Swap"),
                    trailingText: model.snapshot.availability.swap ? MetricFormat.bytes(model.snapshot.memory.swapUsedBytes) : "—",
                    trace: model.chartSeries.swap,
                    color: .orange,
                    height: 165
                )

                ConsumerList(
                    title: tr("Кто занимает память"),
                    subtitle: scope == .history
                        ? tr("Пик физической памяти за выбранный период (%@)", tr(model.selectedRange.title))
                        : tr("Физическая память (как в Мониторинге системы)"),
                    emptyText: scope == .history && !model.isLoading(.historicalMemory)
                        ? model.error(for: .historicalMemory) ?? tr("За выбранный период пока нет сохранённых срезов процессов.")
                        : tr("Собираю подробный срез…"),
                    samples: displayedProcesses,
                    isLive: scope == .live,
                    onProcessActionCompleted: { model.requestImmediateProcessRefresh() },
                    value: { MetricFormat.bytes($0.residentBytes) },
                    headerAccessory: {
                        Picker(tr("Режим"), selection: $scope) {
                            ForEach(ProcessScope.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .labelsHidden()
                        .frame(width: 180)
                    }
                )
            }
            .padding(18)
        }
        .onChange(of: scope, initial: true) { _, value in
            model.setHistoricalProcesses(value == .history, section: .memory)
        }
    }
}

private enum ThroughputKind {
    case network
    case disk
}

private struct ThroughputDashboard: View {
    @ObservedObject var model: AppModel
    let kind: ThroughputKind

    private var available: Bool {
        kind == .network ? model.snapshot.availability.network : model.snapshot.availability.disk
    }

    private var read: Double {
        kind == .network ? model.snapshot.network.downloadBytesPerSecond : model.snapshot.disk.downloadBytesPerSecond
    }

    private var write: Double {
        kind == .network ? model.snapshot.network.uploadBytesPerSecond : model.snapshot.disk.uploadBytesPerSecond
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                LedgerStripCard(items: [
                    LedgerItem(
                        title: kind == .network ? tr("Получение") : tr("Чтение"),
                        value: available ? MetricFormat.compactRate(read) : "—",
                        subtitle: tr("текущая скорость")
                    ),
                    LedgerItem(
                        title: kind == .network ? tr("Отправка") : tr("Запись"),
                        value: available ? MetricFormat.compactRate(write) : "—",
                        subtitle: tr("текущая скорость")
                    )
                ])
                LargeHistoryChart(
                    trace: kind == .network ? model.chartSeries.network : model.chartSeries.disk,
                    color: kind == .network ? .teal : .orange
                )
            }
            .padding(18)
        }
    }
}

private struct TaskDashboard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(tr("Метки задач"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(tr("PurrCore хранит только начало/конец задачи и её подпись. Содержимое MemPalace и команд не копируется."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardStyle()

                if let error = model.error(for: .taskMarkers) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .cardStyle()
                } else if model.taskMarkers.isEmpty && model.isLoading(.taskMarkers) {
                    ProgressView(tr("Собираю подробный срез…"))
                        .frame(maxWidth: .infinity, minHeight: 280)
                } else if model.taskMarkers.isEmpty {
                    ContentUnavailableView(
                        tr("Пока нет меток"),
                        systemImage: "flag",
                        description: Text(tr("Их можно добавить через purrcorectl из MemPalace или другого рабочего процесса."))
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                } else {
                    VStack(spacing: 0) {
                        ForEach(model.taskMarkers.reversed()) { marker in
                            TaskMarkerRow(marker: marker, history: model.taskHistory)
                            if marker.id != model.taskMarkers.first?.id { Divider() }
                        }
                    }
                    .cardStyle(padding: 8)
                }
            }
            .padding(18)
        }
    }
}

private struct MetricHistoryCard<ExtraHeader: View>: View {
    let title: String
    let value: String
    let detail: String
    let color: Color
    let trace: HistorySeries.Trace
    let extraHeader: ExtraHeader

    init(
        title: String,
        value: String,
        detail: String,
        color: Color,
        trace: HistorySeries.Trace,
        @ViewBuilder extraHeader: () -> ExtraHeader
    ) {
        self.title = title
        self.value = value
        self.detail = detail
        self.color = color
        self.trace = trace
        self.extraHeader = extraHeader()
    }

    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 18, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                extraHeader
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            .frame(width: 256, alignment: .leading)

            if !trace.points.isEmpty {
                HistoryPlot(trace: trace, color: color, compact: true)
                    .equatable()
                    .frame(height: 68)
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity)
        .cardStyle(padding: 14)
    }
}

private extension MetricHistoryCard where ExtraHeader == EmptyView {
    init(
        title: String,
        value: String,
        detail: String,
        color: Color,
        trace: HistorySeries.Trace
    ) {
        self.init(
            title: title,
            value: value,
            detail: detail,
            color: color,
            trace: trace,
            extraHeader: { EmptyView() }
        )
    }
}

private extension HistorySeries.Metric {
    func formatted(_ value: Double) -> String {
        switch unit {
        case .percent: MetricFormat.percent(value)
        case .bytes: MetricFormat.shortBytes(UInt64(max(value, 0)))
        case .rate: MetricFormat.compactRate(value)
        }
    }
}

private struct HistoryPlot: View, Equatable {
    let trace: HistorySeries.Trace
    let color: Color
    let compact: Bool

    var body: some View {
        let time = tr("Время")
        let metric = trace.metric
        let name = tr(metric.rawValue)
        let gradient = LinearGradient(colors: [color.opacity(compact ? 0.24 : 0.22), color.opacity(0.01)],
                                      startPoint: .top, endPoint: .bottom)
        let stroke = StrokeStyle(lineWidth: compact ? 1.5 : 1.8)
        let chart = plotChart(time: time, name: name, gradient: gradient, stroke: stroke)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(trace.points.last.map { metric.formatted($0.value) } ?? "—")
            .accessibilityChartDescriptor(Descriptor(trace: trace, name: name, time: time))

        if compact {
            chart.chartXAxis(.hidden).chartYAxis(.hidden)
        } else {
            let detailed = chart.chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.14))
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text(metric.formatted(number)).font(.caption2).monospacedDigit()
                        }
                    }
                }
            }
            if metric.unit == .percent {
                detailed.chartYScale(domain: 0...100)
            } else {
                detailed
            }
        }
    }

    @ViewBuilder
    private func plotChart(time: String, name: String, gradient: LinearGradient, stroke: StrokeStyle) -> some View {
        if #available(macOS 15.0, *) {
            Chart {
                AreaPlot(trace.points, x: .value(time, \.timestamp), y: .value(name, \.value),
                         series: .value(name, \.segment), stacking: .unstacked)
                    .foregroundStyle(gradient)
                LinePlot(trace.points, x: .value(time, \.timestamp), y: .value(name, \.value),
                         series: .value(name, \.segment))
                    .foregroundStyle(color)
                    .lineStyle(stroke)
                ForEach(trace.isolatedPoints) { point in
                    PointMark(x: .value(time, point.timestamp), y: .value(name, point.value))
                        .symbolSize(12)
                        .foregroundStyle(color)
                }
            }
        } else {
            Chart {
                ForEach(trace.points) { point in
                    AreaMark(x: .value(time, point.timestamp), y: .value(name, point.value),
                             series: .value(name, point.segment), stacking: .unstacked)
                        .foregroundStyle(gradient)
                    LineMark(x: .value(time, point.timestamp), y: .value(name, point.value),
                             series: .value(name, point.segment))
                        .foregroundStyle(color)
                        .lineStyle(stroke)
                }
                ForEach(trace.isolatedPoints) { point in
                    PointMark(x: .value(time, point.timestamp), y: .value(name, point.value))
                        .symbolSize(12)
                        .foregroundStyle(color)
                }
            }
        }
    }

    // Build audio-graph data only when requested, with the same gaps as the marks.
    private struct Descriptor: AXChartDescriptorRepresentable {
        let trace: HistorySeries.Trace
        let name: String
        let time: String

        func makeChartDescriptor() -> AXChartDescriptor {
            let start = trace.points.first?.timestamp.timeIntervalSince1970 ?? 0
            let end = max(start + 1, trace.points.last?.timestamp.timeIntervalSince1970 ?? 0)
            let upper = trace.metric.unit == .percent ? 100 : max(1, trace.points.lazy.map(\.value).max() ?? 0)
            let x = AXNumericDataAxisDescriptor(title: time, range: start...end, gridlinePositions: []) {
                Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .standard)
            }
            let y = AXNumericDataAxisDescriptor(title: name, range: 0...upper, gridlinePositions: [],
                                                valueDescriptionProvider: trace.metric.formatted)
            let groups = Dictionary(grouping: trace.points, by: \.segment)
            let series = groups.keys.sorted().map { key in
                let points = groups[key, default: []]
                return AXDataSeriesDescriptor(name: name, isContinuous: points.count > 1, dataPoints: points.map {
                    AXDataPoint(x: $0.timestamp.timeIntervalSince1970, y: $0.value)
                })
            }
            return AXChartDescriptor(title: name, xAxis: x, yAxis: y, series: series)
        }
    }
}

private struct LargeHistoryChart: View {
    var title: String? = nil
    var trailingText: String? = nil
    let trace: HistorySeries.Trace
    let color: Color
    var height: CGFloat = 250

    var body: some View {
        if !trace.points.isEmpty || trailingText != nil { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if title != nil || trailingText != nil {
                HStack {
                    if let title {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                    }
                    Spacer()
                    if let trailingText {
                        Text(trailingText)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            if !trace.points.isEmpty {
                HistoryPlot(trace: trace, color: color, compact: false)
                    .equatable()
                    .frame(height: height)
            }
        }
        .cardStyle()
    }

}

private struct ConsumerList<HeaderAccessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var emptyText: String = tr("Собираю подробный срез…")
    let samples: [ProcessGroupSample]
    var isLive: Bool = false
    var onProcessActionCompleted: (() -> Void)? = nil
    let value: (ProcessGroupSample) -> String
    let headerAccessory: HeaderAccessory

    init(
        title: String,
        subtitle: String? = nil,
        emptyText: String = tr("Собираю подробный срез…"),
        samples: [ProcessGroupSample],
        isLive: Bool = false,
        onProcessActionCompleted: (() -> Void)? = nil,
        value: @escaping (ProcessGroupSample) -> String,
        @ViewBuilder headerAccessory: () -> HeaderAccessory
    ) {
        self.title = title
        self.subtitle = subtitle
        self.emptyText = emptyText
        self.samples = samples
        self.isLive = isLive
        self.onProcessActionCompleted = onProcessActionCompleted
        self.value = value
        self.headerAccessory = headerAccessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                headerAccessory
            }
            if samples.isEmpty {
                Text(emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 14)
            } else {
                VStack(spacing: 2) {
                    ForEach(samples) { sample in
                        DashboardConsumerRow(
                            sample: sample,
                            formattedValue: value(sample),
                            isLive: isLive,
                            onProcessActionCompleted: onProcessActionCompleted
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
    }
}

private struct DashboardConsumerRow: View {
    let sample: ProcessGroupSample
    let formattedValue: String
    let isLive: Bool
    let onProcessActionCompleted: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: sample.category.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(sample.category.color.opacity(0.85))
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(tr(sample.displayName))
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(tr(sample.explanation) + (sample.processCount > 1 ? tr(" · %@ процессов", String(describing: sample.processCount)) : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if isLive {
                Menu {
                    ProcessActionMenuItems(process: sample, onCompleted: onProcessActionCompleted)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 20, height: 20)
                .opacity(isHovered ? 0.95 : 0.24)
                .help(tr("Действия с процессом"))
            }

            Text(formattedValue)
                .font(.system(size: 12.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isHovered && isLive ? Color.primary.opacity(0.045) : .clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            if isLive {
                ProcessActionMenuItems(process: sample, onCompleted: onProcessActionCompleted)
            }
        }
    }
}

private extension ConsumerList where HeaderAccessory == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        emptyText: String = tr("Собираю подробный срез…"),
        samples: [ProcessGroupSample],
        isLive: Bool = false,
        onProcessActionCompleted: (() -> Void)? = nil,
        value: @escaping (ProcessGroupSample) -> String
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            emptyText: emptyText,
            samples: samples,
            isLive: isLive,
            onProcessActionCompleted: onProcessActionCompleted,
            value: value,
            headerAccessory: { EmptyView() }
        )
    }
}

private struct MemoryLegendDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(width: 1)
    }
}

private struct MemoryLegend: View {
    let label: String
    let value: UInt64?
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value.map(MetricFormat.bytes) ?? "—")
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TaskMarkerRow: View {
    let marker: TaskMarker
    let history: [HistoryPoint]

    private var nearestPoint: HistoryPoint? {
        guard let first = history.first, let last = history.last,
              first.timestamp <= marker.timestamp, marker.timestamp <= last.timestamp else { return nil }
        return history.min {
            abs($0.timestamp.timeIntervalSince(marker.timestamp)) < abs($1.timestamp.timeIntervalSince(marker.timestamp))
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: marker.kind == .begin ? "play.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(marker.kind == .begin ? .blue : .green)
            VStack(alignment: .leading, spacing: 2) {
                Text(marker.label)
                    .font(.system(size: 13, weight: .medium))
                Text("\(marker.source) · \(marker.timestamp.formatted(date: .abbreviated, time: .standard))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let nearestPoint {
                Text(nearestPoint.availability.cpu ? "CPU \(MetricFormat.percent(nearestPoint.cpuPercent))" : "CPU —")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(nearestPoint.availability.memory ? MetricFormat.bytes(nearestPoint.memoryUsedBytes) : "—")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
            }
        }
        .padding(10)
    }
}

private extension View {
    func cardStyle(padding: CGFloat = 15) -> some View {
        self
            .padding(padding)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.82))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            }
    }
}
