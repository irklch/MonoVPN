import Foundation
@testable import MonoVPN
import Testing

/// Отличие обновления от переустановки: Keychain очищается только при достоверной переустановке.
struct InstallationCheckTests {
    /// Keychain в памяти: подписка и идентификатор установки.
    private final class FakeKeychain: InstallationStorage {
        var installationID: String?
        var hasSubscription = true
        var readFails = false
        var removeCount = 0

        func keychainInstallationID() throws -> String? {
            if readFails { throw SecureStorage.Failure.unexpectedStatus(-25308) }
            return installationID
        }
        func setKeychainInstallationID(_ id: String) throws { installationID = id }
        func removeAll() throws {
            removeCount += 1
            hasSubscription = false
        }
    }

    /// Отдельный набор `UserDefaults`, чтобы не трогать настройки приложения.
    private func makeDefaults() -> UserDefaults {
        let name = "InstallationCheckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// Обновление с версии без идентификатора: подписка в Keychain есть, флага уведомления
    /// и файла конфигов нет. Данные сохраняются, идентификатор записывается.
    @Test func updateFromOldVersionKeepsSubscription() {
        let keychain = FakeKeychain()
        let defaults = makeDefaults()
        let action = AppDataMaintenance.reconcileInstallation(store: keychain, defaults: defaults)
        #expect(action == .registerNewInstallation)
        #expect(keychain.hasSubscription)
        #expect(keychain.removeCount == 0)
        #expect(keychain.installationID != nil)
        #expect(Preferences.installationID(in: defaults) == keychain.installationID)

        // Следующий запуск — обычный, ничего не меняется.
        #expect(AppDataMaintenance.reconcileInstallation(store: keychain, defaults: defaults) == .none)
        #expect(keychain.hasSubscription)
    }

    /// Новая установка: идентификаторов нет нигде, удалять нечего.
    @Test func freshInstallRegistersID() {
        let keychain = FakeKeychain()
        keychain.hasSubscription = false
        let defaults = makeDefaults()
        #expect(AppDataMaintenance.reconcileInstallation(store: keychain, defaults: defaults) == .registerNewInstallation)
        #expect(keychain.removeCount == 0)
        #expect(Preferences.installationID(in: defaults) != nil)
    }

    /// Переустановка: в Keychain идентификатор прежней установки, `UserDefaults` пусты.
    /// Данные прежней установки удаляются, записывается новый идентификатор.
    @Test func reinstallWipesPreviousData() {
        let keychain = FakeKeychain()
        keychain.installationID = "previous-install"
        let defaults = makeDefaults()
        #expect(AppDataMaintenance.reconcileInstallation(store: keychain, defaults: defaults) == .wipeReinstalledData)
        #expect(!keychain.hasSubscription)
        #expect(keychain.installationID != "previous-install")
        #expect(Preferences.installationID(in: defaults) == keychain.installationID)
    }

    /// Неоднозначные случаи: Keychain не прочитан или идентификаторы расходятся — данные сохраняются.
    @Test func ambiguousStatesKeepData() {
        let unreadable = FakeKeychain()
        unreadable.installationID = "previous-install"
        unreadable.readFails = true
        #expect(AppDataMaintenance.reconcileInstallation(store: unreadable, defaults: makeDefaults()) == .keychainUnavailable)
        #expect(unreadable.hasSubscription)

        let mismatched = FakeKeychain()
        mismatched.installationID = "other"
        let defaults = makeDefaults()
        Preferences.setInstallationID("current", in: defaults)
        #expect(AppDataMaintenance.reconcileInstallation(store: mismatched, defaults: defaults) == .repairKeychainID)
        #expect(mismatched.hasSubscription)
        #expect(mismatched.installationID == "current")
    }
}
