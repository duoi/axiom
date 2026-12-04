import AppKit

struct BoundShortcut: Equatable, Sendable {
    var keyCode: UInt16
    var control: Bool
    var command: Bool
    var option: Bool
    var shift: Bool
}

enum HUDEscape {
    static let keyCode: UInt16 = 53

    /// The hide shortcut dismisses whenever the panel is key. The first responder does not matter.
    static func shouldDismiss(
        keyCode: UInt16,
        control: Bool = false,
        command: Bool = false,
        option: Bool = false,
        shift: Bool = false,
        panelIsKey: Bool,
        menuTracking: Bool,
        hasAttachedSheet: Bool,
        isComposing: Bool,
        bindings: [HUDShortcut: [BoundShortcut]] = HUDShortcuts.defaults
    ) -> Bool {
        guard !isComposing else { return false }
        return HUDShortcuts.action(
            keyCode: keyCode,
            control: control,
            command: command,
            option: option,
            shift: shift,
            panelIsKey: panelIsKey,
            menuTracking: menuTracking,
            hasAttachedSheet: hasAttachedSheet,
            bindings: bindings
        ) == .hide
    }
}

enum HUDShortcut: Equatable {
    case hide
    case send
    case newline
    case cyclePreset
    case cycleCapture
    case addContext
    case toggleIncognito
    case toggleDictation
}

enum HUDShortcuts {
    /// Keypad Enter follows Return when Send is still plain Return.
    private static let keypadEnter: UInt16 = 76

    static let defaults: [HUDShortcut: [BoundShortcut]] = [
        .hide: [plain(53)],
        .send: [plain(36)],
        .newline: [
            BoundShortcut(keyCode: 36, control: false, command: false, option: true, shift: false),
            BoundShortcut(keyCode: 36, control: false, command: false, option: false, shift: true),
        ],
        .cyclePreset: [control(0)],
        .cycleCapture: [control(1)],
        .addContext: [control(8)],
        .toggleIncognito: [control(15)],
        .toggleDictation: [control(39)],
    ]

    static func action(
        keyCode: UInt16,
        control: Bool,
        command: Bool,
        option: Bool,
        shift: Bool,
        panelIsKey: Bool,
        menuTracking: Bool,
        hasAttachedSheet: Bool,
        isComposing: Bool = false,
        bindings: [HUDShortcut: [BoundShortcut]] = defaults
    ) -> HUDShortcut? {
        guard panelIsKey, !menuTracking, !hasAttachedSheet, !isComposing else { return nil }
        let pressed = BoundShortcut(
            keyCode: keyCode,
            control: control,
            command: command,
            option: option,
            shift: shift
        )
        let order: [HUDShortcut] = [
            .newline, .send, .hide, .cyclePreset, .cycleCapture, .addContext, .toggleIncognito, .toggleDictation,
        ]
        for kind in order where bindings[kind]?.contains(pressed) == true {
            return kind
        }
        if pressed == plain(keypadEnter), bindings[.send]?.contains(plain(36)) == true {
            return .send
        }
        return nil
    }

    private static func plain(_ keyCode: UInt16) -> BoundShortcut {
        BoundShortcut(keyCode: keyCode, control: false, command: false, option: false, shift: false)
    }

    private static func control(_ keyCode: UInt16) -> BoundShortcut {
        BoundShortcut(keyCode: keyCode, control: true, command: false, option: false, shift: false)
    }
}

enum CaptureArmState: Equatable, Sendable {
    case disarmed
    case armed(switchedTarget: Bool)

    var isArmed: Bool {
        if case .armed = self { return true }
        return false
    }
}

