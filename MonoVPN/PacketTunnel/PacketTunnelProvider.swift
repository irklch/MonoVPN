// Реализация туннеля на sing-box (Libbox). Компилируется только в сборке без флага
// MONO_CORE_XRAY; сборка с Xray использует XrayPacketTunnelProvider.swift. В один процесс
// нельзя слинковать две Go-библиотеки, поэтому одновременно собирается только одна реализация.
#if !MONO_CORE_XRAY
import Foundation
import Libbox
import NetworkExtension
import os
import WidgetKit

/// Системный VPN-туннель на ядре sing-box (Libbox).
///
/// Перед запуском туннеля приложение записывает готовую конфигурацию sing-box в общий
/// Keychain, а расширение читает её здесь. Чтение из Keychain (вместо
/// `startVPNTunnel(options:)`) позволяет системе и Настройкам перезапускать туннель,
/// в том числе когда устройство заблокировано.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    /// Счётчики трафика для главного экрана приложения (utun ищется при первом запросе).
    private let traffic = TunnelTrafficResponder()
    /// Логгер категории «PacketTunnel»; пишет только события, без адресов и секретов.
    private static let logger = Logger(subsystem: AppIdentifiers.logSubsystem, category: "PacketTunnel")

    /// Keychain с конфигурацией туннеля и последней ошибкой запуска.
    private let storage = SecureStorage()
    /// Командный сервер Libbox, в котором работает сервис sing-box; `nil`, пока ядро не запущено.
    private var commandServer: LibboxCommandServer?
    /// Мост между sing-box и NetworkExtension; создаётся лениво, потому что ему нужен `self`.
    private lazy var platformInterface = TunnelPlatformInterface(provider: self)

    /// Ставит обработчики сигналов падения Libbox до любой другой работы, чтобы получить отчёт о крэше ядра.
    override init() {
        LibboxPrepareCrashSignalHandlers()
        super.init()
    }

    /// Запускает ядро; при ошибке сохраняет её текст для приложения и виджета, останавливает ядро и пробрасывает ошибку системе.
    override func startTunnel(options _: [String: NSObject]?) async throws {
        TunnelLocalData.removeLegacyLogs()
        try? storage.remove(.lastTunnelError)
        do {
            try startCore()
            Self.logger.info("Tunnel started")
            reloadWidget()
        } catch {
            let message = TunnelErrorSanitizer.sanitize((error as NSError).localizedDescription)
            try? storage.set(message, for: .lastTunnelError)
            Self.logger.error("Tunnel start failed")
            stopCore()
            reloadWidget()
            throw error
        }
    }

    /// Вызывается системой при остановке туннеля: останавливает ядро и обновляет виджет.
    override func stopTunnel(with reason: NEProviderStopReason) async {
        Self.logger.info("Stopping tunnel, reason \(reason.rawValue, privacy: .public)")
        stopCore()
        traffic.setInterfaceName(nil)
        reloadWidget()
    }

    /// Сообщения от приложения: сейчас только запрос счётчиков трафика.
    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        completionHandler?(traffic.response(to: messageData))
    }

    /// Даёт виджету на домашнем экране подхватить новый статус, в том числе когда VPN
    /// переключают в Настройках или система перезапускает его при закрытом приложении.
    private func reloadWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentifiers.widgetKind)
    }

    // MARK: - Жизненный цикл ядра

    /// Читает конфигурацию из Keychain, настраивает Libbox (каталоги, версии, OOM-killer)
    /// и запускает сервис sing-box в командном сервере.
    private func startCore() throws {
        guard let configuration = try storage.string(for: .tunnelConfiguration), !configuration.isEmpty else {
            throw TunnelError.missingConfiguration
        }

        let paths = try TunnelPaths.prepare()
        let options = LibboxSetupOptions()
        options.basePath = paths.base.path
        options.workingPath = paths.working.path
        options.tempPath = paths.temp.path
        options.logMaxLines = 300
        options.debug = false
        options.crashReportSource = "NetworkExtension"
        options.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        options.appMarketingVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        // Позволяет sing-box сбрасывать соединения до того, как iOS убьёт расширение по лимиту памяти.
        options.oomKillerEnabled = true

        var setupError: NSError?
        LibboxSetup(options, &setupError)
        if let setupError {
            throw TunnelError.core(setupError.localizedDescription)
        }
        LibboxReinstallCrashSignalHandlers()

        var serverError: NSError?
        guard let server = LibboxNewCommandServer(platformInterface, platformInterface, &serverError) else {
            throw TunnelError.core(serverError?.localizedDescription ?? "command server")
        }
        commandServer = server
        do {
            try server.start()
            try server.startOrReloadService(configuration, options: LibboxOverrideOptions())
        } catch {
            throw TunnelError.core((error as NSError).localizedDescription)
        }
    }

    /// Закрывает сервис и командный сервер и сбрасывает состояние платформенного моста. Безопасно вызывать повторно.
    private func stopCore() {
        if let commandServer {
            try? commandServer.closeService()
            commandServer.close()
        }
        commandServer = nil
        platformInterface.reset()
    }

    /// Вызывается ядром, когда сервис просит остановить себя.
    func serviceStopRequested() {
        stopCore()
        cancelTunnelWithError(nil)
    }
}
#endif
