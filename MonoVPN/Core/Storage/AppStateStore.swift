import Foundation
import os

/// Сохраняет `AppState` (подписка, серверы, выбор) и активную конфигурацию туннеля
/// в Keychain. Ничего секретного не попадает в `UserDefaults`.
struct AppStateStore: Sendable {
    /// Хранилище Keychain, через которое идут все чтения и записи.
    private let storage: SecureStorage
    /// Конфиги серверов JSON-подписки (файл, не Keychain).
    private let panelStore: PanelConfigurationStore
    /// Логгер категории «Storage»; пишет только тип ошибки, без данных.
    private static let logger = Logger(subsystem: AppIdentifiers.logSubsystem, category: "Storage")

    /// Создаёт хранилище; в тестах можно передать свой `SecureStorage`.
    init(storage: SecureStorage = SecureStorage(), panelStore: PanelConfigurationStore = PanelConfigurationStore()) {
        self.storage = storage
        self.panelStore = panelStore
    }

    /// Загружает сохранённое состояние приложения.
    ///
    /// При отсутствии данных или ошибке чтения/декодирования возвращает пустое `AppState`,
    /// чтобы приложение всегда могло запуститься.
    func load() -> AppState {
        do {
            guard let data = try storage.data(for: .appState) else { return AppState() }
            return try JSONDecoder().decode(AppState.self, from: data)
        } catch {
            // Никогда не логируем сами данные, только вид ошибки.
            Self.logger.error("Failed to load app state: \(String(describing: type(of: error)), privacy: .public)")
            return AppState()
        }
    }

    /// Сохраняет состояние приложения в Keychain в виде JSON.
    func save(_ state: AppState) throws {
        // Сначала конфиги JSON-подписки: состояние не должно ссылаться на несохранённые конфиги.
        if let configurations = state.subscription?.panelConfigurations {
            try panelStore.save(configurations)
        }
        let data = try JSONEncoder().encode(state)
        try storage.set(data, for: .appState)
    }

    /// Сохраняет конфигурацию sing-box, которую Packet Tunnel читает при старте.
    func saveTunnelConfiguration(_ json: String) throws {
        try storage.set(json, for: .tunnelConfiguration)
    }

    /// Удаляет конфигурацию туннеля (например, когда сервер больше не выбран).
    func removeTunnelConfiguration() throws {
        try storage.remove(.tunnelConfiguration)
    }

    /// Удаляет все данные подписки: конфиги JSON-подписки (файл) и все элементы Keychain —
    /// состояние, конфигурацию туннеля, последние ошибки туннеля и виджета.
    /// Служебные файлы туннеля в App Group удаляет `TunnelLocalData.removeAll()`.
    func removeAll() throws {
        try panelStore.removeAll()
        for key in SecureStorageKey.allCases {
            try storage.remove(key)
        }
    }

    /// Удаляет данные, которые сохраняли прежние версии и которые больше не нужны:
    /// отчёты об обновлениях подписки и снимок ответа провайдера внутри состояния в Keychain.
    /// Состояние перезаписывается без них; если их нет, ничего не меняется.
    func purgeLegacyData() {
        guard let data = try? storage.data(for: .appState), Self.containsLegacyDiagnostics(data) else { return }
        do {
            let state = try JSONDecoder().decode(AppState.self, from: data)
            try storage.set(JSONEncoder().encode(state), for: .appState)
        } catch {
            Self.logger.error("Failed to purge legacy diagnostics: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Есть ли в сохранённом состоянии поля диагностики обновлений прежних версий.
    static func containsLegacyDiagnostics(_ data: Data) -> Bool {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        let subscription = root["subscription"] as? [String: Any]
        return root["refreshReports"] != nil || subscription?["snapshot"] != nil
    }
}

/// Обслуживание локальных данных при запуске приложения.
enum AppDataMaintenance {
    /// Вызывается при каждом запуске до чтения состояния:
    /// - после переустановки удаляет элементы Keychain, оставшиеся от удалённого приложения
    ///   (iOS не удаляет их вместе с приложением);
    /// - удаляет данные прежних версий: сырые журналы Xray, флаг подробного журнала,
    ///   отчёты об обновлениях подписки.
    static func prepareOnLaunch(store: AppStateStore = AppStateStore()) {
        if !Preferences.isInstallationMarked {
            if !Preferences.hasDataFromPreviousVersion {
                // Новая установка или переустановка: в Keychain не может быть данных этой установки.
                try? store.removeAll()
            }
            Preferences.isInstallationMarked = true
        }
        TunnelLocalData.removeLegacyLogs()
        Preferences.removeLegacySharedSettings()
        store.purgeLegacyData()
    }
}

/// Несекретные настройки интерфейса.
enum Preferences {
    /// Ключ в `UserDefaults` для флага принятия уведомления о конфиденциальности.
    private static let privacyNoticeKey = "privacyNoticeAccepted"
    /// Ключ в `UserDefaults` метки установки. `UserDefaults` удаляются вместе с приложением,
    /// а Keychain — нет, поэтому отсутствие метки означает новую установку или переустановку.
    private static let installationKey = "installationMarker.v1"
    /// Ключ флага подробного журнала Xray в общих настройках App Group (прежние версии).
    private static let legacyVerboseLogKey = "xrayVerboseLog"

    /// Отмечена ли текущая установка приложения.
    static var isInstallationMarked: Bool {
        get { UserDefaults.standard.bool(forKey: installationKey) }
        set { UserDefaults.standard.set(newValue, forKey: installationKey) }
    }

    /// Есть ли в `UserDefaults` этой установки следы версии без метки установки (обновление,
    /// а не переустановка): флаг уведомления о конфиденциальности или конфиги JSON-подписки
    /// в контейнере приложения. Оба удаляются вместе с приложением.
    static var hasDataFromPreviousVersion: Bool {
        if UserDefaults.standard.object(forKey: privacyNoticeKey) != nil { return true }
        guard let url = PanelConfigurationStore.defaultURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Удаляет флаг подробного журнала Xray, который прежние версии хранили в App Group.
    static func removeLegacySharedSettings() {
        UserDefaults(suiteName: AppIdentifiers.appGroup)?.removeObject(forKey: legacyVerboseLogKey)
    }

    /// Принял ли пользователь уведомление о конфиденциальности; нужно, чтобы показать его один раз.
    static var isPrivacyNoticeAccepted: Bool {
        get { UserDefaults.standard.bool(forKey: privacyNoticeKey) }
        set { UserDefaults.standard.set(newValue, forKey: privacyNoticeKey) }
    }
}
