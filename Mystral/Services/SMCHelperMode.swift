import Foundation
import IOKit
import IOKit.pwr_mgt
import os

private let logger = Logger(subsystem: "com.fexxdev.Mystral", category: "SMCHelper")

enum SMCHelperMode {
    static let helperVersionEnvironmentKey = "MYSTRAL_HELPER_VERSION"
    static let helperRevisionEnvironmentKey = "MYSTRAL_HELPER_REVISION"

    /// State the C system-power callback needs (it can't capture context). Set once in
    /// run(); read only from the callback, which runs on the helper's serial queue.
    nonisolated(unsafe) fileprivate static var rootPowerPort: io_connect_t = 0
    nonisolated(unsafe) fileprivate static var powerServer: SMCHelperServer?

    static var appVersion: String {
        ProcessInfo.processInfo.environment[helperVersionEnvironmentKey]
            ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? "0"
    }

    static var helperRevision: String {
        ProcessInfo.processInfo.environment[helperRevisionEnvironmentKey]
            ?? Bundle.main.infoDictionary?["CFBundleVersion"] as? String
            ?? appVersion
    }

    struct SMCData: Codable {
        struct SensorData: Codable {
            let key: String
            let temperature: Double
        }
        struct FanData: Codable {
            let id: Int
            let name: String
            let currentRPM: Int
            let targetRPM: Int
            let minRPM: Int
            let maxRPM: Int
            let mode: Int
        }
        let sensors: [SensorData]
        let fans: [FanData]

        init(sensors: [Sensor], fans: [Fan]) {
            self.sensors = sensors.map { SensorData(key: $0.id, temperature: $0.temperature) }
            self.fans = fans.map {
                FanData(id: $0.id, name: $0.name, currentRPM: $0.currentRPM, targetRPM: $0.targetRPM,
                        minRPM: $0.minRPM, maxRPM: $0.maxRPM, mode: $0.mode.rawValue)
            }
        }
    }

    struct Command: Codable {
        let action: String
        let index: Int
        let value: Double?

        var isValid: Bool {
            switch action {
            case "read", "heartbeat", "wake":
                return index == 0 && value == nil
            case "setFanSpeed":
                guard let value else { return false }
                return index >= 0 && index < maxFans && value.isFinite && (0...100).contains(value)
            case "setFanMode":
                guard let value else { return false }
                return index >= 0 && index < maxFans && value.isFinite && (value == 0 || value == 1)
            case "setForcedMode":
                guard let value else { return false }
                return index >= 1 && index <= maxFans && value.isFinite && (value == 0 || value == 1)
            case "restart":
                return index == 0 && value == nil
            default:
                return false
            }
        }
    }

    /// Without a message from the app for this long, the helper drops the connection and
    /// hands the fans back to macOS: a hung app must not leave them at a stale speed.
    static let heartbeatTimeout: TimeInterval = 8
    /// Fan indices a command may name: 0 to 7.
    static let maxFans = 8
    /// How often the helper checks for that, while an app is connected.
    static let watchdogInterval: TimeInterval = 2

    static func run() -> Never {
        guard let uidString = ProcessInfo.processInfo.environment[SMCIPC.uidEnvironmentKey],
              let allowedUID = UInt32(uidString) else {
            logger.error("SMCHelper — no user configured in the launchd plist")
            exit(1)
        }
        logger.info("SMCHelper starting — pid=\(getpid(), privacy: .public), version=\(appVersion, privacy: .public)")

        // Keeps macOS from delaying our replies during display sleep.
        let activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "SMC helper must answer the app without interruption"
        )

        let smc: SMCService
        do {
            smc = try SMCService()
            logger.info("SMCHelper — SMC opened successfully")
        } catch {
            logger.error("SMCHelper — SMC open failed: \(error.localizedDescription, privacy: .public)")
            exit(1)
        }

        // A helper restart must never inherit the previous forced setpoint.
        restoreAutoMode(smc: smc)

        let queue = DispatchQueue(label: "com.fexxdev.Mystral.helper", qos: .userInitiated)
        let server = SMCHelperServer(smc: smc, allowedUID: allowedUID, queue: queue, onRestart: {
            // Exit and let the launchd daemon's KeepAlive relaunch the on-disk binary.
            unlink(SMCIPC.socketPath)
            exit(0)
        })

