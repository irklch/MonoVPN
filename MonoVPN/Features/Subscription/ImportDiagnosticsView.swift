import SwiftUI

/// Одна запись диагностики импорта: имя сервера (если есть) и причина.
struct ImportDiagnosticEntry: Hashable {
    /// Раздел, к которому относится запись.
    enum Kind: Hashable, CaseIterable {
        /// Сервер распознан, но подключённое ядро sing-box его не поддерживает.
        case unsupported
        /// Запись подписки не распознана (битая ссылка или неизвестная схема).
        case skipped
        /// Сервер поддерживается, но часть безвредных параметров не применена.
        case ignoredParameters
    }

    /// Раздел записи.
    let kind: Kind
    /// Имя сервера из ссылки; `nil`, если его нет.
    let name: String?
    /// Причина простым текстом.
    let detail: String
}

/// Собирает подробную диагностику импорта из сохранённой подписки.
///
/// В записи попадают только имена серверов из ссылок, названия протоколов/транспортов
/// и имена параметров — без UUID, паролей, токенов, значений параметров и URL подписки.
enum ImportDiagnostics {
    /// Все записи диагностики: неподдерживаемые, нераспознанные, с неприменёнными параметрами.
    static func entries(for subscription: Subscription) -> [ImportDiagnosticEntry] {
        var entries: [ImportDiagnosticEntry] = []
        for server in subscription.servers {
            if let incompatibility = server.incompatibility {
                entries.append(.init(kind: .unsupported, name: server.name, detail: incompatibility.localizedDescription))
            } else if !server.ignoredParameters.isEmpty {
                let keys = server.ignoredParameters.joined(separator: ", ")
                entries.append(.init(kind: .ignoredParameters, name: server.name, detail: String(localized: "diagnostics.ignored \(keys)")))
            }
        }
        for issue in subscription.issues {
            entries.append(.init(kind: .skipped, name: issue.name, detail: issue.reason))
        }
        return entries
    }
}

/// Окно подробной диагностики импорта подписки — отдельно от основного списка серверов.
struct ImportDiagnosticsView: View {
    /// Подписка, для которой показывается диагностика.
    let subscription: Subscription
    /// Диагностика расширения Packet Tunnel (читается при открытии окна).
    @State private var tunnel = TunnelDiagnostics()

    /// Заголовок, диагностика туннеля и записи по разделам, без ограничения количества.
    var body: some View {
        let entries = ImportDiagnostics.entries(for: subscription)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                SheetHeader(title: "diagnostics.title") {
                    EmptyView()
                }
                if tunnel.startedAt != nil {
                    Text("diagnostics.section.tunnel")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Mono.Palette.secondary)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                    Text(verbatim: TunnelDiagnosticsText.lines(for: tunnel).joined(separator: "\n"))
                        .font(.caption)
                        .foregroundStyle(Mono.Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.vertical, 8)
                        .padding(.bottom, 12)
                }
                ForEach(ImportDiagnosticEntry.Kind.allCases, id: \.self) { kind in
                    let section = entries.filter { $0.kind == kind }
                    if !section.isEmpty {
                        Text(title(for: kind, count: section.count))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Mono.Palette.secondary)
                            .padding(.top, 8)
                            .padding(.bottom, 6)
                        ForEach(Array(section.enumerated()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: entry.name ?? "—")
                                    .font(.subheadline)
                                    .foregroundStyle(Mono.Palette.primary)
                                Text(verbatim: entry.detail)
                                    .font(.caption)
                                    .foregroundStyle(Mono.Palette.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 8)
                        }
                        .padding(.bottom, 12)
                    }
                }
            }
            .padding(.horizontal, Mono.Metrics.screenPadding)
            .padding(.bottom, 32)
        }
        .background(Mono.Palette.background.ignoresSafeArea())
        .onAppear {
            tunnel = TunnelDiagnosticsStore().load()
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(28)
    }

    /// Заголовок раздела с количеством записей.
    private func title(for kind: ImportDiagnosticEntry.Kind, count: Int) -> LocalizedStringKey {
        switch kind {
        case .unsupported: "diagnostics.section.unsupported \(count)"
        case .skipped: "diagnostics.section.skipped \(count)"
        case .ignoredParameters: "diagnostics.section.ignored \(count)"
        }
    }
}

/// Текст диагностики Packet Tunnel: числа, время, коды причин и очищенные ошибки.
enum TunnelDiagnosticsText {
    /// Сколько последних событий показывать.
    static let visibleEvents = 12

    /// Строки в порядке показа.
    static func lines(for diagnostics: TunnelDiagnostics) -> [String] {
        let number = { (value: Double?) in value.map { String(format: "%.1f", $0) } ?? "—" }
        let seconds = { (value: Double?) in value.map { String(format: "%.2f", $0) } ?? "—" }
        var lines: [String] = []
        if let core = diagnostics.core {
            lines.append(String(localized: "diagnostics.tunnel.core \(core)"))
        }
        lines.append(String(localized: "diagnostics.tunnel.start \(seconds(diagnostics.startDuration)) \(seconds(diagnostics.coreStartDuration))"))
        if diagnostics.footprintMB != nil {
            lines.append(String(localized: "diagnostics.tunnel.memory \(number(diagnostics.footprintMB)) \(number(diagnostics.peakFootprintMB)) \(number(diagnostics.availableMB))"))
        }
        if let error = diagnostics.lastStartError {
            lines.append(String(localized: "diagnostics.tunnel.error \(error)"))
        }
        if let reason = diagnostics.stopReason, !diagnostics.endedWithoutStop {
            lines.append(String(localized: "diagnostics.tunnel.stop \(reason)"))
        }
        for event in diagnostics.events.suffix(visibleEvents).reversed() {
            lines.append("\(event.date.formatted(date: .omitted, time: .standard)) \(event.message)")
        }
        return lines
    }
}
