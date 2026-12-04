// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
import UIKit
@testable import Kernarium

@MainActor
@Suite(.serialized)
struct GuestClipboardTests {
    private final class DeniedPasteboard: GuestTextPasteboard {
        var reads = 0
        var contents: String? = "foreign text"
        var count = 1
        var readable = false
        var changeCount: Int { count }
        var numberOfItems: Int { 1 }
        var hasStrings: Bool { true }
        var string: String? {
            get { reads += 1; return readable ? contents : nil }
            set { contents = newValue; count += 1; readable = true }
        }
    }

    private actor Desktop {
        var text: String? = "guest"
        var revision = "initial"
        var writes: [String] = []
        var pauseRead = false
        var reading = false
        var paused: CheckedContinuation<Void, Never>?
        var conflict = false

        func exchange(_ request: GuestSessionRequest) async -> GuestSessionReply {
            if request.operation == "clipboard-write" {
                if conflict {
                    text = "newer guest copy"
                    revision = "conflict"
                    conflict = false
                }
                guard request.revision == revision else {
                    return GuestSessionReply(version: 1, ok: true, text: text, revision: revision, applied: false)
                }
                text = request.text
                writes.append(request.text ?? "")
                revision = UUID().uuidString
                return GuestSessionReply(version: 1, ok: true, text: text, revision: revision, applied: true)
            }
            let reply = GuestSessionReply(version: 1, ok: true, text: text, revision: revision)
            if pauseRead {
                pauseRead = false
                reading = true
                await withCheckedContinuation { paused = $0 }
                reading = false
            }
            return reply
        }
        func copy(_ value: String?) { text = value; revision = UUID().uuidString }
        func pauseNextRead() { pauseRead = true }
        func conflictNextWrite() { conflict = true }
        func resume() { paused?.resume(); paused = nil }
    }

    private func waitForRead(_ desktop: Desktop) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await desktop.reading) {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test
    func ordinaryCopiesFlowBothWaysWithoutEchoes() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        let text = "Кириллица 📋\r\n'одинарные' и \"двойные\"\n\n"
        board.string = text
        #expect(await clipboard.synchronize())
        #expect(await desktop.text == text)
        await desktop.copy("Linux → iOS\n\n")
        #expect(await clipboard.synchronize())
        #expect(board.string == "Linux → iOS\n\n")
        #expect(await clipboard.synchronize())
        #expect(await desktop.writes == [text])
        #expect(clipboard.error == nil)
    }

    @Test
    func deniedSystemReadDoesNotBlockGuestCopiesOrRepeatAccess() async {
        let board = DeniedPasteboard()
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.synchronize())
        #expect(await clipboard.synchronize())
        #expect(board.reads == 1)
        await desktop.copy("copied in Linux")
        #expect(await clipboard.synchronize())
        #expect(board.contents == "copied in Linux")
        #expect(board.reads == 1)
        #expect(await desktop.writes.isEmpty)
    }

    @Test
    func initialNonTextClipboardIsPreserved() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.setData(Data([0, 1, 2]), forPasteboardType: "public.data")
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.synchronize())
        #expect(board.data(forPasteboardType: "public.data") == Data([0, 1, 2]))
        #expect(await desktop.writes.isEmpty)
    }

    @Test
    func newerSystemCopySurvivesAnOlderGuestReply() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "first"
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.synchronize())
        await desktop.copy("older guest reply")
        await desktop.pauseNextRead()
        let pending = Task { await clipboard.synchronize() }
        let ready = try await waitForRead(desktop)
        guard ready else { await desktop.resume(); Issue.record("The read did not start"); return }
        board.string = "newest system copy"
        await desktop.resume()
        _ = await pending.value
        #expect(board.string == "newest system copy")
        #expect(await clipboard.synchronize())
        #expect(await desktop.text == "newest system copy")
    }

    @Test
    func newerGuestCopyWinsAConditionalWriteConflict() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        board.string = "host"
        await desktop.conflictNextWrite()
        #expect(await clipboard.synchronize())
        #expect(board.string == "newer guest copy")
        #expect(await desktop.writes.isEmpty)
    }

    @Test
    func disconnectionPreservesPendingCopyUntilTheServiceReturns() async throws {
        actor Connection {
            var connected = false
            let desktop = Desktop()
            func exchange(_ request: GuestSessionRequest) async throws -> GuestSessionReply {
                guard connected else { throw GuestSessionError.message("Disconnected") }
                return await desktop.exchange(request)
            }
            func reconnect() { connected = true }
        }
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let connection = Connection()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { try await connection.exchange($0) })
        board.string = "keep this"
        #expect(!(await clipboard.synchronize()))
        #expect(board.string == "keep this")
        #expect(clipboard.error == nil)
        await connection.reconnect()
        #expect(await clipboard.synchronize())
        #expect(await connection.desktop.text == "keep this")
    }

    @Test
    func stoppingDiscardsAnInFlightReplyAndDoesNotAccessTheClipboard() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "host"
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.synchronize())
        await desktop.copy("late guest")
        await desktop.pauseNextRead()
        let pending = Task { await clipboard.synchronize() }
        let ready = try await waitForRead(desktop)
        guard ready else { await desktop.resume(); Issue.record("The read did not start"); return }
        clipboard.stop()
        await desktop.resume()
        #expect(!(await pending.value))
        #expect(board.string == "host")
        #expect(!(await clipboard.paste("ignored")))
    }

    @Test
    func returningToForegroundPublishesTheNewSystemCopy() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "before leaving"
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.synchronize())
        clipboard.stop()
        board.string = "copied in another application"
        let running = Task { await clipboard.run() }
        defer { running.cancel(); clipboard.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await desktop.text != "copied in another application" {
            guard ContinuousClock.now < deadline else {
                Issue.record("The new system copy did not reach the guest")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        clipboard.stop()
        running.cancel()
        await running.value
        #expect(board.string == "copied in another application")
    }

    @Test
    func nativePasteDoesNotRestoreTextCapturedBeforeANewerCopy() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "old copy"
        let count = board.changeCount
        board.string = "new copy"
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.paste("old copy", changeCount: count))
        #expect(await desktop.text == "new copy")
        #expect(board.string == "new copy")
    }

    @Test
    func nativePasteAwaitsTheGuestAndReportsOnlyFailure() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        board.string = "paste me"
        let desktop = Desktop()
        let clipboard = GuestClipboard(pasteboard: board, exchange: { await desktop.exchange($0) })
        #expect(await clipboard.paste("paste me"))
        #expect(await desktop.text == "paste me")
        #expect(clipboard.error == nil)
        let disconnected = GuestClipboard(pasteboard: board, exchange: { _ in
            throw GuestSessionError.message("Disconnected")
        })
        #expect(!(await disconnected.paste("paste me")))
        #expect(disconnected.error == "Disconnected")
    }
}