        signal(SIGHUP, SIG_IGN)
        let sigSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        signal(SIGTERM, SIG_IGN)
        sigSource.setEventHandler {
            logger.info("SMCHelper — SIGTERM received, restoring auto mode and cleaning up")
            restoreAutoMode(smc: smc)
            server.stop()
            exit(0)
        }
        sigSource.resume()

        registerForSleepNotifications(server: server, queue: queue)
        do {
            try server.start()
        } catch {
            logger.error("SMCHelper — cannot open the socket: \(error.localizedDescription, privacy: .public)")
            exit(1)
        }

        withExtendedLifetime((activityToken, server, sigSource)) {
            dispatchMain()
        }
    }

    /// Registers the helper for system-power notifications so it restores auto fan mode
    /// just before the Mac sleeps (issue #2). Delivery is bound to the helper's serial
    /// `queue`, so the callback never races the server's SMC access.
    private static func registerForSleepNotifications(server: SMCHelperServer, queue: DispatchQueue) {
        powerServer = server
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = 0
        let port = IORegisterForSystemPower(nil, &notifyPort, mystralSleepWakeCallback, &notifier)
        guard port != 0, let notifyPort else {
            logger.error("SMCHelper — IORegisterForSystemPower failed; sleep auto-restore disabled")
            return
        }
        rootPowerPort = port
        IONotificationPortSetDispatchQueue(notifyPort, queue)
        logger.info("SMCHelper — registered for system sleep/wake power notifications")
    }

    /// Hand fan control back to macOS auto mode (releases the forced setpoint the SMC
    /// otherwise holds), so the firmware idles the fans instead of keeping them at the last
    /// forced RPM (issue #2). Goes through every index a command may name instead of asking
    /// the SMC how many fans there are: it must also work when the SMC cannot be read.
    static func restoreAutoMode(smc: SMCServiceProtocol) {
        do {
            try smc.setForcedMode(fanCount: maxFans, forced: false)
        } catch {
            logger.error("SMCHelper — failed to restore automatic fan control: \(error.localizedDescription)")
        }
    }

    /// Routes a system-power message: before sleep the fans go back to macOS (issue #2),
    /// after wake, or when the sleep was called off, the app may take them again. Returns
    /// whether the message is a sleep query/notification the caller must acknowledge with
    /// `IOAllowPowerChange` — failing to ack stalls sleep ~30s. IOKit-free so it's
    /// unit-testable.
    @discardableResult
    static func handlePowerMessage(_ messageType: UInt32, server: SMCHelperServer?) -> Bool {
        switch messageType {
        case kMystralMsgSystemWillSleep:
            logger.info("SMCHelper — system will sleep, restoring auto fan mode")
            server?.systemWillSleep()
            return true
        case kMystralMsgCanSystemSleep:
            return true // never veto idle sleep; ack only
        case kMystralMsgSystemWillNotSleep, kMystralMsgSystemHasPoweredOn:
            server?.systemDidWake()
            return false
        default:
            return false
        }
    }
}

// IOKit's kIOMessage* power constants are nested function-like C macros
// (`iokit_common_msg(x)` = `(UInt32)(sys_iokit | x)`, with `sys_iokit = 0x38 << 26`)
// that Swift's importer can't translate, so reconstruct the ones we handle.
// See <IOKit/IOMessage.h>.
private let kMystralMsgCanSystemSleep: UInt32 = (0x38 << 26) | 0x270  // 0xE0000270
private let kMystralMsgSystemWillSleep: UInt32 = (0x38 << 26) | 0x280 // 0xE0000280
private let kMystralMsgSystemWillNotSleep: UInt32 = (0x38 << 26) | 0x290 // 0xE0000290
private let kMystralMsgSystemHasPoweredOn: UInt32 = (0x38 << 26) | 0x300 // 0xE0000300

/// C-compatible (`@convention(c)`) system-power callback — captures nothing, so it reads
/// the server and root port from `SMCHelperMode`'s static storage and delegates the
/// (unit-tested) routing to `handlePowerMessage`. Its only job here is the IOKit ack.
private func mystralSleepWakeCallback(_ refcon: UnsafeMutableRawPointer?,
                                      _ service: io_service_t,
                                      _ messageType: UInt32,
                                      _ messageArgument: UnsafeMutableRawPointer?) {
    if SMCHelperMode.handlePowerMessage(messageType, server: SMCHelperMode.powerServer) {
        IOAllowPowerChange(SMCHelperMode.rootPowerPort, Int(bitPattern: messageArgument))
    }
}
