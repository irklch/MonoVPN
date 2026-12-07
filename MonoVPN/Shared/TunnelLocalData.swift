import Foundation

/// Служебные файлы туннеля в контейнере App Group и их удаление.
///
/// Туннель хранит только минимальную диагностику (`TunnelDiagnostics`): время запуска,
/// коды причин остановки, память и очищенный текст ошибки запуска. Журналы ядра на диск
/// не пишутся. Прежние версии могли оставить файл сырого журнала Xray — он удаляется
/// при первом запуске обновлённого приложения или туннеля.
enum TunnelLocalData {
    /// `<App Group>/Tunnel`: диагностика и рабочие каталоги ядра.
    static var directory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup)?
            .appendingPathComponent("Tunnel", isDirectory: true)
    }

    /// `<App Group>/Library/Caches/Tunnel`: временные файлы ядра.
    static var cacheDirectory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup)?
            .appendingPathComponent("Library/Caches/Tunnel", isDirectory: true)
    }

    /// Файлы сырых журналов ядра, которые записывали прежние версии.
    static var legacyLogFiles: [URL] {
        guard let directory else { return [] }
        return ["xray-error.log", "xray-error.log.old"].map { directory.appendingPathComponent($0) }
    }

    /// Удаляет сырые журналы прежних версий; отсутствие файлов ошибкой не считается.
    static func removeLegacyLogs() {
        for url in legacyLogFiles where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Удаляет все служебные файлы туннеля: диагностику, журналы прежних версий и рабочие
    /// каталоги ядра. Вызывается при удалении подписки, когда туннель уже остановлен.
    static func removeAll() {
        for url in [directory, cacheDirectory].compactMap({ $0 }) where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
