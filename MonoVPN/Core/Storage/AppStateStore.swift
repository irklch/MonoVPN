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
    /// состояние, конфигурацию туннеля, последние ошибки туннеля и виджета. Идентификатор
    /// установки (`SecureStorageKey.installationID`) не трогает: это не данные пользователя.
    /// Служебные файлы туннеля в App Group удаляет `TunnelLocalData.removeAll()`.
    func removeAll() throws {
        try panelStore.removeAll()
        for key in SecureStorageKey.userDataKeys {
            try storage.remove(key)
        }
    }

    /// Идентификатор установки, записанный в Keychain; `nil`, если его нет.
    func keychainInstallationID() throws -> String? {
        try storage.string(for: .installationID)
    }

    /// Записывает идентификатор установки в Keychain.
    func setKeychainInstallationID(_ id: String) throws {
        try storage.set(id, for: .installationID)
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

/// Как отличить переустановку от обновления.
///
/// iOS удаляет `UserDefaults` вместе с приложением, а Keychain — нет. Поэтому идентификатор
/// установки хранится в обоих местах. Переустановка достоверна только в одном случае:
/// в Keychain есть идентификатор (его записала версия с этой проверкой), а в `UserDefaults`
/// его нет. Во всех остальных случаях, в том числе при первом запуске после обновления
/// с версии без идентификатора, данные в Keychain сохраняются.
enum InstallationCheck {
    /// Что сделать при запуске.
    enum Action: Equatable {
        /// Идентификаторы совпадают: обычный запуск.
        case none
        /// Идентификаторов нет нигде: новая установка или обновление с версии без них.
        /// Отличить нельзя, поэтому Keychain не очищается; записывается новый идентификатор.
        case registerNewInstallation
        /// В Keychain идентификатор есть, в `UserDefaults` нет: приложение удалили и установили
        /// заново. Данные прежней установки удаляются, записывается новый идентификатор.
        case wipeReinstalledData
        /// В `UserDefaults` идентификатор есть, а в Keychain его нет или он другой
        /// (Keychain очищен, или `UserDefaults` восстановлены из резервной копии).
        /// Данные сохраняются, идентификатор из `UserDefaults` записывается в Keychain.
        case repairKeychainID
        /// Keychain не прочитан (ошибка). Ничего не удаляется и не перезаписывается.
        case keychainUnavailable
    }

    /// Решение по идентификаторам из `UserDefaults` и Keychain.
    /// `keychainID` — `.failure`, если Keychain не удалось прочитать.
    static func action(defaultsID: String?, keychainID: Result<String?, Error>) -> Action {
        guard case let .success(keychainID) = keychainID else { return .keychainUnavailable }
        switch (defaultsID, keychainID) {
        case (nil, nil): return .registerNewInstallation
        case (nil, .some): return .wipeReinstalledData
        case let (.some(defaults), keychain): return defaults == keychain ? .none : .repairKeychainID
        }
    }
}

/// Хранилище, с которым работает `AppDataMaintenance.reconcileInstallation`; в тестах подменяется.
protocol InstallationStorage {
    /// Идентификатор установки в Keychain; бросает, если Keychain не прочитан.
    func keychainInstallationID() throws -> String?
    /// Записывает идентификатор установки в Keychain.
    func setKeychainInstallationID(_ id: String) throws
    /// Удаляет все данные пользователя (подписку, серверы, конфигурацию, ошибки).
    func removeAll() throws
}

extension AppStateStore: InstallationStorage {}

/// Обслуживание локальных данных при запуске приложения.
enum AppDataMaintenance {
    /// Вызывается при каждом запуске до чтения состояния:
    /// - после достоверно определённой переустановки удаляет элементы Keychain, оставшиеся
    ///   от удалённого приложения (см. `InstallationCheck`); при сомнении данные сохраняются;
    /// - удаляет данные прежних версий: сырые журналы Xray, флаг подробного журнала,
    ///   отчёты об обновлениях подписки.
    static func prepareOnLaunch(store: AppStateStore = AppStateStore(), defaults: UserDefaults = .standard) {
        reconcileInstallation(store: store, defaults: defaults)
        TunnelLocalData.removeLegacyLogs()
        Preferences.removeLegacySharedSettings()
        store.purgeLegacyData()
    }

    /// Сверяет идентификатор установки и при достоверной переустановке очищает Keychain.
    /// Возвращает выполненное действие (для тестов).
    @discardableResult
    static func reconcileInstallation(store: some InstallationStorage, defaults: UserDefaults) -> InstallationCheck.Action {
        let defaultsID = Preferences.installationID(in: defaults)
        let action = InstallationCheck.action(
            defaultsID: defaultsID,
            keychainID: Result { try store.keychainInstallationID() }
        )
        switch action {
        case .none, .keychainUnavailable:
            break
        case .registerNewInstallation:
            register(UUID().uuidString, store: store, defaults: defaults)
        case .wipeReinstalledData:
            // Новый идентификатор записывается, только если очистка удалась: иначе при
            // следующем запуске попытка повторится.
            guard (try? store.removeAll()) != nil else { break }
            register(UUID().uuidString, store: store, defaults: defaults)
        case .repairKeychainID:
            if let defaultsID {
                try? store.setKeychainInstallationID(defaultsID)
            }
        }
        return action
    }

    /// Записывает идентификатор сначала в Keychain, затем в `UserDefaults`: если запись
    /// в Keychain не удалась, следующий запуск снова увидит «новую установку», а не переустановку.
    private static func register(_ id: String, store: some InstallationStorage, defaults: UserDefaults) {
        guard (try? store.setKeychainInstallationID(id)) != nil else { return }
        Preferences.setInstallationID(id, in: defaults)
    }
}

/// Несекретные настройки интерфейса.
enum Preferences {
    /// Ключ в `UserDefaults` для флага принятия уведомления о конфиденциальности.
    private static let privacyNoticeKey = "privacyNoticeAccepted"
    /// Ключ в `UserDefaults` идентификатора установки (см. `InstallationCheck`).
    private static let installationIDKey = "installationID.v1"
    /// Ключ флага подробного журнала Xray в общих настройках App Group (прежние версии).
    private static let legacyVerboseLogKey = "xrayVerboseLog"

    /// Идентификатор установки в `UserDefaults`; `nil`, если его нет.
    static func installationID(in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: installationIDKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Записывает идентификатор установки в `UserDefaults`.
    static func setInstallationID(_ id: String, in defaults: UserDefaults = .standard) {
        defaults.set(id, forKey: installationIDKey)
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