enum HUDCaptureCycle {
    /// Control-S: arm the current target, switch Screen/Window, then disarm.
    static func advance(
        state: CaptureArmState,
        target: CaptureTarget
    ) -> (state: CaptureArmState, target: CaptureTarget) {
        switch state {
        case .disarmed:
            return (.armed(switchedTarget: false), target)
        case .armed(switchedTarget: false):
            return (.armed(switchedTarget: true), target == .screen ? .window : .screen)
        case .armed(switchedTarget: true):
            return (.disarmed, target)
        }
    }

    static func advance(
        armed: Bool,
        target: CaptureTarget,
        toggledOption: Bool
    ) -> (armed: Bool, target: CaptureTarget, toggledOption: Bool) {
        let current: CaptureArmState = armed ? .armed(switchedTarget: toggledOption) : .disarmed
        let next = advance(state: current, target: target)
        switch next.state {
        case .disarmed:
            return (false, next.target, false)
        case .armed(let switched):
            return (true, next.target, switched)
        }
    }
}

/// Quick panel show/hide fade. Same duration as the overlay scroller.
enum HUDPanelFade {
    static let duration: TimeInterval = HUDLayout.scrollerFadeDuration

    static func animationDuration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0 : duration
    }
}

/// Window-frame resize. Same 160ms ease as the panel fade. Reduce Motion is instant.
enum HUDFrameMotion {
    static func duration(reduceMotion: Bool) -> TimeInterval {
        HUDPanelFade.animationDuration(reduceMotion: reduceMotion)
    }

    /// Symmetric ease in-out. Halfway in time is halfway across the rect.
    static func easeInOut(_ linear: Double) -> Double {
        let t = min(1, max(0, linear))
        return t * t * (3 - 2 * t)
    }

    /// Same ease as the window, for a single length such as the capsule height.
    static func scalar(from start: CGFloat, to end: CGFloat, linearProgress: Double) -> CGFloat {
        let t = CGFloat(easeInOut(linearProgress))
        if t <= 0 { return start }
        if t >= 1 { return end }
        return start + (end - start) * t
    }

    /// Tops within 1pt share one top. A raised reply (past 15 lines) is the case that moves it.
    static let topPinTolerance: CGFloat = 1

    static func pinsTop(from start: NSRect, to end: NSRect) -> Bool {
        abs(start.maxY - end.maxY) <= topPinTolerance
    }

    static func frame(from start: NSRect, to end: NSRect, linearProgress: Double) -> NSRect {
        let t = CGFloat(easeInOut(linearProgress))
        if t <= 0 { return start }
        if t >= 1 { return end }
        let x = start.origin.x + (end.origin.x - start.origin.x) * t
        let width = start.width + (end.width - start.width) * t
        let height = start.height + (end.height - start.height) * t
        if pinsTop(from: start, to: end) {
            return NSRect(x: x, y: start.maxY - height, width: width, height: height)
        }
        return NSRect(
            x: x,
            y: start.origin.y + (end.origin.y - start.origin.y) * t,
            width: width,
            height: height
        )
    }

    /// Non-flipped plate. The host keeps its fitting height and its top on the plate top.
    /// A taller reply hangs below the plate (negative y) until the window catches up.
    /// A shorter reply leaves empty plate below it. Spare room is never above the field.
    static func promptHostFrame(
        plateWidth: CGFloat,
        plateHeight: CGFloat,
        contentHeight: CGFloat
    ) -> NSRect {
        let height = contentHeight > 1 ? contentHeight : plateHeight
        return NSRect(x: 0, y: plateHeight - height, width: plateWidth, height: height)
    }

    static let pourResponse: TimeInterval = 0.50
    static let pourDamping: Double = 0.70
    static let pourOverlap: CGFloat = 22
    static let pourGather: CGFloat = 0.42
    static let pourBridge: CGFloat = 32
    static let pourStagger: TimeInterval = 0.032
    static let pourOpenTick: TimeInterval = 0.64
    static let pourDismissFadeDelay: TimeInterval = 0.20
    static let pourScaleStart: CGFloat = 0.96
    static let pourDismissDuration: TimeInterval = 0.24

