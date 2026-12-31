import Foundation

struct LocalPort: Hashable, Sendable {
    enum Kind: Int, Sendable {
        case listening, udp, tcp
        var label: String {
            switch self {
            case .listening: "TCP 监听"
            case .udp: "UDP"
            case .tcp: "TCP"
            }
        }
    }
    let number: Int
    let kind: Kind
}

struct ProcessIdentity: Hashable, Sendable {
    let pid: pid_t
    let uid: uid_t
    let seconds: UInt64
    let microseconds: UInt64
    let name: String
    let path: String
}

struct ProcessEntry: Identifiable, Sendable {
    let stat: ProcessStat
    let identity: ProcessIdentity?
    let ports: [LocalPort]?
    var matchedPort: LocalPort?
    var pid: pid_t { pid_t(stat.pid) }
    var id: pid_t { pid }
    var name: String { identity?.name ?? stat.name }
    var listening: Bool { ports?.first?.kind == .listening }
    var hasPorts: Bool { ports?.isEmpty == false }
    var cpuUsage: String { String(format: "%.1f%%", stat.cpu) }
    var memoryUsage: String {
        if stat.kilobytes < 1024 { return "\(stat.kilobytes) KiB" }
        let mib = Double(stat.kilobytes) / 1024
        return mib < 1024 ? String(format: "%.1f MiB", mib) : String(format: "%.2f GiB", mib / 1024)
    }

    func runtime(at now: Date) -> String {
        let start: Date
        if let identity {
            start = Date(timeIntervalSince1970: Double(identity.seconds) + Double(identity.microseconds) / 1_000_000)
        } else if let sampled = stat.startedAt {
            start = sampled
        } else { return "暂不可用" }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let clock = String(format: "%02d:%02d:%02d", seconds / 3600 % 24, seconds / 60 % 60, seconds % 60)
        return seconds < 86400 ? clock : "\(seconds / 86400) 天 \(clock)"
    }

    var restriction: String? {
        if pid <= 1 || pid == getpid() || name == "Finder" { return "受保护的进程" }
        guard let identity, identity.pid == pid, identity.uid != 0, identity.uid == getuid() else {
            return "无权结束此进程"
        }
        return nil
    }
}

enum ProcessInspector {
    static func executablePath(_ pid: pid_t) -> String {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return String(decoding: buffer.prefix(max(0, Int(length))).prefix { $0 != 0 }, as: UTF8.self)
    }

    static func identity(_ pid: pid_t) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == pid, info.pbi_uid == info.pbi_ruid, info.pbi_start_tvsec != 0,
              info.pbi_status != SZOMB else { return nil }
        let path = executablePath(pid)
        var name = (path as NSString).lastPathComponent
        if name.isEmpty {
            name = withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        guard !name.isEmpty else { return nil }
        return ProcessIdentity(pid: pid, uid: info.pbi_uid, seconds: info.pbi_start_tvsec,
                               microseconds: info.pbi_start_tvusec, name: name, path: path)
    }

    static func port(_ socket: socket_info) -> LocalPort? {
        guard socket.soi_family == AF_INET || socket.soi_family == AF_INET6 else { return nil }
        let kind: LocalPort.Kind
        let raw: Int32
        if socket.soi_kind == SOCKINFO_TCP {
            let tcp = socket.soi_proto.pri_tcp
            kind = tcp.tcpsi_state == TSI_S_LISTEN ? .listening : .tcp
            raw = tcp.tcpsi_ini.insi_lport
        } else if socket.soi_kind == SOCKINFO_IN && socket.soi_protocol == IPPROTO_UDP {
            kind = .udp
            raw = socket.soi_proto.pri_in.insi_lport
        } else { return nil }
        let number = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: raw)))
        return number > 0 ? LocalPort(number: number, kind: kind) : nil
    }

    // nil means the file descriptors weren't accessible. An empty list means no visible IP sockets.
    private static func ports(_ pid: pid_t) -> [LocalPort]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let bytes = files.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return nil }
        var found = Set<LocalPort>()
        var socket = socket_fdinfo()
        let size = Int32(MemoryLayout.size(ofValue: socket))
        for file in files.prefix(Int(bytes) / stride) where file.proc_fdtype == PROX_FDTYPE_SOCKET {
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  let endpoint = port(socket.psi) else { continue }
            found.insert(endpoint)
        }
        return found.sorted { ($0.kind.rawValue, $0.number) < ($1.kind.rawValue, $1.number) }
    }

    static func snapshot() async throws -> [ProcessEntry] {
        var entries: [ProcessEntry] = []
        for stat in try await ProcessStat.sample(includingDetails: true) {
            try Task.checkCancellation()
            guard let pid = pid_t(exactly: stat.pid) else { continue }
            let owner = identity(pid)
            if owner == nil {
                var short = proc_bsdshortinfo()
                let size = Int32(MemoryLayout.size(ofValue: short))
                if proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &short, size) <= 0 && errno == ESRCH { continue }
                if short.pbsi_status == SZOMB { continue }
            }
            let endpoints = owner == nil ? nil : ports(pid)
            entries.append(ProcessEntry(stat: stat, identity: owner, ports: endpoints))
        }
        return entries.sorted { a, b in
            if a.listening != b.listening { return a.listening }
            if a.hasPorts != b.hasPorts { return a.hasPorts }
            if a.name != b.name { return a.name < b.name }
            return a.pid < b.pid
        }
    }

    // Bind the signal to the kernel's process incarnation, even if the PID changes hands after validation.
    static func signal(_ target: ProcessEntry, force: Bool) throws {
        if let reason = target.restriction { throw LumenError(reason) }
        let pid = target.pid
        let stale = LumenError("进程已退出或发生变化，请刷新后重试。")
        guard let expected = target.identity, identity(pid) == expected else { throw stale }
        var task = mach_port_name_t()
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else {
            throw LumenError("无法验证进程，请检查权限或刷新。")
        }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == words, identity(pid) == expected else { throw stale }
        if let port = target.matchedPort, ports(pid)?.contains(port) != true {
            throw LumenError("\(port.kind.label) 端口 \(port.number) 已变化，请刷新。")
        }
        let status = proc_signal_with_audittoken(&token, force ? SIGKILL : SIGTERM)
        if status == ESRCH { throw stale }
        guard status == 0 else { throw LumenError("无法结束进程（系统错误 \(status)）。") }
    }
}
