import Foundation
@testable import MonoVPN
import Testing

/// Хранение и очистка данных: прежние отчёты диагностики не сохраняются, выбор сервера переносится.
/// Все данные вымышлены.
struct PrivacyDataTests {
    /// Тело подписки в Base64 из ссылок.
    private func body(_ links: [String]) -> Data {
        Data(Data(links.joined(separator: "\n").utf8).base64EncodedString().utf8)
    }

    /// Состояние прежней версии с отчётами обновлений и снимком ответа: загружается,
    /// распознаётся как требующее очистки, а после повторного сохранения этих полей в нём нет.
    @Test func legacyDiagnosticsAreDropped() throws {
        var state = AppState()
        state.replaceSubscription(with: Subscription(
            source: .link(Fixture.trojan), servers: [try ProxyLinkParser.parse(Fixture.trojan)], issues: [], lastUpdated: .now
        ))
        let current = try JSONEncoder().encode(state)
        #expect(!AppStateStore.containsLegacyDiagnostics(current))

        // Фрагменты отчёта и снимка в том виде, в котором их сохраняли прежние версии.
        let report = #"{"responseHash":"00","statusChanges":[{"name":"Server","from":"a","to":"b"}]}"#
        let snapshot = #"{"responseHash":"00","entries":[{"name":"Server","facets":{"sni":"ab"}}]}"#
        var json = try #require(JSONSerialization.jsonObject(with: current) as? [String: Any])
        json["refreshReports"] = [try JSONSerialization.jsonObject(with: Data(report.utf8))]
        var subscription = try #require(json["subscription"] as? [String: Any])
        subscription["snapshot"] = try JSONSerialization.jsonObject(with: Data(snapshot.utf8))
        json["subscription"] = subscription
        let legacy = try JSONSerialization.data(withJSONObject: json)
        #expect(AppStateStore.containsLegacyDiagnostics(legacy))

        let decoded = try JSONDecoder().decode(AppState.self, from: legacy)
        #expect(decoded.subscription?.servers.count == 1)
        let resaved = try JSONEncoder().encode(decoded)
        #expect(!AppStateStore.containsLegacyDiagnostics(resaved))
        let text = try #require(String(data: resaved, encoding: .utf8))
        #expect(!text.contains("refreshReports"))
        #expect(!text.contains("snapshot"))
    }

    /// После смены SNI ID сервера (хеш ссылки) другой, но выбор пользователя сохраняется.
    @Test func selectionSurvivesLinkChange() throws {
        let a = try SubscriptionParser.parse(body([Fixture.trojan, Fixture.vlessReality]))
        let changedReality = Fixture.vlessReality.replacingOccurrences(of: "sni=www.example.com", with: "sni=cdn.example.com")
        let b = try SubscriptionParser.parse(body([Fixture.trojan, changedReality]))
        #expect(a.servers[1].id != b.servers[1].id)

        var state = AppState()
        state.replaceSubscription(with: Subscription(source: .link("x"), servers: a.servers, issues: [], lastUpdated: .now))
        state.selectedServerID = a.servers[1].id
        state.replaceSubscription(with: Subscription(source: .link("x"), servers: b.servers, issues: [], lastUpdated: .now))
        #expect(state.selectedServer?.name == "Test Reality")
        #expect(state.selectedServerID == b.servers[1].id)
    }

    /// Тексты ошибок туннеля и виджета не содержат доменов, адресов, URL и ключей,
    /// но сохраняют пути модулей Xray и имена файлов, по которым видна причина.
    @Test func errorSanitizerMasksHostnames() {
        let raw = "transport/internet/reality: dial tcp edge.example.com:443 via 203.0.113.10: x509: certificate is valid for a.example.org, not b.example.net; failed to open geosite.dat"
        let clean = TunnelErrorSanitizer.sanitize(raw)
        for secret in ["edge.example.com", "a.example.org", "b.example.net", "203.0.113.10", "example"] {
            #expect(!clean.contains(secret), "leaked: \(secret)")
        }
        #expect(clean.contains("transport/internet/reality"))
        #expect(clean.contains("geosite.dat"))
        #expect(clean.contains("x509"))
    }
}
