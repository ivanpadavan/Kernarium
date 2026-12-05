// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore
import SwiftUI
import UIKit

/// Relative input belongs to the guest's mouse, independent of its desktop
/// session and of the external display's resolution.
@MainActor
final class GuestTrackpadInput {
    typealias Mouse = (Int32, Int32, UInt32, Int32, Int32) -> Void
    private let connect: (Bool) -> Int32
    private let mouse: Mouse
    private var motion = RelativeMotionAccumulator()
    private var scroll = ScrollAccumulator(pointsPerDetent: GuestHardwareInput.continuousPointsPerDetent)

    init(
        connect: @escaping (Bool) -> Int32 = {
            kernarium_runtime_loader_set_input_connected(Int32(KERNARIUM_RUNTIME_INPUT_MOUSE), $0)
        },
        mouse: @escaping Mouse = { dx, dy, buttons, wheel, horizontalWheel in
            _ = kernarium_runtime_loader_send_mouse(dx, dy, buttons, wheel, horizontalWheel)
        }
    ) {
        self.connect = connect
        self.mouse = mouse
    }

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            reset()
            _ = connect(isActive)
        }
    }

    func reset() {
        motion.reset()
        scroll.reset()
    }

    private func ready() -> Bool {
        // The view can appear before the runtime begins its first boot. A
        // gesture retries the plug; the runtime retains it across restarts.
        isActive && connect(true) == 0
    }

    func move(by translation: CGPoint) {
        guard ready() else { return }
        let delta = motion.add(gameControllerDeltaX: translation.x, deltaY: -translation.y)
        guard delta.dx != 0 || delta.dy != 0 else { return }
        mouse(delta.dx, delta.dy, 0, 0, 0)
    }

    func scroll(by translation: CGPoint) {
        guard ready() else { return }
        let delta = scroll.add(translationX: translation.x, translationY: translation.y)
        guard delta.wheel != 0 || delta.horizontalWheel != 0 else { return }
        mouse(0, 0, 0, delta.wheel, delta.horizontalWheel)
    }

    func click() {
        guard ready() else { return }
        mouse(0, 0, UInt32(KERNARIUM_RUNTIME_BUTTON_PRIMARY), 0, 0)
        mouse(0, 0, 0, 0, 0)
    }
}

struct GuestTrackpadView: UIViewRepresentable {
    var isActive: Bool

    func makeUIView(context: Context) -> GuestTrackpadSurface {
        GuestTrackpadSurface()
    }

    func updateUIView(_ view: GuestTrackpadSurface, context: Context) {
        view.inputEnabled = isActive
    }

    static func dismantleUIView(_ view: GuestTrackpadSurface, coordinator: ()) {
        view.inputEnabled = false
    }
}

/// The keyboard stays on the original text display, while this surface's
/// gestures stop at the keyboard's top edge.
final class GuestTrackpadSurface: UIView, UIGestureRecognizerDelegate {
    let input: GuestTrackpadInput
    let pad = UIView()
    private var recognizers: [UIGestureRecognizer] = []

    var inputEnabled = false {
        didSet { updateInput() }
    }

    init(input: GuestTrackpadInput? = nil) {
        self.input = input ?? GuestTrackpadInput()
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        accessibilityIdentifier = "guestTrackpad"
        pad.translatesAutoresizingMaskIntoConstraints = false
        pad.backgroundColor = .secondarySystemBackground
        pad.layer.cornerRadius = 24
        pad.layer.cornerCurve = .continuous
        addSubview(pad)
        NSLayoutConstraint.activate([
            pad.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 12),
            pad.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
            pad.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 12),
            pad.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor, constant: -12),
        ])
        let title = UILabel()
        title.text = "Trackpad"
        title.font = .preferredFont(forTextStyle: .title2)
        title.textColor = .secondaryLabel
        title.adjustsFontForContentSizeCategory = true
        let hint = UILabel()
        hint.text = "Tap to click · Use two fingers to scroll"
        hint.font = .preferredFont(forTextStyle: .footnote)
        hint.textColor = .secondaryLabel
        hint.adjustsFontForContentSizeCategory = true
        hint.numberOfLines = 0
        hint.textAlignment = .center
        let labels = UIStackView(arrangedSubviews: [title, hint])
        labels.axis = .vertical
        labels.alignment = .center
        labels.spacing = 8
        labels.isUserInteractionEnabled = false
        labels.translatesAutoresizingMaskIntoConstraints = false
        pad.addSubview(labels)
        NSLayoutConstraint.activate([
            labels.centerXAnchor.constraint(equalTo: pad.centerXAnchor),
            labels.centerYAnchor.constraint(equalTo: pad.centerYAnchor),
            labels.widthAnchor.constraint(lessThanOrEqualTo: pad.widthAnchor, constant: -24),
        ])
        let move = UIPanGestureRecognizer(target: self, action: #selector(moved(_:)))
        move.minimumNumberOfTouches = 1
        move.maximumNumberOfTouches = 1
        move.delegate = self
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        scroll.delegate = self
        let click = UITapGestureRecognizer(target: self, action: #selector(clicked(_:)))
        click.require(toFail: move)
        click.require(toFail: scroll)
        recognizers = [move, scroll, click]
        for recognizer in recognizers {
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            pad.addGestureRecognizer(recognizer)
        }
        updateInput()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateInput()
    }

    private func updateInput() {
        let enabled = inputEnabled && window != nil
        input.isActive = enabled
        for recognizer in recognizers { recognizer.isEnabled = enabled }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer is UIPanGestureRecognizer && other is UIPanGestureRecognizer
    }

    @objc private func moved(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.numberOfTouches == 1 else {
            recognizer.setTranslation(.zero, in: pad)
            return
        }
        pan(recognizer, send: input.move)
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        pan(recognizer, send: input.scroll)
    }

    private func pan(_ recognizer: UIPanGestureRecognizer, send: (CGPoint) -> Void) {
        switch recognizer.state {
        case .began:
            input.reset()
            fallthrough
        case .changed:
            let translation = recognizer.translation(in: pad)
            recognizer.setTranslation(.zero, in: pad)
            send(translation)
        case .ended, .cancelled, .failed:
            input.reset()
        default:
            break
        }
    }

    @objc private func clicked(_ recognizer: UITapGestureRecognizer) {
        if recognizer.state == .ended { input.click() }
    }
}
