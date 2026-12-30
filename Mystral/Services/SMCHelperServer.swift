import Foundation
import Darwin
import IOKit
import os

private let logger = Logger(subsystem: "com.fexxdev.Mystral", category: "SMCHelper")

/// The helper's end of the socket. It does nothing on its own: the SMC is read when the
/// app asks, and with no app connected no timer runs at all.
///
/// Everything happens on `queue`, which the helper also uses for power notifications, so
/// SMC access is never concurrent.
final class SMCHelperServer: @unchecked Sendable {
    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var buffer = Data()
        var lastMessage = Date()

        init(fd: Int32, source: DispatchSourceRead) {
            self.fd = fd
            self.source = source
        }
    }

    /// The app needs one connection. The margin is for a relaunch, where the old and the
    /// new app overlap; the limit keeps a misbehaving process from piling them up.
    static let maxClients = 8
    static let maxReadFailures = 3

    private let smc: SMCServiceProtocol
    private let path: String
    private let allowedUID: uid_t
    private let queue: DispatchQueue
    private let heartbeatTimeout: TimeInterval
    private let onRestart: () -> Void

    private var listener: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    private var watchdog: DispatchSourceTimer?
    /// True while the fans may be under our control because an app asked for it.
    private var isControllingFans = false
    private var readFailures = 0

    init(smc: SMCServiceProtocol, path: String = SMCIPC.socketPath, allowedUID: uid_t, queue: DispatchQueue,
         heartbeatTimeout: TimeInterval = SMCHelperMode.heartbeatTimeout, onRestart: @escaping () -> Void) {
        self.smc = smc
        self.path = path
        self.allowedUID = allowedUID
        self.queue = queue
        self.heartbeatTimeout = heartbeatTimeout
        self.onRestart = onRestart
    }

    func start() throws {
        let fd = try SMCIPC.makeSocket()
        do {
            unlink(path) // left behind by a helper that was killed
            let previousMask = umask(0o177)
            let bound = try SMCIPC.withAddress(path) { Darwin.bind(fd, $0, $1) }
            let bindError = errno
            umask(previousMask)
            guard bound == 0 else { throw SMCIPC.IPCError.system("bind", bindError) }
            guard chown(path, allowedUID, gid_t.max) == 0 else { throw SMCIPC.IPCError.system("chown", errno) }
            guard listen(fd, 8) == 0 else { throw SMCIPC.IPCError.system("listen", errno) }
        } catch {
            close(fd)
            throw error
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients(on: fd) }
        source.setCancelHandler { close(fd) }
        listener = source
        source.resume()
    }

    /// Closes the socket. Call on `queue`; giving the fans back is up to the caller.
    func stop() {
        listener?.cancel()
        listener = nil
        watchdog?.cancel()
        watchdog = nil
        for client in clients.values {
            shutdown(client.fd, SHUT_RDWR)
            client.source.cancel()
        }
        clients.removeAll()
        unlink(path)
    }

    // MARK: - Connections

    private func acceptClients(on listenerFD: Int32) {
        while true {
            let fd = accept(listenerFD, nil, nil)
            guard fd >= 0 else { return }
            guard SMCIPC.peerUID(of: fd) == allowedUID, clients.count < Self.maxClients else {
                logger.warning("SMCHelper — refused a connection")
                close(fd)
                continue
            }
            SMCIPC.configure(fd)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.receive(from: fd) }
            source.setCancelHandler { close(fd) }
            clients[fd] = Client(fd: fd, source: source)
            source.resume()
            startWatchdog()
        }
    }

    private func receive(from fd: Int32) {
        guard let client = clients[fd] else { return }
        do {
            let isOpen = try SMCIPC.receiveAvailable(from: fd, into: &client.buffer)
            while let message = try SMCIPC.nextMessage(in: &client.buffer, limit: SMCIPC.maxCommandBytes) {
                client.lastMessage = Date()
                try handle(message, from: client)
            }
            if !isOpen { drop(client, reason: "app disconnected") }
        } catch {
            drop(client, reason: error.localizedDescription)
        }
    }

    /// Without the app nobody updates the fan speed, so the fans go back to macOS as soon
    /// as the last connection is gone, whether the app quit, crashed or hung. An app that is
    /// still there reconnects, and takes control again because the connection is new.
    private func drop(_ client: Client, reason: String) {
        guard clients.removeValue(forKey: client.fd) != nil else { return }
        shutdown(client.fd, SHUT_RDWR) // the app must notice now; the cancel handler closes later
        client.source.cancel()
        logger.info("SMCHelper — connection closed: \(reason, privacy: .public)")
        guard clients.isEmpty else { return }
        watchdog?.cancel()
        watchdog = nil
        if isControllingFans {
            logger.info("SMCHelper — no app connected; restoring automatic fan control")
            SMCHelperMode.restoreAutoMode(smc: smc)
            isControllingFans = false
        }
    }

    /// A crash closes the connection; an app that hangs does not.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let period = min(SMCHelperMode.watchdogInterval, heartbeatTimeout)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            for client in self.clients.values where now.timeIntervalSince(client.lastMessage) >= self.heartbeatTimeout {
                self.drop(client, reason: "no message from the app for \(Int(self.heartbeatTimeout)) s")
            }
        }
        watchdog = timer
        timer.resume()
    }

    // MARK: - Commands

    private func handle(_ message: Data, from client: Client) throws {
        guard let command = try? JSONDecoder().decode(SMCHelperMode.Command.self, from: message), command.isValid else {
            throw SMCIPC.IPCError.invalidMessage
        }
        do {
            // isValid already bounds index and value for every action.
            switch command.action {
            case "read":
                try SMCIPC.send(SMCIPC.frame(readSMC()), to: client.fd, timeout: 1)
                // A curve must not run on readings we do not have.
                if readFailures >= Self.maxReadFailures { throw SMCError.readError(kIOReturnNotResponding) }
            case "setFanSpeed":
                isControllingFans = true
                try smc.setFanSpeed(index: command.index, percentage: command.value ?? 0)
            case "setFanMode":
                isControllingFans = true
                try smc.setFanMode(index: command.index, mode: FanMode(rawValue: Int(command.value ?? 0)) ?? .auto)
            case "setForcedMode":
                let forced = (command.value ?? 0) > 0
                isControllingFans = forced
                try smc.setForcedMode(fanCount: command.index, forced: forced)
                logger.debug("SMCHelper — forced mode \(forced, privacy: .public) for \(command.index, privacy: .public) fans")
            case "restart":
                logger.info("SMCHelper — restart command received, exiting for launchd relaunch")
                onRestart()
            default: break // heartbeat: receiving it is the point
            }
        } catch where command.action == "read" {
            throw error
        } catch {
            logger.error("SMCHelper — \(command.action, privacy: .public) fan=\(command.index, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The encoded readings, or nothing when the SMC cannot be read.
    private func readSMC() -> Data {
        do {
            let data = SMCHelperMode.SMCData(sensors: try smc.getAllSensors(), fans: try smc.getAllFans())
            let encoded = try JSONEncoder().encode(data)
            readFailures = 0
            return encoded
        } catch {
            readFailures += 1
            logger.error("SMCHelper — SMC read error (#\(self.readFailures)): \(error.localizedDescription, privacy: .public)")
            return Data()
        }
    }
}
