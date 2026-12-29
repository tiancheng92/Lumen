import AppKit
import os

// Ignore user information in pasted URLs, including in validation errors.
func lookupHostAndPort(_ address: String) -> String {
    let authority = address.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
    guard let at = authority.lastIndex(of: "@") else { return String(authority) }
    return String(authority[authority.index(after: at)...])
}

func withLookupTimeout<Output: Sendable>(
    timeoutSeconds: Double,
    onTimeout: @escaping @Sendable () -> Result<Output, Error>,
    start: @Sendable (@escaping @Sendable (Result<Output, Error>) -> Void) -> Void
) async throws -> Output {
    let pending = OSAllocatedUnfairLock<CheckedContinuation<Output, Error>?>(initialState: nil)
    @Sendable func finish(_ result: Result<Output, Error>) {
        // The reply, timeout and cancellation can arrive concurrently.
        let continuation = pending.withLock { value in
            defer { value = nil }
            return value
        }
        continuation?.resume(with: result)
    }

    var timer: Task<Void, Never>?
    defer { timer?.cancel() }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            pending.withLock { $0 = continuation }
            guard !Task.isCancelled else {
                finish(.failure(CancellationError()))
                return
            }
            timer = Task {
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
                guard !Task.isCancelled else { return }
                finish(onTimeout())
            }
            start(finish)
        }
    } onCancel: {
        finish(.failure(CancellationError()))
    }
}

@MainActor @Observable
final class DomainLookup<Output: Sendable> {
    private let lookup: @Sendable (String) async throws -> Output
    private(set) var result: Output?
    private(set) var loading = false
    private(set) var error = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ lookup: @escaping @Sendable (String) async throws -> Output) {
        self.lookup = lookup
    }

    func submit(_ raw: String) {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        cancel()
        error = ""
        guard !query.isEmpty else {
            result = nil
            return
        }
        loading = true
        task = Task { [weak self, lookup] in
            defer {
                if !Task.isCancelled {
                    self?.loading = false
                    self?.task = nil
                }
            }
            do {
                let value = try await lookup(query)
                guard !Task.isCancelled else { return }
                self?.result = value
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        loading = false
    }
}

@MainActor @Observable
final class LookupClipboard {
    private let board: NSPasteboard
    private(set) var copied = ""
    @ObservationIgnored private var resetTask: Task<Void, Never>?

    init(board: NSPasteboard = .general) {
        self.board = board
    }

    func reset() {
        resetTask?.cancel()
        resetTask = nil
        copied = ""
    }

    @discardableResult
    func copy(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        board.clearContents()
        guard board.setString(value, forType: .string) else {
            NSSound.beep()
            return false
        }
        copied = value
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
            if !Task.isCancelled { self?.copied = "" }
        }
        return true
    }
}
