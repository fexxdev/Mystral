import Foundation
import Darwin

/// The channel between the app and its privileged helper: a Unix-domain socket.
///
/// Nothing here touches the disk while Mystral runs. Up to 1.1.10 the two exchanged
/// files, several every two seconds, which added up to gigabytes written per day.
///
/// The socket lives in `/var/run`, where only root can create files, so no user process
/// can plant something in its place. It is readable and writable by one user only, and
/// each side checks who is at the other end.
///
/// A message is a 4-byte big-endian length followed by that many bytes of JSON. The app
/// sends `SMCHelperMode.Command`s; only `read` has a reply, an `SMCHelperMode.SMCData`
/// or an empty message when the SMC could not be read.
enum SMCIPC {
    static let uidEnvironmentKey = "MYSTRAL_IPC_UID"
    static let socketPath = "/var/run/com.fexxdev.Mystral.helper.sock"

    static let maxCommandBytes = 4096
    static let maxReplyBytes = 1 << 20
    private static let headerBytes = 4
    /// Room for a whole reply, so the sender does not have to wait for the reader.
    private static let socketBufferBytes: Int32 = 256 * 1024

    enum IPCError: Error, LocalizedError {
        case system(String, Int32)
        case notConnected
        case untrustedPeer
        case invalidMessage

        var errorDescription: String? {
            switch self {
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            case .notConnected: "Not connected to the SMC helper"
            case .untrustedPeer: "The process at the other end of the socket is not trusted"
            case .invalidMessage: "Invalid message on the helper socket"
            }
        }
    }

    // MARK: - Messages

    static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        return Data(bytes: &length, count: headerBytes) + payload
    }

    /// Takes the first complete message out of `buffer`, or returns nil if more bytes are needed.
    static func nextMessage(in buffer: inout Data, limit: Int) throws -> Data? {
        guard buffer.count >= headerBytes else { return nil }
        let length = buffer.prefix(headerBytes).reduce(0) { $0 << 8 | Int($1) }
        guard length <= limit else { throw IPCError.invalidMessage }
        guard buffer.count >= headerBytes + length else { return nil }
        let message = Data(buffer.dropFirst(headerBytes).prefix(length))
        buffer = Data(buffer.dropFirst(headerBytes + length))
        return message
    }

    // MARK: - Sockets

    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.system("socket", errno) }
        configure(fd)
        return fd
    }

    /// Accepted sockets need this too: they do not inherit every option.
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        // Writing to a peer that went away must be an error, not a signal that kills us.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var size = socketBufferBytes
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    static func withAddress<Result>(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
    ) throws -> Result {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw IPCError.system("socket path", ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func peerUID(of fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    /// Sends all of `data`, waiting at most `timeout` seconds for a reader that is behind.
    static func send(_ data: Data, to fd: Int32, timeout: TimeInterval) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = Darwin.send(fd, raw.baseAddress! + sent, raw.count - sent, MSG_DONTWAIT)
                if count > 0 { sent += count; continue }
                let code = errno
                if count < 0, code == EINTR { continue }
                guard count < 0, code == EAGAIN || code == ENOBUFS else { throw IPCError.system("send", code) }
                guard wait(for: Int16(POLLOUT), on: fd, timeout: timeout) else {
                    throw IPCError.system("send", ETIMEDOUT)
                }
            }
        }
    }

    /// Waits for one whole message, at most `timeout` seconds between two pieces of it.
    static func receive(from fd: Int32, limit: Int, timeout: TimeInterval) throws -> Data {
        var buffer = Data()
        while true {
            if let message = try nextMessage(in: &buffer, limit: limit) { return message }
            guard wait(for: Int16(POLLIN), on: fd, timeout: timeout) else {
                throw IPCError.system("recv", ETIMEDOUT)
            }
            guard try receiveAvailable(from: fd, into: &buffer) else { throw IPCError.notConnected }
        }
    }

    /// Appends what has arrived so far. False when the other end has closed.
    static func receiveAvailable(from fd: Int32, into buffer: inout Data) throws -> Bool {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = recv(fd, &chunk, chunk.count, MSG_DONTWAIT)
            if count > 0 { buffer.append(contentsOf: chunk[0..<count]); return true }
            if count == 0 { return false }
            let code = errno
            if code == EINTR { continue }
            if code == EAGAIN { return true }
            throw IPCError.system("recv", code)
        }
    }

    private static func wait(for events: Int16, on fd: Int32, timeout: TimeInterval) -> Bool {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        return poll(&descriptor, 1, Int32(timeout * 1000)) > 0
    }

    // MARK: - Files of older versions

    static var legacyDirectoryPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mystral/ipc", isDirectory: true).path
    }

    /// Deletes the files the app and the helper exchanged up to 1.1.10. Only those: a
    /// directory with anything else in it stays.
    static func removeLegacyDirectory(at path: String = legacyDirectoryPath) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: path) else { return }
        let known: Set = ["smc-data.json", "helper.pid", "diagnostics.log", "helper-stdout.log", "helper-stderr.log"]
        for name in names where known.contains(name) || (name.hasPrefix(".") && name.hasSuffix(".tmp")) {
            _ = unlink("\(path)/\(name)")
        }
        let commands = "\(path)/commands"
        for name in (try? fm.contentsOfDirectory(atPath: commands)) ?? [] where name.hasSuffix(".json") {
            _ = unlink("\(commands)/\(name)")
        }
        _ = rmdir(commands)
        _ = rmdir(path)
    }
}
