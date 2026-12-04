// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GhosttyTerminal
import Testing
import UIKit
@testable import Kernarium

@MainActor
@Suite(.serialized)
struct DebianAppTests {
    @Test
    func nativeSelectionCopiesPartOfALineAndMultipleLinesIntoAnIOSField() async throws {
        final class SelectionContainer: UIViewController {
            var appeared = false
            override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                appeared = true
            }
        }
        let scene = try windowScene()
        let originalWindow = scene.keyWindow
        let originalClipboard = UIPasteboard.general.string
        let window = UIWindow(windowScene: scene)
        let root = SelectionContainer()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            originalWindow?.makeKey()
            UIPasteboard.general.string = originalClipboard
        }
        try #require(try await eventually(within: .seconds(30)) { root.appeared && window.isKeyWindow })
        window.layoutIfNeeded()
        let contents = "prefix КИРИЛЛИЦА suffix\nsecond 'quoted' line\nthird \"quoted\" line\n"
        for selected in ["КИРИЛЛИЦА", "second 'quoted' line\nthird \"quoted\" line"] {
            let range = (contents as NSString).range(of: selected)
            let selection = ConsoleTextSelectionController(text: contents, range: range)
            root.addChild(selection)
            selection.beginAppearanceTransition(true, animated: false)
            root.view.addSubview(selection.view)
            selection.view.frame = root.view.bounds
            selection.didMove(toParent: root)
            root.view.layoutIfNeeded()
            selection.endAppearanceTransition()
            try #require(try await eventually { selection.textView.isFirstResponder })
            selection.textView.selectedRange = range
            selection.copySelection()
            try #require(UIPasteboard.general.string == selected, "Native copy did not preserve the selected fragment")
            let field = UITextView(frame: CGRect(x: 0, y: 0, width: 300, height: 150))
            root.view.addSubview(field)
            try #require(field.becomeFirstResponder())
            try #require(try await eventually { field.isFirstResponder })
            field.paste(nil)
            try #require(try await eventually { field.text == selected }, "Native paste returned: \(field.text ?? "nil")")
            #expect(field.text == selected)
            field.resignFirstResponder()
            field.removeFromSuperview()
            selection.willMove(toParent: nil)
            selection.beginAppearanceTransition(false, animated: false)
            selection.view.removeFromSuperview()
            selection.endAppearanceTransition()
            selection.removeFromParent()
        }
    }

    @Test
    func terminalGridChangesAreForwardedInRowsAndColumns() async throws {
        final class Sizes: @unchecked Sendable {
            let lock = NSLock()
            var values: [(Int, Int)] = []
            func append(_ rows: Int, _ columns: Int) { lock.withLock { values.append((rows, columns)) } }
            var last: (Int, Int)? { lock.withLock { values.last } }
        }
        let sizes = Sizes()
        let console = SerialConsoleController(input: { _ in }, resize: { sizes.append($0, $1) })
        let scene = try windowScene()
        let window = UIWindow(windowScene: scene)
        let view = console.makeTerminalView()
        window.addSubview(view)
        window.isHidden = false
        defer { console.detach(view); window.isHidden = true }
        view.frame = CGRect(x: 0, y: 0, width: 360, height: 600)
        window.layoutIfNeeded()
        try #require(try await eventually { sizes.last != nil })
        let first = try #require(sizes.last)
        view.frame = CGRect(x: 0, y: 0, width: 600, height: 260)
        window.layoutIfNeeded()
        try #require(try await eventually {
            guard let last = sizes.last else { return false }
            return last.0 < first.0 && last.1 > first.1
        })
    }

    @Test
    func invalidDiskGrowthLeavesOriginalBytesAndCapacityIntact() throws {
        let directory = try makeScratchDirectory("disk-growth-failure")
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("invalid.img")
        let original = Data("a disk without a valid GPT must remain unchanged".utf8)
        try original.write(to: image)
        #expect(throws: (any Error).self) {
            try PersistentDisk.grow(image, to: PersistentDisk.gib)
        }
        #expect(try Data(contentsOf: image) == original)
        #expect(try PersistentDisk.capacity(image) == UInt64(original.count))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["invalid.img"])
    }
}