    /// Underdamped step from 0 toward 1. It crosses 1, then settles.
    static func pourSpring(elapsed: TimeInterval) -> CGFloat {
        let t = max(0, elapsed)
        let omega = 2 * Double.pi / pourResponse
        let decay = exp(-pourDamping * omega * t)
        let damped = omega * sqrt(max(0, 1 - pourDamping * pourDamping))
        let coast = cos(damped * t) + (pourDamping * omega / damped) * sin(damped * t)
        return CGFloat(1 - decay * coast)
    }

    static func pourDelay(rank: Int) -> TimeInterval {
        TimeInterval(min(max(rank, 0), 2)) * pourStagger
    }

    /// How open the row is: 0 tucked, 1 seated. Opening springs after the delay.
    /// Dismiss eases in with no spring, so nothing bounces while the card fades.
    static func pourPresentation(elapsed: TimeInterval, delay: TimeInterval, opening: Bool) -> CGFloat {
        if elapsed < delay { return opening ? 0 : 1 }
        if opening {
            return pourSpring(elapsed: elapsed - delay)
        }
        return 1 - pourDismissProgress(elapsed: elapsed - delay)
    }

    static func pourDismissProgress(elapsed: TimeInterval) -> CGFloat {
        let unit = min(1, max(0, elapsed / pourDismissDuration))
        return CGFloat(unit * unit)
    }

    static func pourRanks(midXs: [CGFloat], cardWidth: CGFloat) -> [Int] {
        let center = cardWidth / 2
        let ordered = midXs.enumerated().sorted { lhs, rhs in
            let left = abs(lhs.element - center)
            let right = abs(rhs.element - center)
            if abs(left - right) > 0.5 { return left < right }
            return lhs.element < rhs.element
        }
        var ranks = Array(repeating: 0, count: midXs.count)
        for (rank, item) in ordered.enumerated() {
            ranks[item.offset] = rank
        }
        return ranks
    }

    /// Pill starts inside the capsule, pulled toward the middle of the card.
    static func tuckedPillFrame(rest: CGRect, plate: CGRect, cardWidth: CGFloat) -> CGRect {
        let center = cardWidth / 2
        let gathered = rest.midX + (center - rest.midX) * pourGather
        let x = gathered - rest.width / 2
        let y = plate.minY + pourOverlap - rest.height
        return CGRect(x: x, y: y, width: rest.width, height: rest.height)
    }

    static func pouredPillFrame(from start: CGRect, to end: CGRect, presentation: CGFloat) -> CGRect {
        CGRect(
            x: start.origin.x + (end.origin.x - start.origin.x) * presentation,
            y: start.origin.y + (end.origin.y - start.origin.y) * presentation,
            width: end.width,
            height: end.height
        )
    }

    /// High while the row still overlaps the capsule. Zero once the slowest pill has opened the rest gap.
    static func pourSpacing(slowestVerticalGap: CGFloat) -> CGFloat {
        let opening = -pourOverlap
        let span = HUDSplitChromeLayout.pillGap - opening
        let traveled = min(span, max(0, slowestVerticalGap - opening))
        return pourBridge * (1 - traveled / span)
    }

    static func pourCapsuleScale(presentation: CGFloat) -> CGFloat {
        pourScaleStart + (1 - pourScaleStart) * presentation
    }

    static func scaledPlateFrame(plate: CGRect, scale: CGFloat) -> CGRect {
        let width = plate.width * scale
        let height = plate.height * scale
        return CGRect(
            x: plate.midX - width / 2,
            y: plate.midY - height / 2,
            width: width,
            height: height
        )
    }

    static func matches(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.5
            && abs(lhs.origin.y - rhs.origin.y) < 0.5
            && abs(lhs.size.width - rhs.size.width) < 0.5
            && abs(lhs.size.height - rhs.size.height) < 0.5
    }
}

