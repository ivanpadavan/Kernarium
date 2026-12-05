// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
import UIKit
@testable import Kernarium

@MainActor
struct GuestTrackpadViewTests {
    private struct Report: Equatable {
        let dx: Int32
        let dy: Int32
        let buttons: UInt32
        let wheel: Int32
        let horizontalWheel: Int32
    }

    @Test
    func relativeMotionScrollAndClicksUseTheMouse() {
        var reports: [Report] = []
        let input = GuestTrackpadInput(connect: { _ in 0 }, mouse: {
            reports.append(Report(dx: $0, dy: $1, buttons: $2, wheel: $3, horizontalWheel: $4))
        })
        input.isActive = true
        input.move(by: CGPoint(x: 0.75, y: -0.5))
        #expect(reports.isEmpty)
        input.move(by: CGPoint(x: 0.75, y: -0.5))
        input.scroll(by: CGPoint(x: -64, y: 64))
        input.click()
        #expect(reports == [
            Report(dx: 1, dy: -1, buttons: 0, wheel: 0, horizontalWheel: 0),
            Report(dx: 0, dy: 0, buttons: 0, wheel: 120, horizontalWheel: 120),
            Report(dx: 0, dy: 0, buttons: 1, wheel: 0, horizontalWheel: 0),
            Report(dx: 0, dy: 0, buttons: 0, wheel: 0, horizontalWheel: 0),
        ])
    }

    @Test
    func inactiveOrUnavailableInputSendsNothingAndRetriesThePlug() {
        var plugs: [Bool] = []
        var available = false
        var reports = 0
        let input = GuestTrackpadInput(connect: {
            plugs.append($0)
            return available ? 0 : -19
        }, mouse: { _, _, _, _, _ in reports += 1 })
        input.click()
        #expect(plugs.isEmpty)
        input.isActive = true
        input.click()
        #expect(reports == 0)
        available = true
        input.click()
        #expect(reports == 2)
        input.move(by: CGPoint(x: 0.75, y: 0))
        input.isActive = false
        #expect(plugs.last == false)
        input.move(by: CGPoint(x: 10, y: 10))
        input.scroll(by: CGPoint(x: 0, y: 64))
        input.click()
        #expect(reports == 2)
        input.isActive = true
        input.move(by: CGPoint(x: 0.75, y: 0))
        #expect(reports == 2, "A previous session's fractional movement must not carry over")
    }

    @Test
    func surfaceDisconnectsTheMouseWhenRemovedFromItsWindow() {
        var plugs: [Bool] = []
        let input = GuestTrackpadInput(connect: { plugs.append($0); return 0 },
                                      mouse: { _, _, _, _, _ in })
        let surface = GuestTrackpadSurface(input: input)
        surface.inputEnabled = true
        #expect(!input.isActive)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        surface.frame = window.bounds
        window.addSubview(surface)
        surface.layoutIfNeeded()
        #expect(input.isActive)
        #expect(surface.pad.frame.maxY <= surface.keyboardLayoutGuide.layoutFrame.minY)
        #expect(surface.pad.gestureRecognizers?.count == 3)
        surface.removeFromSuperview()
        #expect(!input.isActive)
        #expect(plugs == [true, false])
    }
}
