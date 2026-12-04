// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import UIKit

@MainActor
protocol GuestTextPasteboard: AnyObject {
    var changeCount: Int { get }
    var numberOfItems: Int { get }
    var hasStrings: Bool { get }
    var string: String? { get set }
}

extension UIPasteboard: GuestTextPasteboard {}

/// Synchronizes the system pasteboard with the desktop selection. The guest
/// supplies a revision so an in-flight write cannot replace a newer copy.
@MainActor
final class GuestClipboard: ObservableObject {
    @Published var error: String?
    private let exchange: @Sendable (GuestSessionRequest) async throws -> GuestSessionReply
    private let pasteboard: any GuestTextPasteboard
    private var revision: String?
    private var changeCount: Int?
    private var pendingText: String?
    private var worker: Task<Bool, Never>?
    private var requested = false
    private var generation = 0
    private var enabled = true
    private var lastFailure: String?
    private var deniedChangeCount: Int?

    init(
        pasteboard: any GuestTextPasteboard = UIPasteboard.general,
        exchange: @escaping @Sendable (GuestSessionRequest) async throws -> GuestSessionReply = GuestSession.request
    ) {
        self.pasteboard = pasteboard
        self.exchange = exchange
    }

    func run() async {
        stop()
        enabled = true
        if deniedChangeCount != nil {
            changeCount = nil
            deniedChangeCount = nil
        }
        let token = generation
        defer { if generation == token { stop() } }
        // Bounded guest observation wakes as soon as the selection changes.
        // The deadline also checks for system pasteboard changes on iOS.
        while !Task.isCancelled, generation == token {
            if !(await synchronize()) {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    func stop() {
        enabled = false
        generation += 1
        worker?.cancel()
        worker = nil
    }

    @discardableResult
    func synchronize() async -> Bool {
        guard enabled, !Task.isCancelled else { return false }
        requested = true
        if let worker { return await worker.value }
        let token = generation
        let task = Task { [weak self] in
            guard let self else { return false }
            defer { if self.generation == token { self.worker = nil } }
            var succeeded = false
            // Bound retries even when the clipboard is changing continuously.
            for _ in 0..<4 {
                self.requested = false
                succeeded = await self.step(generation: token)
                guard self.enabled, self.generation == token, !Task.isCancelled else { return false }
                if !self.requested { break }
            }
            return succeeded && !self.requested
        }
        worker = task
        return await task.value
    }

    /// Called by the responder's native Paste action, before delivering the
    /// paste key to the guest. The caller reads the pasteboard in that action.
    func paste(_ text: String, changeCount observedCount: Int? = nil) async -> Bool {
        guard enabled else { return false }
        if observedCount == nil || observedCount == pasteboard.changeCount {
            pendingText = text
            deniedChangeCount = nil
            changeCount = pasteboard.changeCount
        }
        let succeeded = await synchronize()
        if !succeeded { error = lastFailure ?? "The guest clipboard is unavailable." }
        return succeeded
    }

    private func step(generation token: Int) async -> Bool {
        do {
            let count = pasteboard.changeCount
            if count != changeCount {
                // Reading foreign text remains subject to iOS paste permission.
                if pasteboard.hasStrings, deniedChangeCount != count {
                    pendingText = pasteboard.string
                    if pendingText == nil {
                        // Keep receiving guest copies after a denied read.
                        // Retry access on a new copy or returning to the app.
                        deniedChangeCount = count
                    }
                } else {
                    pendingText = nil
                }
                guard pasteboard.changeCount == count else {
                    requested = true
                    return false
                }
                changeCount = count
            }
            var reply = try await exchange(GuestSessionRequest(
                operation: "clipboard-state", revision: revision,
                waitMilliseconds: pendingText == nil ? 300 : 0
            ))
            guard current(token, count: count) else { return false }
            guard reply.ok, reply.version == 1, reply.revision != nil else {
                throw GuestSessionError.message(reply.error ?? "The guest clipboard service needs updating.")
            }
            if let text = pendingText {
                if reply.text != text {
                    reply = try await exchange(GuestSessionRequest(
                        operation: "clipboard-write", text: text, revision: reply.revision
                    ))
                    guard current(token, count: count) else { return false }
                    guard reply.ok, reply.revision != nil, let applied = reply.applied else {
                        throw GuestSessionError.message(reply.error ?? "The guest did not accept the clipboard text.")
                    }
                    if !applied {
                        // The guest copied after our snapshot. Keep that newer
                        // selection and make the next Paste use its text.
                        pendingText = nil
                        apply(reply)
                        lastFailure = nil
                        return true
                    }
                }
                pendingText = nil
                revision = reply.revision
            } else if reply.revision != revision {
                if revision != nil || pasteboard.numberOfItems == 0 {
                    apply(reply)
                } else {
                    revision = reply.revision
                }
            }
            lastFailure = nil
            return true
        } catch {
            if enabled, generation == token { lastFailure = error.localizedDescription }
            return false
        }
    }

    private func current(_ token: Int, count: Int) -> Bool {
        guard enabled, generation == token, !Task.isCancelled else { return false }
        guard pasteboard.changeCount == count else {
            requested = true
            return false
        }
        return true
    }

    private func apply(_ reply: GuestSessionReply) {
        revision = reply.revision
        // Unsupported guest formats do not erase the system's images/files.
        guard let text = reply.text else { return }
        if deniedChangeCount == pasteboard.changeCount ||
            !pasteboard.hasStrings || pasteboard.string != text {
            pasteboard.string = text
        }
        deniedChangeCount = nil
        changeCount = pasteboard.changeCount
    }
}
