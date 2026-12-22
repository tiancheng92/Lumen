import Foundation

@MainActor func testProcessFlow() async throws {
    let now = Date(timeIntervalSince1970: 200_000)
    let sampled = ProcessStat("1000002 125.5 98304 1000001 1-02:03:04 client helper", sampledAt: now)!
    let fallback = ProcessEntry(stat: sampled, identity: nil, ports: nil)
    precondition(sampled.parentPID == 1000001 && sampled.name == "client helper")
    precondition(fallback.runtime(at: now) == "1 天 02:03:04")
    precondition(fallback.runtime(at: now.addingTimeInterval(1)) == "1 天 02:03:05")
    precondition(fallback.cpuUsage == "125.5%" && fallback.memoryUsage == "96.0 MiB")
    let short = ProcessStat("123 0 5242880 0 05:09 sample", sampledAt: now)!
    precondition(short.parentPID == 0 && short.startedAt == now.addingTimeInterval(-309))
    precondition(ProcessEntry(stat: short, identity: nil, ports: nil).memoryUsage == "5.00 GiB")
    let unknown = ProcessStat("123 0 0 - - sample", sampledAt: now)!
    precondition(unknown.parentPID == nil && unknown.startedAt == nil)
    let server = ProcessEntry(stat: ProcessStat("1000001 1.0 128 demo")!,
                              identity: ProcessIdentity(pid: 1000001, uid: getuid(), seconds: 199_990, microseconds: 750_000,
                                                        name: "WebServer", path: "/test/WebServer"),
                              ports: [LocalPort(number: 8080, kind: .listening)])
    precondition(server.runtime(at: now) == "00:00:09")
    let client = ProcessEntry(stat: sampled, identity: nil,
                              ports: [LocalPort(number: 53, kind: .udp), LocalPort(number: 40000, kind: .tcp)])
    let hidden = ProcessEntry(stat: ProcessStat("8080 0 64 helper")!, identity: nil, ports: nil)
    let flow = ProcessFlow(snapshot: { [server, client, hidden] })
    flow.open(query: "8080")
    await flow.task?.value
    precondition(flow.rows.map(\.pid) == [server.pid, hidden.pid] && flow.portCount == 2)
    precondition(flow.selected?.matchedPort?.number == 8080)
    flow.index = 1
    precondition(flow.selected?.matchedPort?.number == nil)
    flow.query = "PID:8080"
    precondition(flow.rows.map(\.pid) == [hidden.pid] && flow.selected?.matchedPort?.number == nil)
    flow.showActions()
    precondition(flow.actions.results.map(\.title) == ["复制 PID"])
    flow.actions.dismiss()
    flow.ask(force: true)
    precondition(flow.confirmation == nil)

    flow.query = "server TCP 监听 :8080"
    precondition(flow.rows.map(\.pid) == [server.pid] && flow.selected?.matchedPort?.number == 8080)
    flow.showActions()
    precondition(flow.actions.results.filter(\.destructive).map(\.keys) == ["↵", "⌃⌥⇧Q"])
    flow.actions.dismiss()
    flow.ask(force: false)
    precondition(flow.confirmation?.entry.identity == server.identity && flow.confirmation?.entry.matchedPort?.number == 8080)
    precondition(flow.confirmation?.force == false)
    flow.close()
    precondition(flow.confirmation == nil && flow.rows.isEmpty && flow.portCount == 0)

    flow.open(query: "", portsOnly: true)
    await flow.task?.value
    precondition(flow.rows.map(\.pid) == [server.pid, client.pid])
    for query in ["udp 53", "tcp :40000", "pid:1000002"] {
        flow.query = query
        precondition(flow.rows.map(\.pid) == [client.pid])
        precondition(flow.parentName(for: sampled.parentPID!) == "WebServer")
    }
    for query in [":808", "tcp :53", "udp :40000", "监听 :53", "udp tcp", "listen 40000"] {
        flow.query = query
        precondition(flow.rows.isEmpty, query)
    }
    flow.query = ""
    flow.filter = .listening
    precondition(flow.rows.map(\.pid) == [server.pid])
    flow.refresh()
    let pending = flow.task
    flow.close()
    await pending?.value
    precondition(pending?.isCancelled == true && flow.task == nil && flow.rows.isEmpty && flow.error == nil)
    print("Process PID and port matching, filtering, protected actions and cancellation OK")
}
