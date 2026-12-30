import Foundation
import Darwin

/// The app's end of the helper socket.
///
/// Commands are sent from the calling thread: they are a few bytes and the socket has room
/// for them. Reading waits for the helper, so it happens on a private queue, which is also
/// the only place that opens and closes the socket.
final class SMCHelperConnection: @unchecked Sendable {
    /// Long enough for the helper to finish switching the fans to forced mode first,
    /// which can take 2.5 seconds with two fans.
    static let replyTimeout: TimeInterval = 5
    private static let sendTimeout: TimeInterval = 0.2

    private let path: String
    private let helperUID: uid_t
    private let queue = DispatchQueue(label: "com.fexxdev.Mystral.helper-connection", qos: .userInitiated)

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var isBroken = false
    private var connections = 0

    /// Goes up with every new connection. The helper gives the fans back when a connection
    /// ends, so a new one means control has to be taken again.
    var connectionCount: Int { lock.withLock { connections } }

    init(path: String = SMCIPC.socketPath, helperUID: uid_t = 0) {
        self.path = path
        self.helperUID = helperUID
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    /// Sends a command over the open connection. Never opens one.
    func send(_ command: SMCHelperMode.Command) throws {
        let message = SMCIPC.frame(try JSONEncoder().encode(command))
        try lock.withLock {
            guard fd >= 0, !isBroken else { throw SMCIPC.IPCError.notConnected }
            do {
                try SMCIPC.send(message, to: fd, timeout: Self.sendTimeout)
            } catch {
                // Part of the message may be out, so the stream is unusable. The queue closes it.
                isBroken = true
                shutdown(fd, SHUT_RDWR)
                throw error
            }
        }
    }

    /// Asks the helper for the current readings, connecting first when needed.
    func read() async throws -> SMCHelperMode.SMCData {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.readOnQueue() })
            }
        }
    }

    /// Connects when needed and sends, for commands that must get through on their own.
    func connectAndSend(_ command: SMCHelperMode.Command) {
        queue.async {
            try? self.connectIfNeeded()
            try? self.send(command)
        }
    }

    private func readOnQueue() throws -> SMCHelperMode.SMCData {
        let request = SMCHelperMode.Command(action: "read", index: 0, value: nil)
        try connectIfNeeded()
        do {
            try send(request)
        } catch {
            // The helper restarted since the last read: the first write finds out.
            try connectIfNeeded()
            try send(request)
        }
        do {
            let reply = try SMCIPC.receive(from: lock.withLock { fd }, limit: SMCIPC.maxReplyBytes, timeout: Self.replyTimeout)
            guard !reply.isEmpty else { throw SMCProxyError.helperCannotReadSMC }
            return try JSONDecoder().decode(SMCHelperMode.SMCData.self, from: reply)
        } catch SMCProxyError.helperCannotReadSMC {
            throw SMCProxyError.helperCannotReadSMC
        } catch {
            // A reply that comes later must not be taken for the next one.
            disconnect()
            throw error
        }
    }

    private func connectIfNeeded() throws {
        if lock.withLock({ fd >= 0 && !isBroken }) { return }
        disconnect()
        let new = try SMCIPC.makeSocket()
        do {
            let result = try SMCIPC.withAddress(path) { Darwin.connect(new, $0, $1) }
            guard result == 0 else { throw SMCIPC.IPCError.system("connect", errno) }
            guard SMCIPC.peerUID(of: new) == helperUID else { throw SMCIPC.IPCError.untrustedPeer }
        } catch {
            close(new)
            throw error
        }
        lock.withLock {
            fd = new
            isBroken = false
            connections += 1
        }
    }

    private func disconnect() {
        lock.withLock {
            if fd >= 0 { close(fd) }
            fd = -1
            isBroken = false
        }
    }
}
