import AppKit
import Carbon.HIToolbox

@MainActor func testBrewServices() async throws {
    for term in ["brew", "brewservice", "brewservices", "管理服务", "homebrew", "服务"] {
        precondition(BrewFlow.matches(term))
    }
    precondition(!BrewFlow.matches("ma") && !BrewFlow.matches("brew.log"))
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("fake brew")
    let script = #"""
        #!/bin/sh
        [ "$HOMEBREW_NO_AUTO_UPDATE" = 1 ] && [ "$1" = services ] && [ "$#" = 3 ] || exit 9
        case "$2 $3" in
        "list --json")
            /usr/bin/head -c 120000 /dev/zero >&2
            state=none
            if [ -f "$0.state" ]; then read -r state < "$0.state"; fi
            printf '[{"name":"mysql@8.4","status":"error","exit_code":1,"file":"~/mysql.plist","user":"tester"},{"name":"redis","status":"%s"}]\n' "$state" ;;
        "start redis") echo started > "$0.state" ;;
        "stop redis") echo stopped > "$0.state" ;;
        "start mysql@8.4"|"restart org/tap/sample"|"run redis"|"start --all"|"stop --all"|"restart --all") ;;
        "stop fail") echo "Error: test failure" >&2; exit 3 ;;
        "stop slow") exec /bin/sleep 5 ;;
        *) exit 4 ;;
        esac
        if [ "$2" != list ]; then echo "$2 $3" >> "$0.actions"; fi
        """#
    precondition(files.createFile(atPath: executable.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]))
    let brew = BrewServices(executable: executable)
    let rows = try await brew.list()
    precondition(rows.map(\.name) == ["mysql@8.4", "redis"] && rows[0].exitCode == 1)
    precondition(rows[0].file == "~/mysql.plist" && rows[1].user == nil)
    let log = executable.appendingPathExtension("actions")
    let flow = BrewFlow(brew: brew)
    flow.open()
    let firstRead = flow.task
    flow.close()
    precondition(firstRead?.isCancelled == true && flow.task == nil)
    flow.open()
    await firstRead?.value
    await flow.task?.value
    precondition(flow.error == nil && flow.services == rows && flow.selected?.exitCode == 1)
    flow.showActions()
    precondition(flow.actions.results.contains { $0.keys == "⌥⌘C" })
    flow.actions.dismiss()
    flow.query = " ReD "
    precondition(flow.rows.count == 1 && flow.selected?.primary == .start)
    flow.showActions()
    precondition(flow.actions.results.contains { $0.title.contains("临时运行") })
    func chooseRestartAll() {
        flow.showActions()
        let item = flow.actions.results.first { $0.title.contains("重启全部") }!
        flow.actions.choose(item)
        precondition(flow.confirmation == .restart && flow.task == nil && !files.fileExists(atPath: log.path))
    }
    chooseRestartAll()
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(kVK_Escape))!
    precondition(flow.handle(escape) { preconditionFailure("Unexpected exit") })
    precondition(flow.confirmation == nil && !files.fileExists(atPath: log.path))
    chooseRestartAll()
    flow.confirmAll()
    flow.close()
    precondition(flow.task?.isCancelled == false)
    await flow.task?.value
    let events = try String(contentsOf: log, encoding: .utf8)
    precondition(events == "restart --all\n" && flow.confirmation == nil)
    flow.performPrimary()
    await flow.task?.value
    precondition(flow.selected?.running == true && flow.selected?.primary == .stop)
    flow.showActions()
    precondition(flow.actions.results.contains { $0.keys == "⌘↵" })
    flow.actions.dismiss()
    flow.performPrimary()
    await flow.task?.value
    precondition(flow.selected?.status == "stopped" && flow.error == nil)
    flow.close()
    try await brew.perform(.start, name: "mysql@8.4")
    try await brew.perform(.stop, name: "redis")
    try await brew.perform(.restart, name: "org/tap/sample")
    try await brew.perform(.run, name: "redis")
    for action in [BrewAction.start, .stop, .restart] {
        try await brew.perform(action, name: nil)
    }
    for name in ["--all", "--help", "", "../redis", "redis\n", "test;foo", "a b", nil] {
        do {
            try await brew.perform(.run, name: name)
            preconditionFailure("Invalid service argument")
        } catch let error as LumenError { precondition(error.message.contains("无效")) }
    }
    do {
        try await brew.perform(.stop, name: "fail")
        preconditionFailure("Missing service failure")
    } catch let error as LumenError { precondition(error.message.contains("test failure")) }
    do {
        try await BrewServices(executable: executable, timeout: .milliseconds(150)).perform(.stop, name: "slow")
        preconditionFailure("Missing service timeout")
    } catch let error as LumenError { precondition(error.message.contains("超时")) }
    print("Brew service JSON, local actions, batch arguments, validation, stderr and timeout OK")
}
