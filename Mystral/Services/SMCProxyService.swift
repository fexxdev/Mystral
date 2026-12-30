import Foundation
import os

private let logger = Logger(subsystem: "com.fexxdev.Mystral", category: "SMCProxyService")

enum SMCProxyError: Error, LocalizedError {
    case helperNotResponding
    case helperCannotReadSMC

    var errorDescription: String? {
        switch self {
        case .helperNotResponding: "SMC helper process is not responding"
        case .helperCannotReadSMC: "SMC helper cannot read the SMC"
        }
    }
}

/// The SMC as the app sees it: through the helper. `refresh()` fetches the readings once
/// per polling tick; the getters return what it fetched.
///
/// Used from the main actor only.
final class SMCProxyService: SMCServiceProtocol, @unchecked Sendable {
    private let connection: SMCHelperConnection
    private var cachedSensors: [Sensor] = []
    private var cachedFans: [Fan] = []
    private let startUptime = ProcessInfo.processInfo.systemUptime
    private static let staleThreshold: TimeInterval = 10
    private static let startupGrace: TimeInterval = 60
    private var lastRefreshUptime: TimeInterval?
    private var wakeGraceDeadline: TimeInterval = 0
    private var lastSeenConnection = 0

    init(connection: SMCHelperConnection = SMCHelperConnection()) {
        self.connection = connection
    }

    /// Asks the helper for new readings. On failure the previous ones stay in place until
    /// they are too old. Returns true when the helper connection is new, which means the
    /// fans are on automatic control.
    @MainActor
    func refresh() async -> Bool {
        do {
            let data = try await connection.read()
            cachedSensors = data.sensors.map {
                Sensor(id: $0.key, name: SensorRegistry.nameForKey($0.key), temperature: $0.temperature)
            }
            cachedFans = data.fans.map {
                Fan(id: $0.id, name: $0.name, currentRPM: $0.currentRPM, targetRPM: $0.targetRPM,
                    minRPM: $0.minRPM, maxRPM: $0.maxRPM, mode: FanMode(rawValue: $0.mode) ?? .auto)
            }
            lastRefreshUptime = ProcessInfo.processInfo.systemUptime
        } catch {
            logger.info("refresh failed: \(error.localizedDescription, privacy: .public)")
        }
        let current = connection.connectionCount
        defer { lastSeenConnection = current }
        return current != lastSeenConnection
    }

    func getAllSensors() throws -> [Sensor] {
        try checkFreshness()
        return cachedSensors
    }

    func readTemperature(key: String) throws -> Double {
        try checkFreshness()
        return cachedSensors.first { $0.id == key }?.temperature ?? 0
    }

    func getAllFans() throws -> [Fan] {
        try checkFreshness()
        return cachedFans
    }

    func readFanSpeed(index: Int) throws -> Int {
        try checkFreshness()
        return cachedFans.first { $0.id == index }?.currentRPM ?? 0
    }

    func setFanSpeed(index: Int, percentage: Double) throws {
        try send(SMCHelperMode.Command(action: "setFanSpeed", index: index, value: percentage))
    }

    func setFanMode(index: Int, mode: FanMode) throws {
        try send(SMCHelperMode.Command(action: "setFanMode", index: index, value: Double(mode.rawValue)))
    }

    func setForcedMode(fanCount: Int, forced: Bool) throws {
        try send(SMCHelperMode.Command(action: "setForcedMode", index: fanCount, value: forced ? 1 : 0))
    }

    func heartbeat() throws {
        try send(SMCHelperMode.Command(action: "heartbeat", index: 0, value: nil))
    }

    /// The helper needs a moment after launch and after wake; until then old or missing
    /// readings are not a failure.
    private func checkFreshness() throws {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastRefreshUptime, now - last <= Self.staleThreshold { return }
        guard now < wakeGraceDeadline || now - startUptime <= Self.startupGrace else {
            throw SMCProxyError.helperNotResponding
        }
    }

    /// The helper gave the fans back before the sleep and ignores fan commands until it knows
    /// that the Mac is awake. The system tells it too; this makes sure.
    func notifyWake(systemSlept: Bool) {
        if systemSlept {
            connection.connectAndSend(SMCHelperMode.Command(action: "wake", index: 0, value: nil))
        }
        wakeGraceDeadline = ProcessInfo.processInfo.systemUptime + 15
        logger.info("Wake notification received — granting 15s grace for helper to resume")
    }

    /// Asks the helper to exit so the launchd daemon's KeepAlive relaunches it (the manual
    /// restart button).
    func requestRestart() {
        connection.connectAndSend(SMCHelperMode.Command(action: "restart", index: 0, value: nil))
        logger.info("requestRestart — asked the helper to restart")
    }

    private func send(_ command: SMCHelperMode.Command) throws {
        guard command.isValid else { throw SMCProxyError.helperNotResponding }
        try connection.send(command)
    }
}
