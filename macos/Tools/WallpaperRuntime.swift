import Foundation

enum WallpaperRuntime {
    // All displays share a single archive. Only the last departing client cancels it.
    actor Installer {
        private var task: Task<Void, Never>?
        private var waiters = [UUID: CheckedContinuation<Void, Error>]()

        func run(_ install: @escaping @Sendable () async throws -> Void) async throws {
            try Task.checkCancellation()
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters[id] = continuation
                    guard task == nil else { return }
                    task = Task {
                        let result: Result<Void, Error>
                        do { try await install(); result = .success(()) }
                        catch { result = .failure(error) }
                        guard !Task.isCancelled else { return }
                        task = nil
                        for waiter in waiters.values { waiter.resume(with: result) }
                        waiters.removeAll()
                    }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }

        private func cancel(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            if waiters.isEmpty {
                task?.cancel()
                task = nil
            }
        }
    }

    static func steamExecutable() async throws -> URL {
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/LumenSteam")
        guard let signature = LumenSignature(validateResources: false),
              signature.verifies(helper, identifier: "local.lumen.launcher.steam") else {
            throw LumenError("无法验证 Lumen 的 Steam 组件签名。")
        }
        return helper
    }

    static func sceneRuntime() async throws -> (executable: URL, assets: URL, driver: URL) {
        guard #available(macOS 14.2, *) else { throw LumenError("场景壁纸需要 macOS 14.2 或更新版本。") }
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        let helper = contents.appending(path: "Helpers/LumenScene")
        let engine = contents.appending(path: "Frameworks/libLumenSceneEngine.dylib")
        let resources = contents.appending(path: "Resources/Scene")
        // Verify the signed resource seal (including the ICD) and nested libraries.
        guard let signature = LumenSignature(validateResources: true, nested: true),
              signature.verifies(helper, identifier: "local.lumen.launcher.scene"),
              signature.verifies(engine, identifier: "local.lumen.launcher.scene.engine") else {
            throw LumenError("内置场景组件签名无效，请重新安装 Lumen。")
        }
        return (helper, resources.appending(path: "assets"), resources.appending(path: "vulkan/icd.d/MoltenVK_icd.json"))
    }
}