final class HUDPanel: NSPanel {
    var onCancel: (() -> Void)?
    var menuTracking = false
    private enum PlacementState {
        case unplaced
        case placed(pinTopMaxY: CGFloat?)
    }

    private enum FadeState {
        case idle
        case revealing(token: Int)
        case dismissing(token: Int)
    }

    private struct ChromeTick {
        var start: TimeInterval
        var duration: TimeInterval
    }

    private enum TickerState {
        case idle
        case running(timer: Timer, frameAnim: FrameAnim?, chromeTick: ChromeTick?)
    }

    private var placement: PlacementState = .unplaced
    private let cardWidth: CGFloat = HUDMetrics.cardWidth
    /// Transparent room around the card so the New UI open spring is not clipped.
    /// Card math stays in card space. Only the window frame carries the margin.
    var chromeMargin = NSEdgeInsetsZero {
        didSet {
            guard !NSEdgeInsetsEqual(oldValue, chromeMargin) else { return }
            let card = Self.card(in: frame, margin: oldValue)
            setFrame(Self.window(around: card, margin: chromeMargin), display: false)
        }
    }
    private var nextFadeToken = 0
    private var fadeState: FadeState = .idle
    var isFadingOut: Bool {
        if case .dismissing = fadeState { return true }
        return false
    }
    var onFrameStep: ((Bool) -> Void)?
    private var ticker: TickerState = .idle

    private struct FrameAnim {
        var from: NSRect
        var to: NSRect
        var fromCapsule: CGFloat
        var toCapsule: CGFloat
        var start: TimeInterval
        var duration: TimeInterval
    }

    private var activeFrameAnim: FrameAnim? {
        if case .running(_, let anim, _) = ticker { return anim }
        return nil
    }

    private var activeChromeTick: ChromeTick? {
        if case .running(_, _, let tick) = ticker { return tick }
        return nil
    }

