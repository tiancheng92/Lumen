import Darwin
import Foundation

func testProcessInspector() async throws {
    func loopback(_ type: Int32) throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { throw LumenError("无法创建测试套接字") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                Darwin.bind(fd, pointer, length) == 0 &&
                    (type != SOCK_STREAM || listen(fd, 1) == 0) &&
                    getsockname(fd, pointer, &length) == 0
            }
        }
        guard bound, address.sin_port != 0 else {
            Darwin.close(fd)
            throw LumenError("无法绑定测试回环端口")
        }
        return (fd, Int(UInt16(bigEndian: address.sin_port)))
    }

    let tcp = try loopback(SOCK_STREAM)
    defer { Darwin.close(tcp.fd) }
    let udp = try loopback(SOCK_DGRAM)
    defer { Darwin.close(udp.fd) }
    let rows = try await ProcessInspector.snapshot()
    guard let own = rows.first(where: { $0.pid == getpid() }), own.restriction != nil,
          let ports = own.ports, ports.contains(where: { $0.number == tcp.port && $0.kind == .listening }),
          ports.contains(where: { $0.number == udp.port && $0.kind == .udp }) else {
        throw LumenError("当前进程保护或 TCP、UDP 端口识别失败")
    }

    for force in [false, true] {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["10"]
        try child.run()
        let pid = child.processIdentifier
        defer {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while child.isRunning && ProcessInspector.identity(pid)?.name != "sleep" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard pid > 1, child.isRunning, let identity = ProcessInspector.identity(pid),
              identity.pid == pid, identity.name == "sleep" else { throw LumenError("无法核实测试子进程") }
        let snapshot = try await ProcessInspector.snapshot()
        guard let row = snapshot.first(where: { $0.pid == pid }), row.identity == identity,
              row.restriction == nil, ProcessInspector.identity(pid) == identity, child.isRunning else {
            throw LumenError("测试子进程身份不符或不可操作")
        }
        var stale = row
        stale.matchedPort = LocalPort(number: tcp.port, kind: .listening)
        guard row.ports?.contains(stale.matchedPort!) != true else { throw LumenError("测试子进程继承了监听端口") }
        do {
            try ProcessInspector.signal(stale, force: force)
            preconditionFailure("A stale port match must not signal the process")
        } catch is LumenError {}
        guard child.isRunning else { throw LumenError("端口归属变化后进程仍被结束") }
        try ProcessInspector.signal(row, force: force)
        child.waitUntilExit()
        guard child.terminationReason == .uncaughtSignal, child.terminationStatus == (force ? SIGKILL : SIGTERM) else {
            throw LumenError("测试子进程未按预期信号退出")
        }
        guard Darwin.kill(pid, 0) == -1, errno == ESRCH else { throw LumenError("无法确认测试子进程已退出") }
        do { try ProcessInspector.signal(row, force: false) }
        catch is LumenError { continue }
        throw LumenError("已退出的测试进程仍可操作")
    }
    print("Process protection, TCP and UDP ports, child-only TERM/KILL and exited process rejection OK")
}
