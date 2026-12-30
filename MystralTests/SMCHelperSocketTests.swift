import XCTest
@testable import Mystral

/// The app and the helper talking over a real socket, with a mock SMC behind the helper.
final class SMCHelperSocketTests: XCTestCase {
    private final class CountingSMC: SMCServiceProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var failing = false
        private var mode = FanMode.auto
        private var readDelay: TimeInterval = 0
        private let base = MockSMCService()

        var calls: [String] { lock.withLock { log } }
        func setFailing(_ value: Bool) { lock.withLock { failing = value } }
        func setMode(_ value: FanMode) { lock.withLock { mode = value } }
        func setReadDelay(_ value: TimeInterval) { lock.withLock { readDelay = value } }
        func count(_ call: String) -> Int { calls.filter { $0 == call }.count }
        private func record(_ call: String) { lock.withLock { log.append(call) } }

        func getAllSensors() throws -> [Sensor] {
            record("read")
            Thread.sleep(forTimeInterval: lock.withLock { readDelay })
            if lock.withLock({ failing }) { throw SMCError.keyNotFound("TEST") }
            return base.sensors
        }
        func readTemperature(key: String) throws -> Double { 0 }
        func getAllFans() throws -> [Fan] {
            let mode = lock.withLock { self.mode }
            return base.fans.map { var fan = $0; fan.mode = mode; return fan }
        }
        func readFanSpeed(index: Int) throws -> Int { 0 }
        func setFanSpeed(index: Int, percentage: Double) throws { record("speed \(index) \(Int(percentage))") }
        func setFanMode(index: Int, mode: FanMode) throws { record("mode \(index) \(mode.rawValue)") }
        func setForcedMode(fanCount: Int, forced: Bool) throws { record("forced \(forced)") }
        func heartbeat() throws {}
    }

    private let smc = CountingSMC()
    private let queue = DispatchQueue(label: "SMCHelperSocketTests")
    private var path = ""
    private var server: SMCHelperServer?

    override func setUp() {
        // Short on purpose: a socket path holds at most 103 bytes.
        path = NSTemporaryDirectory() + "m\(UUID().uuidString.prefix(8)).sock"
    }

    override func tearDown() {
        stopServer()
    }

    private func startServer(allowedUID: uid_t = getuid(), timeout: TimeInterval = 8,
                             onRestart: @escaping () -> Void = {}) throws {
        let server = SMCHelperServer(smc: smc, path: path, allowedUID: allowedUID, queue: queue,
                                     heartbeatTimeout: timeout, onRestart: onRestart)
        try queue.sync { try server.start() }
        self.server = server
    }

    private func stopServer() {
        queue.sync { server?.stop() }
        server = nil
    }

    private func makeConnection(helperUID: uid_t = getuid()) -> SMCHelperConnection {
        SMCHelperConnection(path: path, helperUID: helperUID)
    }

    private func waitUntil(_ what: String, isolation: isolated (any Actor)? = #isolation,
                           _ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: - Readings and commands

    func testReadReturnsTheHelpersReadings() async throws {
        try startServer()
        let data = try await makeConnection().read()
        XCTAssertEqual(data.sensors.map(\.key), ["Tp09", "Tp01"])
        XCTAssertEqual(data.sensors.map(\.temperature), [45, 62])
        XCTAssertEqual(data.fans.map(\.maxRPM), [5500, 5500])
    }

    func testTheSMCIsReadOnlyWhenTheAppAsks() async throws {
        try startServer()
        let connection = makeConnection()
        XCTAssertEqual(smc.calls, [])
        _ = try await connection.read()
        _ = try await connection.read()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(smc.calls, ["read", "read"])
    }

    func testCommandsReachTheSMCInOrder() async throws {
        try startServer()
        let connection = makeConnection()
        _ = try await connection.read()
        try connection.send(.init(action: "setForcedMode", index: 2, value: 1))
        try connection.send(.init(action: "setFanSpeed", index: 0, value: 40))
        try connection.send(.init(action: "setFanSpeed", index: 1, value: 55))
        await waitUntil("commands applied") { self.smc.calls.count == 4 }
        XCTAssertEqual(smc.calls, ["read", "forced true", "speed 0 40", "speed 1 55"])
    }

    func testLargeReplyArrivesWhole() async throws {
        let payload = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0) })
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (writer, reader) = (fds[0], fds[1])
        defer { close(writer); close(reader) }
        let sent = expectation(description: "sent")
        queue.async {
            try? SMCIPC.send(SMCIPC.frame(payload), to: writer, timeout: 2)
            sent.fulfill()
        }
        XCTAssertEqual(try SMCIPC.receive(from: reader, limit: SMCIPC.maxReplyBytes, timeout: 2), payload)
        await fulfillment(of: [sent], timeout: 2)
    }

    func testRestartCommandReachesTheHelper() async throws {
        let restarted = expectation(description: "restart")
        try startServer(onRestart: { restarted.fulfill() })
        makeConnection().connectAndSend(.init(action: "restart", index: 0, value: nil))
        await fulfillment(of: [restarted], timeout: 2)
    }

    // MARK: - Giving the fans back

    func testFansGoBackToMacOSWhenTheAppDisappears() async throws {
        try startServer()
        var connection: SMCHelperConnection? = makeConnection()
        _ = try await connection?.read()
        try connection?.send(.init(action: "setForcedMode", index: 2, value: 1))
        await waitUntil("forced") { self.smc.calls.last == "forced true" }
        connection = nil // what a crash looks like from here
        await waitUntil("given back") { self.smc.calls.last == "forced false" }
    }

    func testAnAppThatOnlyReadLeavesTheFansAlone() async throws {
        try startServer()
        var connection: SMCHelperConnection? = makeConnection()
        _ = try await connection?.read()
        connection = nil
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(smc.calls, ["read"])
    }

    func testFansStayWithTheOtherAppWhenOneOfTwoLeaves() async throws {
        try startServer()
        let staying = makeConnection()
        var leaving: SMCHelperConnection? = makeConnection()
        _ = try await staying.read()
        _ = try await leaving?.read()
        try staying.send(.init(action: "setForcedMode", index: 2, value: 1))
        leaving = nil
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(smc.calls.last, "forced true")
    }

    func testAHungAppLosesTheFansAndGetsThemBackWithANewConnection() async throws {
        try startServer(timeout: 0.3)
        let connection = makeConnection()
        _ = try await connection.read()
        try connection.send(.init(action: "setForcedMode", index: 2, value: 1))
        await waitUntil("given back") { self.smc.calls.last == "forced false" }
        XCTAssertEqual(connection.connectionCount, 1)
        _ = try await connection.read()
        XCTAssertEqual(connection.connectionCount, 2, "the app must be able to tell it lost control")
    }

    func testHeartbeatsKeepTheConnection() async throws {
        try startServer(timeout: 0.5)
        let connection = makeConnection()
        _ = try await connection.read()
        try connection.send(.init(action: "setForcedMode", index: 2, value: 1))
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(100))
            try connection.send(.init(action: "heartbeat", index: 0, value: nil))
        }
        XCTAssertEqual(smc.calls, ["read", "forced true"])
    }

    func testFansGoBackToMacOSWhenTheSMCCannotBeRead() async throws {
        try startServer()
        let connection = makeConnection()
        _ = try await connection.read()
        try connection.send(.init(action: "setForcedMode", index: 2, value: 1))
        smc.setFailing(true)
        for _ in 0..<SMCHelperServer.maxReadFailures {
            do {
                _ = try await connection.read()
                XCTFail("a failed read must not look like a reading")
            } catch {}
        }
        await waitUntil("given back") { self.smc.calls.last == "forced false" }
        smc.setFailing(false)
        let recovered = try await connection.read()
        XCTAssertEqual(recovered.sensors.count, 2)
    }

    /// One client that sends a lot must not keep the others, or the watchdog, waiting.
    func testAFloodOfRequestsDoesNotHoldUpAnotherApp() async throws {
        smc.setReadDelay(0.01)
        try startServer()
        let app = makeConnection()
        _ = try await app.read()
        let flooder = try SMCIPC.makeSocket()
        defer { close(flooder) }
        XCTAssertEqual(try SMCIPC.withAddress(path) { connect(flooder, $0, $1) }, 0)
        let request = SMCIPC.frame(Data(#"{"action":"read","index":0}"#.utf8))
        try SMCIPC.send((0..<300).reduce(into: Data()) { data, _ in data.append(request) }, to: flooder, timeout: 1)
        await waitUntil("flood started") { self.smc.calls.count > 3 }
        let start = Date()
        _ = try await app.read()
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "300 requests of 10 ms each were waiting")
    }

    func testConnectionsAreLimited() async throws {
        try startServer()
        var kept: [SMCHelperConnection] = []
        for _ in 0..<SMCHelperServer.maxClients {
            kept.append(makeConnection())
            _ = try await kept.last?.read()
        }
        do {
            _ = try await makeConnection().read()
            XCTFail("one connection too many")
        } catch {}
        _ = try await kept[0].read()
    }

    // MARK: - Sleep (issue #2)

    // Driven with the real IOKit message numbers from <IOKit/IOMessage.h>, as the power
    // callback does it. The result says whether the message must be acknowledged; without
    // that the Mac waits about 30 s before it sleeps.

    private func sendPowerMessage(_ message: UInt32) -> Bool {
        queue.sync { SMCHelperMode.handlePowerMessage(message, server: server) }
    }

    func testFansStayWithMacOSFromJustBeforeSleepUntilWake() async throws {
        try startServer()
        let connection = makeConnection()
        _ = try await connection.read()
        try connection.send(.init(action: "setForcedMode", index: 2, value: 1))
        await waitUntil("forced") { self.smc.calls.last == "forced true" }

        XCTAssertTrue(sendPowerMessage(0xE000_0280)) // kIOMessageSystemWillSleep
        XCTAssertEqual(smc.calls.last, "forced false")
        try connection.send(.init(action: "setForcedMode", index: 2, value: 1))
        try connection.send(.init(action: "setFanSpeed", index: 0, value: 50))
        _ = try await connection.read() // a tick between the notification and the sleep
        XCTAssertEqual(smc.calls.suffix(2), ["forced false", "read"])

        XCTAssertFalse(sendPowerMessage(0xE000_0300)) // kIOMessageSystemHasPoweredOn
        _ = try await connection.read()
        XCTAssertEqual(connection.connectionCount, 2, "the app must see that it lost the fans")
        try connection.send(.init(action: "setFanSpeed", index: 0, value: 50))
        await waitUntil("commands work again") { self.smc.calls.last == "speed 0 50" }
    }

    func testTheAppCanEndTheSleepStateButANewConnectionDoesNot() async throws {
        try startServer()
        let connection = makeConnection()
        _ = try await connection.read()
        XCTAssertTrue(sendPowerMessage(0xE000_0280))
        let other = makeConnection()
        _ = try await other.read()
        try other.send(.init(action: "setFanSpeed", index: 0, value: 20))
        _ = try await other.read()
        XCTAssertEqual(smc.count("speed 0 20"), 0, "the Mac is still about to sleep")

        connection.connectAndSend(.init(action: "wake", index: 0, value: nil))
        await waitUntil("connection renewed") { (try? connection.send(.init(action: "heartbeat", index: 0, value: nil))) == nil }
        _ = try await connection.read()
        XCTAssertEqual(connection.connectionCount, 2)
        try connection.send(.init(action: "setFanSpeed", index: 0, value: 50))
        await waitUntil("commands work again") { self.smc.calls.last == "speed 0 50" }
    }

    func testCanSystemSleepIsAcknowledgedWithoutTouchingTheFans() throws {
        try startServer()
        XCTAssertTrue(sendPowerMessage(0xE000_0270)) // kIOMessageCanSystemSleep
        XCTAssertEqual(smc.calls, [])
    }

    // MARK: - The controller on top

    @MainActor
    private func makeController() -> FanController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MystralSocket-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let controller = FanController(smcService: SMCProxyService(connection: makeConnection()),
                                       profileManager: ProfileManager(storageDirectory: directory))
        controller.pollingInterval = 0.05
        controller.aggressiveOverrideEnabled = false
        controller.forceRetryInterval = 0.15
        return controller
    }

    @MainActor
    func testControllerTakesTheFansAgainAfterAHelperRestart() async throws {
        smc.setMode(.forced)
        try startServer()
        let controller = makeController()
        controller.start()
        defer { controller.stop() }
        await waitUntil("in control") { self.smc.count("forced true") == 1 && self.smc.calls.last == "read" }
        stopServer()
        let speeds = smc.calls.filter { $0.hasPrefix("speed 0") }.count
        try startServer()
        await waitUntil("in control again") { self.smc.count("forced true") == 2 }
        await waitUntil("speed sent again") { self.smc.calls.filter { $0.hasPrefix("speed 0") }.count > speeds }
    }

    /// The SMC may refuse the first attempt. "Aggressively re-assert" is off here, so
    /// nothing else would try again.
    @MainActor
    func testControllerRetriesUntilTheFansReportForcedMode() async throws {
        try startServer()
        let controller = makeController()
        controller.start()
        defer { controller.stop() }
        await waitUntil("retried") { self.smc.count("forced true") >= 2 }
        smc.setMode(.forced)
        try? await Task.sleep(for: .milliseconds(200))
        let attempts = smc.count("forced true")
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(smc.count("forced true"), attempts, "no more attempts once the fans are forced")
    }

    @MainActor
    func testControllerGivesUpOnAMacThatRefusesForcedMode() async throws {
        try startServer()
        let controller = makeController()
        controller.forceRetryInterval = 0.02
        controller.start()
        defer { controller.stop() }
        await waitUntil("all attempts made") { self.smc.count("forced true") > FanController.maxForceRetries }
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(smc.count("forced true"), 1 + FanController.maxForceRetries)
    }

    // MARK: - Reconnecting

    func testReadReconnectsAfterTheHelperRestarted() async throws {
        try startServer()
        let connection = makeConnection()
        _ = try await connection.read()
        stopServer()
        do {
            _ = try await connection.read()
            XCTFail("no helper is running")
        } catch {}
        XCTAssertThrowsError(try connection.send(.init(action: "heartbeat", index: 0, value: nil)))
        try startServer()
        _ = try await connection.read()
        XCTAssertEqual(connection.connectionCount, 2)
    }

    func testServerReplacesASocketLeftByAKilledHelper() async throws {
        try Data().write(to: URL(fileURLWithPath: path))
        try startServer()
        _ = try await makeConnection().read()
    }

    // MARK: - Trust

    func testSocketIsPrivateToOneUser() throws {
        try startServer()
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_uid, getuid())
        XCTAssertTrue(SMCIPC.socketPath.hasPrefix("/var/run/"), "only root can create files there")
    }

    func testAppRefusesAHelperThatIsNotRoot() async throws {
        try startServer()
        do {
            _ = try await makeConnection(helperUID: 0).read()
            XCTFail("the server runs as this user, not as root")
        } catch {}
        XCTAssertEqual(smc.calls, [])
    }

    func testHelperRefusesAnotherUser() async throws {
        try startServer(allowedUID: getuid() + 1)
        do {
            _ = try await makeConnection().read()
            XCTFail("this user is not the configured one")
        } catch {}
        XCTAssertEqual(smc.calls, [])
    }

    func testHelperDropsAConnectionThatSendsGarbage() async throws {
        try startServer()
        let oversized = withUnsafeBytes(of: UInt32(SMCIPC.maxCommandBytes + 1).bigEndian) { Data($0) }
        let unknown = SMCIPC.frame(Data(#"{"action":"run-shell","index":0}"#.utf8))
        for bytes in [oversized, unknown, SMCIPC.frame(Data("nonsense".utf8))] {
            let fd = try SMCIPC.makeSocket()
            defer { close(fd) }
            XCTAssertEqual(try SMCIPC.withAddress(path) { connect(fd, $0, $1) }, 0)
            try SMCIPC.send(bytes, to: fd, timeout: 1)
            XCTAssertThrowsError(try SMCIPC.receive(from: fd, limit: 10, timeout: 2)) {
                guard case SMCIPC.IPCError.notConnected = $0 else { return XCTFail("not closed: \($0)") }
            }
        }
        XCTAssertEqual(smc.calls, [])
        _ = try await makeConnection().read() // and the helper still works
    }

    func testMessagesAreSplitCorrectly() throws {
        var buffer = SMCIPC.frame(Data("one".utf8)) + SMCIPC.frame(Data()) + SMCIPC.frame(Data("three".utf8)).dropLast()
        XCTAssertEqual(try SMCIPC.nextMessage(in: &buffer, limit: 10), Data("one".utf8))
        XCTAssertEqual(try SMCIPC.nextMessage(in: &buffer, limit: 10), Data())
        XCTAssertNil(try SMCIPC.nextMessage(in: &buffer, limit: 10))
        buffer.append(contentsOf: Data("e".utf8))
        XCTAssertEqual(try SMCIPC.nextMessage(in: &buffer, limit: 10), Data("three".utf8))
        XCTAssertTrue(buffer.isEmpty)
    }

    // MARK: - Disk

    /// The reason the socket exists: files used to cost the app 2.6 GB of writes per day.
    func testPollingWritesNothingToDisk() async throws {
        try startServer()
        let connection = makeConnection()
        _ = try await connection.read()
        let before = try logicalWrites()
        for _ in 0..<500 {
            _ = try await connection.read()
            try connection.send(.init(action: "setFanSpeed", index: 0, value: 40))
        }
        // Files would take at least one 16 KB page each: 8 MB. The slack is for the test runner's own output.
        XCTAssertLessThan(try logicalWrites() - before, 1_000_000)
    }

    private func logicalWrites() throws -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        XCTAssertEqual(result, 0)
        return info.ri_logical_writes
    }

    func testLegacyFilesAreRemovedAndNothingElse() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("MystralLegacy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        for keepsForeignFile in [false, true] {
            let ipc = root.appendingPathComponent("ipc")
            try fm.createDirectory(at: ipc.appendingPathComponent("commands"), withIntermediateDirectories: true)
            var files = ["smc-data.json", "helper.pid", "diagnostics.log", ".smc-data.json.X.tmp", "commands/A.json"]
            if keepsForeignFile { files.append("mine.txt") }
            for file in files { try Data("x".utf8).write(to: ipc.appendingPathComponent(file)) }
            SMCIPC.removeLegacyDirectory(at: ipc.path)
            XCTAssertEqual(try? fm.contentsOfDirectory(atPath: ipc.path), keepsForeignFile ? ["mine.txt"] : nil)
        }
        SMCIPC.removeLegacyDirectory(at: root.appendingPathComponent("missing").path)
    }
}