    var isAnimatingFrame: Bool { activeFrameAnim != nil }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.minCardHeight),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        isOneShot = true
        animationBehavior = .none
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleEscapeEvent(event) { return true }
        if menuTracking { return super.performKeyEquivalent(with: event) }
        guard let action = EditCommands.action(for: event) else {
            return super.performKeyEquivalent(with: event)
        }
        if NSApp.sendAction(action, to: nil, from: self) {
            return true
        }
        if let field = promptField() {
            makeFirstResponder(field)
            if NSApp.sendAction(action, to: nil, from: self) {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if handleEscapeEvent(event) { return }
        super.keyDown(with: event)
    }

    @discardableResult
    func handleEscapeEvent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard HUDEscape.shouldDismiss(
            keyCode: event.keyCode,
            control: flags.contains(.control),
            command: flags.contains(.command),
            option: flags.contains(.option),
            shift: flags.contains(.shift),
            panelIsKey: isKeyWindow,
            menuTracking: menuTracking,
            hasAttachedSheet: attachedSheet != nil,
            isComposing: isComposingInput,
            bindings: CardShortcutBindings.current()
        ) else {
            return false
        }
        onCancel?()
        return true
    }

    var isComposingInput: Bool {
        (firstResponder as? any NSTextInputClient)?.hasMarkedText() ?? false
    }

    private func promptField() -> NSTextField? {
        var queue = contentView?.subviews ?? []
        while let view = queue.popLast() {
            if let field = view as? NSTextField { return field }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    override func cancelOperation(_ sender: Any?) {
        if attachedSheet != nil {
            super.cancelOperation(sender)
            return
        }
        if menuTracking || isComposingInput { return }
        onCancel?()
    }

    func centerOnMouseScreen(height: CGFloat) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let size = NSSize(width: cardWidth, height: max(HUDMetrics.minCardHeight, height))
        let origin = HUDLayout.launchOrigin(size: size, visibleFrame: visible)
        cancelFrameAnimation()
        placement = .unplaced
        setCardFrame(NSRect(origin: origin, size: size), display: true)
        placement = .placed(pinTopMaxY: nil)
        invalidateShadow()
    }

    func resizeForReply(
        to height: CGFloat,
        replyLines: Int,
        chromeHeight: CGFloat = HUDMetrics.minCardHeight,
        targetCapsule: CGFloat? = nil,
        shownCapsule: CGFloat? = nil,
        animated: Bool
    ) {
        let current = presentedFrame()
        let pinTopMaxY: CGFloat
        switch placement {
        case .unplaced:
            pinTopMaxY = current.maxY
        case .placed(let existing):
            pinTopMaxY = existing ?? current.maxY
            if existing == nil {
                placement = .placed(pinTopMaxY: pinTopMaxY)
            }
        }
        let visible = screen?.visibleFrame
        var next = HUDLayout.frameForReplyGrowth(
            x: current.origin.x,
            pinTopMaxY: pinTopMaxY,
            height: height,
            replyLines: replyLines,
            chromeHeight: chromeHeight,
            visibleFrame: visible
        )
        let targetCap = targetCapsule ?? 0
        if let anim = activeFrameAnim,
           HUDFrameMotion.matches(anim.to, next),
           abs(anim.toCapsule - targetCap) < 0.5 {
            return
        }
        if case .unplaced = placement {
            next.origin = cardFrame.origin
            finishFrameAnimation(at: next)
            return
        }
        if HUDFrameMotion.matches(current, next), targetCapsule == nil || abs((shownCapsule ?? targetCap) - targetCap) < 0.5 {
            finishFrameAnimation(at: next)
            return
        }
        let duration = animated
            ? HUDFrameMotion.duration(
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
            : 0
        if duration == 0 {
            finishFrameAnimation(at: next)
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        let fromCap: CGFloat
        if let anim = activeFrameAnim {
            let linear = min(1, (now - anim.start) / anim.duration)
            fromCap = HUDFrameMotion.scalar(from: anim.fromCapsule, to: anim.toCapsule, linearProgress: linear)
        } else {
            fromCap = shownCapsule ?? targetCap
        }
        let anim = FrameAnim(
            from: current,
            to: next,
            fromCapsule: fromCap,
            toCapsule: targetCap,
            start: now,
            duration: duration
        )
        if !HUDFrameMotion.matches(cardFrame, current) {
            setCardFrame(current, display: false)
        }
        setTicker(frameAnim: anim, chromeTick: activeChromeTick)
    }

    /// Capsule height on this frame. Falls back to the settled height once the ease ends.
    func displayedCapsuleHeight(fallback: CGFloat) -> CGFloat {
        guard let anim = activeFrameAnim else { return fallback }
        let linear = (Date().timeIntervalSinceReferenceDate - anim.start) / anim.duration
        if linear >= 1 { return anim.toCapsule }
        return HUDFrameMotion.scalar(from: anim.fromCapsule, to: anim.toCapsule, linearProgress: linear)
    }

    /// Same timer as the window ease, for pill slides that do not change the window size.
    func beginChromeTick(duration: TimeInterval? = nil) {
        let resolved = duration ?? HUDFrameMotion.duration(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        guard resolved > 0 else { return }
        let tick = ChromeTick(start: Date().timeIntervalSinceReferenceDate, duration: resolved)
        setTicker(frameAnim: activeFrameAnim, chromeTick: tick)
    }

    var cardFrame: NSRect { Self.card(in: frame, margin: chromeMargin) }

    private static func card(in window: NSRect, margin: NSEdgeInsets) -> NSRect {
        NSRect(
            x: window.minX + margin.left,
            y: window.minY + margin.bottom,
            width: window.width - margin.left - margin.right,
            height: window.height - margin.top - margin.bottom
        )
    }

    private static func window(around card: NSRect, margin: NSEdgeInsets) -> NSRect {
        NSRect(
            x: card.minX - margin.left,
            y: card.minY - margin.bottom,
            width: card.width + margin.left + margin.right,
            height: card.height + margin.top + margin.bottom
        )
    }

    private func setCardFrame(_ card: NSRect, display: Bool) {
        setFrame(Self.window(around: card, margin: chromeMargin), display: display)
    }

    private func presentedFrame() -> NSRect {
        guard let anim = activeFrameAnim else { return cardFrame }
        let linear = (Date().timeIntervalSinceReferenceDate - anim.start) / anim.duration
        if linear >= 1 { return anim.to }
        return HUDFrameMotion.frame(from: anim.from, to: anim.to, linearProgress: linear)
    }

    private func finishFrameAnimation(at rect: NSRect) {
        setTicker(frameAnim: nil, chromeTick: activeChromeTick)
        setCardFrame(rect, display: true)
        invalidateShadow()
    }

    private func cancelFrameAnimation() {
        setTicker(frameAnim: nil, chromeTick: nil)
    }

    private func setTicker(frameAnim: FrameAnim?, chromeTick: ChromeTick?) {
        if frameAnim == nil, chromeTick == nil {
            if case .running(let timer, _, _) = ticker {
                timer.invalidate()
            }
            ticker = .idle
            return
        }
        let timer: Timer
        if case .running(let existing, _, _) = ticker {
            timer = existing
        } else {
            let created = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepFrameAnimation()
                }
            }
            RunLoop.main.add(created, forMode: .common)
            timer = created
        }
        ticker = .running(timer: timer, frameAnim: frameAnim, chromeTick: chromeTick)
    }

    private func stepFrameAnimation() {
        guard case .running(_, var frameAnim, var chromeTick) = ticker else { return }
        let hadFrameAnim = frameAnim != nil
        let now = Date().timeIntervalSinceReferenceDate
        if let anim = frameAnim {
            let linear = (now - anim.start) / anim.duration
            if linear >= 1 {
                frameAnim = nil
                setCardFrame(anim.to, display: false)
                invalidateShadow()
            } else {
                let rect = HUDFrameMotion.frame(from: anim.from, to: anim.to, linearProgress: linear)
                setCardFrame(rect, display: false)
            }
        }
        if let tick = chromeTick {
            let linear = (now - tick.start) / tick.duration
            if linear >= 1 {
                chromeTick = nil
            }
        }
        setTicker(frameAnim: frameAnim, chromeTick: chromeTick)
        onFrameStep?(hadFrameAnim)
        displayIfNeeded()
    }

    func reveal() {
        nextFadeToken += 1
        let token = nextFadeToken
        fadeState = .revealing(token: token)
        let duration = HUDPanelFade.animationDuration(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        if !isVisible {
            alphaValue = 0
        }
        orderFrontRegardless()
        makeKey()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            animator().alphaValue = 1
        } completionHandler: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, case .revealing(let current) = self.fadeState, current == token else { return }
                    self.alphaValue = 1
                    self.fadeState = .idle
                }
            }
        }
    }

    func fadeOut(delay: TimeInterval = 0, completion: @escaping @Sendable () -> Void) {
        guard isVisible else {
            completion()
            return
        }
        nextFadeToken += 1
        let token = nextFadeToken
        fadeState = .dismissing(token: token)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = HUDPanelFade.animationDuration(reduceMotion: reduce)
        // Drop key so ESC / typing do not stick on a vanishing card.
        resignKey()
        let fade = { [weak self] in
            guard let self, case .dismissing(let current) = self.fadeState, current == token else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                self.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, case .dismissing(let current) = self.fadeState, current == token else { return }
                        self.orderOut(nil)
                        self.alphaValue = 1
                        self.fadeState = .idle
                        completion()
                    }
                }
            }
        }
        if delay > 0, !reduce {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    fade()
                }
            }
        } else {
            fade()
        }
    }
}
