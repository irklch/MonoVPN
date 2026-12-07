import Foundation
import os

/// Сохраняет `AppState` (подписка, серверы, выбор) и активную конфигурацию туннеля
/// в Keychain. Ничего секретного не попадает в `UserDefaults`.
struct AppStateStore: Sendable {
    /// Хранилище Keychain, через которое идут все чтения и записи.
    private let storage: SecureStorage
    /// Конфиги серверов JSON-подписки (файл, не Keychain).
    private let panelStore: PanelConfigurationStore
    #if DEBUG
    /// Логгер категории «Storage» (только DEBUG); пишет только тип ошибки, без данных.
    private static let logger = Logger(subsystem: AppIdentifiers.logSubsystem, category: "Storage")
    #endif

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
            #if DEBUG
            // Никогда не логируем сами данные, только вид ошибки.
            Self.logger.error("Failed to load app state: \(String(describing: type(of: error)), privacy: .public)")
            #endif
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

    /// Переписывает сохранённое состояние без полей диагностики прежних версий
    /// (`refreshReports`, `subscription.snapshot`). Ничего не делает, если состояния нет,
    /// этих полей в нём нет или оно не читается (повреждённое состояние не перезаписывается).
    func removeLegacyDiagnosticFields() throws {
        guard let data = try storage.data(for: .appState),
              let cleaned = try Self.withoutLegacyDiagnosticFields(data) else { return }
        try storage.set(cleaned, for: .appState)
    }

    /// Состояние без полей диагностики прежних версий; `nil`, если таких полей нет
    /// или данные не являются JSON-объектом. Бросает ошибку, если состояние не декодируется.
    static func withoutLegacyDiagnosticFields(_ data: Data) throws -> Data? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let subscription = object["subscription"] as? [String: Any]
        guard object["refreshReports"] != nil || subscription?["snapshot"] != nil else { return nil }
        let state = try JSONDecoder().decode(AppState.self, from: data)
        return try JSONEncoder().encode(state)
    }

    /// Сохраняет конфигурацию туннеля (Xray), которую Packet Tunnel читает при старте.
    func saveTunnelConfiguration(_ json: String) throws {
        try storage.set(json, for: .tunnelConfiguration)
    }

    /// Удаляет конфигурацию туннеля (например, когда сервер больше не выбран).
    func removeTunnelConfiguration() throws {
        try storage.remove(.tunnelConfiguration)
    }

    /// Удаляет все данные подписки: конфиги JSON-подписки (файл) и из Keychain — состояние,
    /// конфигурацию туннеля и последние ошибки туннеля и виджета. Идентификатор установки
    /// (`SecureStorageKey.installationID`) не трогает: это не данные пользователя.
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
    /// - удаляет данные диагностики прежних версий (`LegacyDiagnosticsCleanup`).
    static func prepareOnLaunch(store: AppStateStore = AppStateStore(), defaults: UserDefaults = .standard) {
        reconcileInstallation(store: store, defaults: defaults)
        LegacyDiagnosticsCleanup.runIfNeeded(defaults: defaults, store: store)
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

    /// Идентификатор установки в `UserDefaults`; `nil`, если его нет.
    static func installationID(in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: installationIDKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Записывает идентификатор установки в `UserDefaults`.
    static func setInstallationID(_ id: String, in defaults: UserDefaults = .standard) {
        defaults.set(id, forKey: installationIDKey)
    }

    /// Принял ли пользователь уведомление о конфиденциальности; нужно, чтобы показать его один раз.
    static var isPrivacyNoticeAccepted: Bool {
        get { UserDefaults.standard.bool(forKey: privacyNoticeKey) }
        set { UserDefaults.standard.set(newValue, forKey: privacyNoticeKey) }
    }
}
