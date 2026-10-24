import Foundation
import GNDownload

/// One run of GameNative's Rust download engine (`app/src/main/cpp/gn-download`), awaited
/// from Swift. Task cancellation cancels the run; the engine keeps whatever finished files
/// it has, which is what makes a later run a resume.
nonisolated final class NativeDownload: @unchecked Sendable {
    struct Result {
        var success: Bool
        var cancelled: Bool
        var linkExpired: Bool
        var error: String
        var bytesWritten: UInt64
    }

    typealias Progress = @Sendable (_ bytesDone: UInt64, _ bytesTotal: UInt64, _ itemsDone: UInt64, _ itemsTotal: UInt64) -> Void

    private let progress: Progress
    private var continuation: CheckedContinuation<Result, Never>?
    private var handle: OpaquePointer?
    private let lock = NSLock()

    private init(progress: @escaping Progress) {
        self.progress = progress
    }

    enum Kind {
        case epic(manifest: Data, installDir: String, cdnPrefixes: [String], pending: [Int32])
        case gog(gen: Int32, manifests: [String], cdnBases: [String], installDir: String, skip: [String])
        case amazon(planJSON: String, installDir: String)
    }

    /// The Download speed setting, read once per run from the main actor's copy.
    nonisolated(unsafe) static var defaultWorkers: UInt32 = 32

    struct NotStarted: LocalizedError {
        var errorDescription: String? { String(localized: "download_not_started") }
    }

    /// Runs one download to the end. Throws `CancellationError` when the task was cancelled.
    static func run(_ kind: Kind, workers: UInt32? = nil, progress: @escaping Progress) async throws -> Result {
        let workers = workers ?? Self.defaultWorkers
        let run = NativeDownload(progress: progress)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                run.start(kind, workers: workers, continuation: continuation)
            }
        } onCancel: {
            run.cancel()
        }
        if result.cancelled || Task.isCancelled { throw CancellationError() }
        return result
    }

    private func start(_ kind: Kind, workers: UInt32, continuation: CheckedContinuation<Result, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()

        // The engine holds the context until on_complete; that callback releases it.
        let context = Unmanaged.passRetained(self).toOpaque()
        let callbacks = GNCallbacks(
            ctx: context,
            on_progress: { ctx, done, total, itemsDone, itemsTotal in
                guard let ctx else { return }
                Unmanaged<NativeDownload>.fromOpaque(ctx).takeUnretainedValue()
                    .progress(done, total, itemsDone, itemsTotal)
            },
            on_log: { _, line in
                #if DEBUG
                if let line { print("[gn-download]", String(cString: line)) }
                #endif
            },
            on_complete: { ctx, success, cancelled, expired, error, bytes in
                guard let ctx else { return }
                let run = Unmanaged<NativeDownload>.fromOpaque(ctx).takeRetainedValue()
                let message = error.map { String(cString: $0) } ?? ""
                run.finish(Result(success: success, cancelled: cancelled, linkExpired: expired,
                                  error: message, bytesWritten: bytes))
            })

        let started: OpaquePointer? = Self.withCStrings(kind.strings) { pointers in
            switch kind {
            case .epic(let manifest, let installDir, _, let pending):
                return manifest.withUnsafeBytes { bytes in
                    pending.withUnsafeBufferPointer { indices in
                        gn_epic_start(bytes.bindMemory(to: UInt8.self).baseAddress, manifest.count, installDir,
                                      pointers[0].baseAddress, pointers[0].count,
                                      indices.baseAddress, indices.count, -1, -1, workers, callbacks)
                    }
                }
            case .gog(let gen, _, _, let installDir, _):
                return gn_gog_start(gen, pointers[0].baseAddress, pointers[0].count,
                                    pointers[1].baseAddress, pointers[1].count, installDir,
                                    pointers[2].baseAddress, pointers[2].count, workers, callbacks)
            case .amazon(let plan, let installDir):
                return gn_amazon_start(plan, installDir, min(workers, 8), callbacks)
            }
        }

        guard let started else {
            // Nothing will call back: release the context and answer now.
            Unmanaged<NativeDownload>.fromOpaque(context).release()
            finish(Result(success: false, cancelled: false, linkExpired: false,
                          error: NotStarted().localizedDescription, bytesWritten: 0))
            return
        }
        lock.lock()
        handle = started
        lock.unlock()
    }

    private func cancel() {
        lock.lock()
        let handle = self.handle
        lock.unlock()
        if let handle { gn_cancel(handle) }
    }

    private func finish(_ result: Result) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let handle = self.handle
        self.handle = nil
        lock.unlock()
        if let handle { gn_release(handle) }
        continuation?.resume(returning: result)
    }

    /// Hands the engine C string arrays that live for the duration of `body`.
    private static func withCStrings<R>(_ lists: [[String]],
                                        _ body: ([UnsafeBufferPointer<UnsafePointer<CChar>?>]) -> R) -> R {
        let owned: [[UnsafeMutablePointer<CChar>?]] = lists.map { $0.map { strdup($0) } }
        defer { owned.forEach { $0.forEach { free($0) } } }
        let constant: [[UnsafePointer<CChar>?]] = owned.map { $0.map { UnsafePointer($0) } }
        func nest(_ index: Int, _ acc: [UnsafeBufferPointer<UnsafePointer<CChar>?>]) -> R {
            if index == constant.count { return body(acc) }
            return constant[index].withUnsafeBufferPointer { nest(index + 1, acc + [$0]) }
        }
        return nest(0, [])
    }
}

private extension NativeDownload.Kind {
    nonisolated var strings: [[String]] {
        switch self {
        case .epic(_, _, let cdn, _): [cdn]
        case .gog(_, let manifests, let bases, _, let skip): [manifests, bases, skip]
        case .amazon: []
        }
    }
}

/// The engine's planning helpers.
nonisolated enum NativePlanning {
    /// Epic: indices of the manifest's files still to fetch for these install tags.
    static func epicPending(manifest: Data, installDir: String, tags: [String]) -> (pending: [Int32], bytes: Int64)? {
        let owned = tags.map { strdup($0) }
        defer { owned.forEach { free($0) } }
        let pointers = owned.map { UnsafePointer($0) }
        let json: UnsafeMutablePointer<CChar>? = manifest.withUnsafeBytes { bytes in
            pointers.withUnsafeBufferPointer { tagList in
                gn_epic_pending(bytes.bindMemory(to: UInt8.self).baseAddress, manifest.count, installDir,
                                tagList.baseAddress, tagList.count)
            }
        }
        guard let json else { return nil }
        defer { gn_string_free(json) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any]
        else { return nil }
        let pending = (object["pending"] as? [NSNumber] ?? []).map(\.int32Value)
        return (pending, (object["total"] as? NSNumber)?.int64Value ?? 0)
    }

    /// Amazon: the download plan for a `manifest.proto`, and the install size.
    static func amazonPlan(manifest: Data, downloadURL: String) throws -> (plan: String, bytes: Int64) {
        let json: UnsafeMutablePointer<CChar>? = manifest.withUnsafeBytes { bytes in
            gn_amazon_plan(bytes.bindMemory(to: UInt8.self).baseAddress, manifest.count, downloadURL)
        }
        guard let json else { throw NativeDownload.NotStarted() }
        defer { gn_string_free(json) }
        let object = (try? JSONSerialization.jsonObject(with: Data(String(cString: json).utf8))) as? [String: Any] ?? [:]
        if let error = object["error"] as? String {
            throw NSError(domain: "Amazon", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
        }
        return (object["plan"] as? String ?? "[]", (object["bytes"] as? NSNumber)?.int64Value ?? 0)
    }
}
