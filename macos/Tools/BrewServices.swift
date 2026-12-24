import Foundation

struct BrewService: Decodable, Sendable, Equatable {
    let name: String
    let status: String
    let file: String?
    let user: String?
    let exitCode: Int?

    enum CodingKeys: String, CodingKey {
        case name, status, file, user
        case exitCode = "exit_code"
    }
}

enum BrewAction: String, Sendable {
    case start, stop, restart, run
}

struct BrewServices: Sendable {
    private let executable: URL?
    private let timeout: Duration

    init(executable: URL? = nil, timeout: Duration = .seconds(60)) {
        let paths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        self.executable = executable ?? paths.first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
        self.timeout = timeout
    }

    func list() async throws -> [BrewService] {
        let data = try await execute(["services", "list", "--json"])
        guard let rows = try? JSONDecoder().decode([BrewService].self, from: data),
              Set(rows.map(\.name)).count == rows.count,
              rows.allSatisfy({ Self.validName($0.name) }) else {
            throw LumenError("无法解析 Homebrew 服务列表，请检查 brew services list --json。")
        }
        return rows
    }

    func perform(_ action: BrewAction, name: String?) async throws {
        guard name.map(Self.validName) ?? (action != .run) else { throw LumenError("无效的 Homebrew 服务名称。") }
        _ = try await execute(["services", action.rawValue, name ?? "--all"])
    }

    private static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /(?:[A-Za-z0-9][A-Za-z0-9._-]*\/[A-Za-z0-9][A-Za-z0-9._-]*\/)?[A-Za-z0-9][A-Za-z0-9+@._-]*/) != nil
    }

    private func execute(_ arguments: [String]) async throws -> Data {
        guard let executable else { throw LumenError("未找到 Homebrew，请先安装 Homebrew。") }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        var env = ProcessInfo.processInfo.environment
        // Finder launches may lack the XDG path used by third-party formulae.
        if env["XDG_CONFIG_HOME"]?.isEmpty != false {
            env["XDG_CONFIG_HOME"] = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config").path
        }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ANALYTICS"] = "1"
        process.environment = env
        let status: Int32, output: Data, diagnostic: Data
        do {
            (status, output, diagnostic) = try await process.capturedOutput(timeout: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            throw LumenError("Homebrew 返回的数据超过 8 MiB，已停止读取。")
        } catch let error as URLError where error.code == .timedOut {
            throw LumenError("Homebrew 命令超时，请刷新服务状态。")
        } catch {
            throw LumenError("无法执行 Homebrew：\(error.localizedDescription)")
        }
        guard status == 0 else {
            let line = String(decoding: diagnostic, as: UTF8.self).split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix("Error:") })?.prefix(240) ?? ""
            throw LumenError("Homebrew 命令失败（退出码 \(status)）\(line)")
        }
        return output
    }
}
