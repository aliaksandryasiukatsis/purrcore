import AppKit
import Darwin
import PurrCoreCore
import SwiftUI

struct NetworkServicesView: View {
    @ObservedObject var model: NetworkServicesState
    @State private var filter = ServiceFilter.all
    @State private var sort = ServiceSort.traffic
    @State private var query = ""
    @State private var selection: ServiceSelection?
    @State private var confirmation: ServiceProcess?
    @State private var actionMessage: String?

    private var snapshot: NetworkServicesSnapshot? { model.snapshot }

    var body: some View {
        VStack(spacing: 0) {
            if let snapshot {
                let rows = ServiceRows(snapshot: snapshot, query: query, sort: sort,
                                       listenerText: listenerSearchText, tunnelText: tunnelSearchText)
                header(tunnelCount: rows.count(.tunnels))
                Divider()
                controls(rows)
                Divider()
                GeometryReader { geo in
                    if geo.size.width >= 600 {
                        let inspectorWidth: CGFloat = geo.size.width >= 740 ? 324 : 292
                        HStack(spacing: 0) {
                            ScrollView { inventory(rows, snapshot) }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            Divider()
                            ScrollView { inspector(snapshot, rows) }
                                .frame(width: inspectorWidth)
                        }
                    } else {
                        ScrollView {
                            VStack(spacing: 0) {
                                inventory(rows, snapshot)
                                Divider()
                                inspector(snapshot, rows)
                            }
                        }
                    }
                }
            } else {
                header(tunnelCount: 0)
                Divider()
                Text(model.isLoading ? tr("Читаем локальные службы…") : tr("Снимка пока нет"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: snapshot?.date, initial: true) { _, _ in
            model.cancelAccessCheck()
            if selection == nil, let snapshot {
                let rows = ServiceRows(snapshot: snapshot, query: query, sort: sort,
                                       listenerText: listenerSearchText, tunnelText: tunnelSearchText)
                selection = rows.listeners(for: filter).first.map { .listener($0.id) }
                    ?? rows.tunnels(for: filter).first.map { .tunnel($0.id) }
            }
        }
        .onChange(of: selection) { _, _ in actionMessage = nil; model.cancelAccessCheck() }
        .onDisappear { model.cancelAccessCheck() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.cancelAccessCheck()
        }
        .alert(tr("Завершить процесс?"), isPresented: Binding(get: { confirmation != nil },
                                                               set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { process in
            Button(tr("Отмена"), role: .cancel) {}
            Button(tr("Завершить процесс"), role: .destructive) {
                actionMessage = NetworkServicesInspector.terminate(process)
                    ? tr("Сигнал SIGTERM отправлен. Обновите снимок, чтобы проверить результат.")
                    : tr("Сигнал не отправлен. Проверьте владельца и обновите снимок.")
            }
        } message: { process in
            Text(tr("Отправить SIGTERM процессу %@ (PID %@)? Его соединения могут прерваться.",
                    processName(process), process.pid.map(String.init) ?? "—"))
        }
    }

    private func header(tunnelCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text(tr("Службы и туннели")).font(.system(size: 15.5, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let snapshot {
                    Text(snapshot.date, style: .time)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help(tr("Время снимка"))
                }
                Spacer()
                Toggle("UDP", isOn: Binding(get: { model.includeUDP }, set: model.setServicesUDP))
                    .toggleStyle(.switch).controlSize(.small)
                    .help(tr("Включить привязанные UDP-сокеты"))
                if model.isLoading { ProgressView().controlSize(.small) }
                Button { model.refreshServices() } label: { Label(tr("Обновить"), systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command)
                    .controlSize(.small)
            }
            if let snapshot {
                let tcp = snapshot.tcpState.isUsable ? String(snapshot.tcpCount) : "—"
                Text([tr("TCP: %@", tcp), tr("Туннели: %@", String(tunnelCount)),
                      "Tailscale: " + snapshot.tailscale.title, tr("Брандмауэр macOS") + ": " + snapshot.firewall.title]
                    .joined(separator: "  ·  "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if snapshot.tcpState == .userOnly || snapshot.udpState == .userOnly {
                    let protocols = [(snapshot.tcpState, "TCP"), (snapshot.udpState, "UDP")]
                        .compactMap { $0.0 == .userOnly ? $0.1 : nil }.joined(separator: "/")
                    Text(tr("%@: показаны службы текущего пользователя; системные службы могут быть скрыты.", protocols))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if snapshot.tailscale == .running {
                    Text("Serve: " + snapshot.serveState.title + "  ·  Funnel: " + snapshot.funnelState.title)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private func controls(_ rows: ServiceRows) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { search; pills(rows); sortPicker }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 10) { search; sortPicker }
                pills(rows)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var sortPicker: some View {
        Picker(tr("Сортировка"), selection: $sort) {
            ForEach(ServiceSort.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
        .help(tr("Сортировка"))
    }

    private var search: some View {
        TextField(tr("Поиск по процессу, адресу или маршруту"), text: $query)
            .textFieldStyle(.roundedBorder).frame(minWidth: 180)
    }

    private func pills(_ rows: ServiceRows) -> some View {
        Picker(tr("Фильтр служб"), selection: $filter) {
            ForEach(ServiceFilter.allCases, id: \.self) { item in
                Text("\(item.title)  \(rows.count(item))").tag(item)
            }
        }
        .pickerStyle(.segmented).labelsHidden().font(.caption.monospacedDigit()).fixedSize()
    }

    private func inventory(_ rows: ServiceRows, _ snapshot: NetworkServicesSnapshot) -> some View {
        let listeners = rows.listeners(for: filter)
        let tunnels = rows.tunnels(for: filter)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(ServiceRows.localhostConflicts(in: snapshot)) { conflict in
                let transport = conflict.kind == .tcpListener ? "TCP" : "UDP"
                notice(transport + " · " + tr("Конфликт localhost:%@ — IPv4: %@, IPv6: %@",
                    String(conflict.port), ownerLabel(conflict.ipv4), ownerLabel(conflict.ipv6)))
            }
            if let warning = snapshot.tcpState.warning { notice("TCP · " + warning) }
            if let warning = snapshot.udpState.warning { notice("UDP · " + warning) }
            if snapshot.passiveState == .denied || snapshot.passiveState == .failed {
                notice(tr("Не удалось прочитать список агентов. Число туннелей может быть неполным."))
            }
            if !listeners.isEmpty {
                groupTitle(tr("Локальные сокеты"), count: listeners.count)
                ForEach(listeners) { row in
                    rowButton(.listener(row.id)) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(processName(row.process)).fontWeight(.medium)
                                checkoutLabel(row.process)
                                Text(explanation(row.process)).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(row.endpoint.address).font(.system(.caption, design: .monospaced))
                                rowMetric(row.process, snapshot.trafficState)
                                Text(row.kind == .udpBound ? tr("UDP · привязан") : routeBadges(row.routes))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if !tunnels.isEmpty {
                groupTitle(tr("Активные туннели и прокси"), count: tunnels.count)
                ForEach(tunnels) { tunnel in
                    rowButton(.tunnel(tunnel.id)) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(tunnel.agentName).fontWeight(.medium)
                                Spacer(minLength: 4)
                                rowMetric(tunnel.process, snapshot.trafficState)
                            }
                            checkoutLabel(tunnel.process)
                            Text(tunnelSummary(tunnel)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if listeners.isEmpty && tunnels.isEmpty {
                notice(query.isEmpty && filter == .all && snapshot.tcpState.isUsable
                       ? tr("Локальные службы не найдены") : tr("Нет строк для отображения"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }

    private func rowButton<Content: View>(_ key: ServiceSelection, @ViewBuilder label: () -> Content) -> some View {
        Button {
            if key != selection { model.cancelAccessCheck(); selection = key }
        } label: {
            label().font(.callout)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(selection == key ? Color.primary.opacity(0.085) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == key ? .isSelected : [])
    }

    private func inspector(_ snapshot: NetworkServicesSnapshot, _ rows: ServiceRows) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let selection, !rows.contains(selection, filter: filter), snapshot.contains(selection) {
                Text(tr("Выбранная строка скрыта фильтром или поиском.")).font(.callout).foregroundStyle(.secondary)
            } else {
                selectionDetails(snapshot)
            }
            if let actionMessage { Text(actionMessage).font(.caption) }
        }
        .textSelection(.enabled).padding(18).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func selectionDetails(_ snapshot: NetworkServicesSnapshot) -> some View {
        switch selection {
        case let .listener(id):
            if let row = snapshot.listeners.first(where: { $0.id == id }) {
                processHeading(row.process)
                detailLine(row.kind == .udpBound ? tr("UDP · привязан") : "TCP", row.endpoint.address)
                if let note = NetworkServicesInspector.wellKnownPortNote(port: row.endpoint.port, protocol: row.kind) {
                    detailLine(tr("Обычно на этом порту"), tr(note))
                }
                bindingRoutes(snapshot, binding: row.binding.title(row.endpoint), routes: row.routes, plan: .listener(row), key: .listener(id))
                resources(row.process, snapshot.trafficState, snapshotDate: snapshot.date)
                actions(row.process, endpoint: row.endpoint, routes: row.routes)
            } else { disappeared }
        case let .tunnel(id):
            if let tunnel = snapshot.tunnels.first(where: { $0.id == id }) {
                processHeading(tunnel.process, agent: tunnel.agentName)
                if tunnel.routes.isEmpty { Text(tunnelSummary(tunnel)).font(.callout) }
                bindingRoutes(snapshot, binding: nil, routes: tunnel.routes, plan: .tunnel(tunnel), key: .tunnel(id))
                resources(tunnel.process, snapshot.trafficState, snapshotDate: snapshot.date)
                actions(tunnel.process, endpoint: nil, routes: tunnel.routes)
            } else { disappeared }
        case nil:
            Text(tr("Выберите службу или туннель")).foregroundStyle(.secondary)
        }
    }

    private var disappeared: some View {
        Label(tr("Выбранной записи больше нет в снимке. Выберите другую строку."), systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func checkoutLabel(_ process: ServiceProcess) -> some View {
        if let suffix = process.cwdSuffix {
            Text(verbatim: "…/" + suffix)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.head)
                .accessibilityLabel(tr("Рабочая папка: %@", suffix))
        }
    }

    @ViewBuilder private func processHeading(_ process: ServiceProcess, agent: String? = nil) -> some View {
        Text(processName(process)).font(.headline).accessibilityAddTraits(.isHeader)
        detailLine("PID", process.pid.map(String.init) ?? "—")
        if let suffix = process.cwdSuffix { detailLine(tr("Рабочая папка"), "…/" + suffix) }
        detailLine(tr("Владелец"), process.uid.map {
            $0 == 0 ? tr("Система (root)") : $0 == getuid() ? tr("Вы") : "UID \($0)"
        } ?? tr("Неизвестно"))
        if let executable = process.executableName, executable != processName(process) {
            detailLine(tr("Исполняемый файл"), executable)
        }
        Text(explanation(process, agent: agent)).font(.callout).foregroundStyle(.secondary)
    }

    private func trafficText(_ process: ServiceProcess, _ state: ServiceTrafficState, compact: Bool) -> String {
        if let traffic = process.traffic {
            let down = MetricFormat.shortBytes(traffic.bytesIn)
            let up = MetricFormat.shortBytes(traffic.bytesOut)
            return compact ? "↓ \(down) ↑ \(up)" : "↓ \(down) · ↑ \(up)"
        }
        if state == .loading { return compact ? "…" : tr("Считаем…") }
        return compact ? "—" : tr("Недоступно")
    }

    @ViewBuilder private func rowMetric(_ process: ServiceProcess, _ state: ServiceTrafficState) -> some View {
        if sort != .port {
            Text(sort == .traffic ? trafficText(process, state, compact: true)
                 : process.memoryBytes.map(MetricFormat.shortBytes) ?? "—")
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
        }
    }

    private func spanText(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds.rounded(.down)), 0)
        if total < 60 { return "\(total) \(tr("с"))" }
        let minutes = total / 60
        if minutes < 60 { return tr("%@м", String(minutes)) }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        if hours < 24 {
            return remMinutes == 0 ? tr("%@ч", String(hours)) : tr("%@ч %@м", String(hours), String(remMinutes))
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours == 0 ? tr("%@д", String(days)) : tr("%@д %@ч", String(days), String(remHours))
    }

    private func processUptime(_ process: ServiceProcess, snapshotDate: Date) -> String? {
        guard let startMicros = process.startTime, startMicros > 0 else { return nil }
        let elapsed = snapshotDate.timeIntervalSince1970 - (Double(startMicros) / 1_000_000.0)
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        return spanText(elapsed)
    }

    private func cpuTimeText(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return tr("Недоступно") }
        if seconds < 1 { return String(format: "%.1f %@", seconds, tr("с")) }
        if seconds < 60 { return "\(Int(seconds.rounded())) \(tr("с"))" }
        return spanText(seconds)
    }

    private func deltaTrafficText(_ delta: ServiceTraffic) -> String {
        if delta.total == 0 { return "0 \(tr("Б"))" }
        return "↓ +\(MetricFormat.shortBytes(delta.bytesIn)) · ↑ +\(MetricFormat.shortBytes(delta.bytesOut))"
    }

    private func resources(_ process: ServiceProcess, _ state: ServiceTrafficState, snapshotDate: Date) -> some View {
        let uptime = processUptime(process, snapshotDate: snapshotDate)
        return VStack(alignment: .leading, spacing: 8) {
            Text(tr("Ресурсы и обмен")).font(.subheadline.weight(.semibold))
            if let uptime {
                detailLine(tr("Работает уже"), uptime)
            }
            detailLine(tr("Память сейчас"), process.memoryBytes.map(MetricFormat.shortBytes) ?? tr("Недоступно"))
            detailLine(tr("Накоплено CPU"), cpuTimeText(process.cpuTimeSeconds))
            detailLine(tr("Накопленный трафик"), trafficText(process, state, compact: false))
            if state == .available, let delta = model.trafficDelta(for: process) {
                let label = model.trafficDeltaDuration.map { tr("С прошлого снимка (%@)", spanText($0)) }
                    ?? tr("С прошлого снимка")
                detailLine(label, deltaTrafficText(delta))
            }
            detailLine(tr("Активные соединения"), process.establishedConnections.map(String.init) ?? tr("Недоступно"))
            Text(uptime.map { tr("Трафик и CPU накоплены за %@ работы процесса; память — на момент снимка.", $0) }
                 ?? tr("Трафик и CPU накоплены с запуска процесса; память — на момент снимка."))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
    }

    private func bindingRoutes(_ snapshot: NetworkServicesSnapshot, binding: String?, routes: [ServiceRoute],
                               plan: ServiceAccessPlan, key: ServiceSelection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("Привязка и маршруты")).font(.subheadline.weight(.semibold))
            if let binding { detailLine(tr("Привязка"), binding) }
            detailLine(tr("Брандмауэр macOS"), snapshot.firewall.title)
            if routes.contains(where: \.sharedLocalEndpoint) {
                accessNote(tr("Один адрес и порт слушают несколько сокетов. Проверка не покажет, какой процесс ответил."))
            } else if routes.contains(where: \.ambiguousLocalTarget) {
                accessNote(tr("Для localhost найдено несколько сокетов. Какой из них использует туннель, неизвестно."))
            }
            accessControls(plan, key: key, date: snapshot.date)
            ForEach(Array(routes.enumerated()), id: \.offset) { _, route in
                if route.kind != .agent {
                    Divider()
                    Text(routeChain(route)).font(.system(.caption, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                    if let note = route.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
            }
            if binding != nil && routes.isEmpty {
                Text(tr("Совпадающих маршрутов в снимке нет")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(11).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        .onDisappear { model.cancelAccessCheck() }
    }

    @ViewBuilder private func accessControls(_ plan: ServiceAccessPlan, key: ServiceSelection, date: Date) -> some View {
        let checking = if case .checking(key) = model.accessStatus { true } else { false }
        let outcomes: [ServiceCheckOutcome]? = if case let .finished(owner, values) = model.accessStatus, owner == key { values } else { nil }
        switch plan {
        case .local:
            detailLine(tr("Внешний доступ"), tr("Неизвестно · маршрутов не найдено"))
            accessNote(tr("Привязан к loopback; напрямую из сети недоступен, но может быть проброшен внешним туннелем."))
        case .providerHidden:
            detailLine(tr("Внешний доступ"), tr("Данные провайдера недоступны"))
            accessNote(tr("Проверьте статус и домены в панели провайдера."))
        case .unavailable:
            detailLine(tr("Внешний доступ"), tr("Не проверялось"))
            accessNote(tr("Нет подходящей TCP-цели или HTTPS-маршрута для проверки."))
        case let .https(_, tailnet):
            detailLine(tr("Область проверки"), tailnet ? tr("HTTPS в Tailnet") : tr("Внешний HTTPS-маршрут"))
            accessNote(tr("Один HTTPS-запрос с этого Mac; это не проверка из другой сети."))
        case .port:
            detailLine(tr("Внешний доступ"), tr("Не проверялось"))
            accessNote(tr("Доступ из интернета зависит от роутера/NAT — с этого Mac без стороннего сервера не проверяется."))
        case .targets:
            detailLine(tr("Внешний доступ"), tr("Не проверялось"))
        }
        if let title = plan.buttonTitle {
            HStack(spacing: 7) {
                Button(title) { model.checkAccess(plan, selection: key, snapshotDate: date) }
                    .controlSize(.small).disabled(checking || model.isLoading)
                if checking { ProgressView().controlSize(.small).accessibilityLabel(tr("Проверяем доступ…")) }
            }
        }
        if let outcomes {
            if case let .targets(targets) = plan {
                let successes = outcomes.filter { if case .connected = $0 { true } else { false } }.count
                Text(tr("Цели отвечают: %@ из %@ · внешний вход не проверялся", String(successes), String(targets.count)))
                    .font(.caption.weight(.medium))
                ForEach(Array(zip(targets, outcomes)), id: \.0) { endpoint, outcome in
                    detailLine(endpoint.address, checkResult(outcome, plan: plan))
                }
            } else if let outcome = outcomes.first {
                Text(checkResult(outcome, plan: plan)).font(.caption.weight(.medium))
            }
        }
        if case let .port(_, command?) = plan {
            Button(tr("Скопировать команду nc")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                actionMessage = tr("Команда скопирована")
            }.controlSize(.small)
        }
    }

    private func accessNote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func checkResult(_ result: ServiceCheckOutcome, plan: ServiceAccessPlan) -> String {
        switch result {
        case let .http(status, ms):
            let response = tr("HTTPS отвечает (HTTP %@ · %@ мс)", String(status), String(ms))
            if status == 401 { return response + " · " + tr("требуется авторизация; состояние внутренней службы неизвестно") }
            if status == 403 { return response + " · " + tr("доступ запрещён; состояние внутренней службы неизвестно") }
            if (300..<400).contains(status) { return response + " · " + tr("редирект") }
            return response
        case let .connected(ms):
            if case .local = plan { return tr("Отвечает локально · %@ мс", String(ms)) }
            if case .targets = plan { return tr("Отвечает · %@ мс", String(ms)) }
            return tr("Локальный порт принимает TCP (%@ мс)", String(ms))
        case .refused: return tr("Соединение отклонено")
        case .timeout: return tr("Таймаут")
        case .dns: return tr("DNS-имя не найдено")
        case .tls: return tr("Ошибка TLS")
        case .failed: return tr("Не удалось подключиться")
        case .cancelled: return tr("Проверка отменена")
        }
    }

    @ViewBuilder private func actions(_ process: ServiceProcess, endpoint: ServiceEndpoint?, routes: [ServiceRoute]) -> some View {
        let urls = Set(routes.filter { !$0.ambiguousLocalTarget && !$0.sharedLocalEndpoint }
            .compactMap(\.browserURL)).sorted { $0.absoluteString < $1.absoluteString }
        VStack(alignment: .leading, spacing: 7) {
            if let endpoint {
                Button(tr("Скопировать адрес")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(endpoint.address, forType: .string)
                    actionMessage = tr("Адрес скопирован")
                }
            }
            if let path = process.binaryPath {
                Button(tr("Показать в Finder")) {
                    guard FileManager.default.fileExists(atPath: path) else {
                        actionMessage = tr("Файл больше не доступен. Обновите снимок.")
                        return
                    }
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
            if urls.count == 1, let url = urls.first {
                Button(tr("Открыть в браузере")) { open(url) }.help(url.absoluteString)
            } else if !urls.isEmpty {
                Menu(tr("Открыть в браузере")) {
                    ForEach(urls, id: \.self) { url in Button(url.absoluteString) { open(url) } }
                }
            }
            if process.canTerminate {
                Button(tr("Завершить процесс"), role: .destructive) { confirmation = process }
            }
        }
        .controlSize(.small)
    }

    private func open(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return }
        if !NSWorkspace.shared.open(url) { actionMessage = tr("Не удалось открыть адрес") }
    }

    private func detailLine(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).multilineTextAlignment(.trailing)
        }.font(.caption.monospacedDigit())
    }

    private func groupTitle(_ title: String, count: Int) -> some View {
        HStack {
            Text(title).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Spacer()
            Text(String(count)).monospacedDigit().foregroundStyle(.secondary)
        }.font(.caption).padding(.horizontal, 9).padding(.vertical, 8)
    }

    private func notice(_ message: String) -> some View {
        Text(message).font(.callout).foregroundStyle(.secondary).padding(8)
    }
}

enum ServiceSelection: Hashable { case listener(String), tunnel(String) }
private extension ServiceAccessPlan {
    var buttonTitle: String? {
        switch self {
        case .local, .port: tr("Проверить локальный порт")
        case .targets(let targets): targets.count == 1 ? tr("Проверить локальный порт") : tr("Проверить цели туннеля")
        case .https: tr("Проверить HTTPS-корень")
        case .providerHidden, .unavailable: nil
        }
    }
}

private extension ServiceFilter {
    var title: String {
        switch self {
        case .all: tr("Все")
        case .exposed: tr("Открытые")
        case .tunnels: tr("Туннели")
        case .local: tr("Этот Mac")
        }
    }
}

private extension ServiceSort {
    var title: String {
        switch self {
        case .traffic: tr("По трафику")
        case .memory: tr("По памяти")
        case .port: tr("По порту")
        }
    }
}

private func listenerSearchText(_ row: ServiceListener) -> String {
    [processName(row.process), row.process.cwdSuffix ?? "", row.endpoint.address, explanation(row.process), row.binding.title(row.endpoint),
     routeBadges(row.routes), row.routes.map(routeChain).joined(separator: " ")].joined(separator: " ")
}

private func tunnelSearchText(_ row: ServiceTunnel) -> String {
    [row.agentName, processName(row.process), row.process.cwdSuffix ?? "", tunnelSummary(row), row.routes.map(routeChain).joined(separator: " ")]
        .joined(separator: " ")
}

private extension ServiceRows {
    func contains(_ selection: ServiceSelection, filter: ServiceFilter) -> Bool {
        switch selection {
        case .listener(let id): listeners(for: filter).contains { $0.id == id }
        case .tunnel(let id): tunnels(for: filter).contains { $0.id == id }
        }
    }
}

private extension NetworkServicesSnapshot {
    func contains(_ selection: ServiceSelection) -> Bool {
        switch selection {
        case .listener(let id): listeners.contains { $0.id == id }
        case .tunnel(let id): tunnels.contains { $0.id == id }
        }
    }
}

private func ownerLabel(_ process: ServiceProcess) -> String {
    let name = process.cwdSuffix ?? processName(process)
    return process.pid.map { "\(name) (PID \($0))" } ?? name
}

private func processName(_ process: ServiceProcess) -> String {
    process.reportedName ?? process.executableName ?? tr("Неизвестный процесс")
}
private func explanation(_ process: ServiceProcess, agent: String? = nil) -> String {
    guard let name = agent ?? process.executableName ?? process.reportedName else { return tr("Нет сведений о процессе") }
    return tr(ProcessHumanizer().describe(executableName: name, path: "").explanation)
}
private func routeBadges(_ routes: [ServiceRoute]) -> String {
    let labels = Set(routes.map { $0.kind.title }).sorted()
    return labels.isEmpty ? "—" : labels.joined(separator: " · ")
}
private func tunnelSummary(_ tunnel: ServiceTunnel) -> String {
    if tunnel.routes.isEmpty || tunnel.routes.allSatisfy({ $0.kind == .agent }) {
        if tunnel.agentName == "cloudflared" {
            return tunnel.hasLocalConfig
                ? tr("Локальный конфиг прочитан · подходящих маршрутов не найдено")
                : tr("cloudflared запущен · маршруты управляются в Cloudflare (не читались)")
        }
        return tr("Агент обнаружен · маршруты не читались")
    }
    return tunnel.routes.map(routeChain).joined(separator: "\n")
}
private func routeChain(_ route: ServiceRoute) -> String {
    let port = route.frontendPort.map { " :\($0)" } ?? ""
    let source: String
    switch route.kind {
    case .funnel: source = tr("Интернет") + port + " → Tailscale Funnel"
    case .serve: source = "Tailscale" + port + " → Tailscale Serve"
    case .cloudflare: source = tr("Cloudflare (локальный конфиг)")
    case .sshRemote: source = tr("Удалённый узел") + " → SSH (-R)"
    case .sshLocal: source = tr("Локальный проброс (-L)") + port
    case .sshDynamic: source = tr("SOCKS-прокси (-D)") + port
    case .agent: source = tr("Агент обнаружен · маршруты не читались")
    }
    return source + ((route.matchedLocalEndpoint ?? route.target).map { " → " + $0.address } ?? "")
}

private extension ServiceRouteKind {
    var title: String {
        switch self {
        case .funnel: "Funnel"
        case .serve: "Serve"
        case .cloudflare: "Cloudflare"
        case .sshRemote: "SSH -R"
        case .sshLocal: "SSH -L"
        case .sshDynamic: "SOCKS"
        case .agent: tr("Агент")
        }
    }
}
private extension ServiceRoute {
    var note: String? {
        switch kind {
        case .sshRemote: tr("Удалённый проброс (-R); доступность снаружи не проверялась")
        case .cloudflare: tr("Настроен локально (Cloudflare); доступность снаружи не проверялась")
        default: nil
        }
    }
}
private extension ServiceBinding {
    func title(_ endpoint: ServiceEndpoint) -> String {
        switch self {
        case .loopback: tr("Только этот Mac")
        case .all(.ipv4): tr("Все интерфейсы IPv4")
        case .all(.ipv6): tr("Все интерфейсы IPv6")
        case .all(.dual): tr("Все интерфейсы IPv4/IPv6")
        case .tailscale: tr("Адрес Tailscale") + " · " + endpoint.host
        case let .interface(name): name + " · " + endpoint.host
        case .address: endpoint.host
        }
    }
}
private extension ServiceFirewall {
    var title: String {
        switch self { case .enabled: tr("включён"); case .disabled: tr("выключен"); case .unavailable: tr("недоступно") }
    }
}
private extension ServiceTailscaleState {
    var title: String {
        switch self {
        case .running: tr("работает")
        case .stopped: tr("остановлен")
        case .notInstalled: tr("не установлен")
        case .unsupported: tr("не поддерживается")
        case .failed: tr("не удалось прочитать")
        }
    }
}
private extension ServiceProbeState {
    var warning: String? {
        switch self {
        case .denied: tr("Нет доступа к списку сокетов")
        case .failed: tr("Не удалось прочитать полный список сокетов")
        default: nil
        }
    }
}
private extension ServiceRouteState {
    var title: String {
        switch self {
        case .noRoutes: tr("нет маршрутов")
        case .available: tr("есть маршруты")
        case .unsupported: tr("не поддерживается")
        case .failed: tr("не удалось прочитать")
        case .notRequested: tr("не запрашивалось")
        }
    }
}
