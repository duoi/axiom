import AppKit
import SwiftUI

@MainActor
final class HUDController: NSObject, NSWindowDelegate {
    let panel = HUDPanel()
    let model: HUDModel
    let store: EndpointStore

    private var hosting: ClickThroughHosting<HUDView>?
    private var promptAnchor: PromptAnchorView?
    private var glass: NSGlassEffectView?
    private var glassContainer: NSGlassEffectContainerView?
    private var solid: SolidCardView?
    private(set) var pillViews: [HUDPillID: NSView] = [:]
    private struct MountedChrome: Equatable {
        enum Layout: Equatable { case plate, split }
        enum Surface: Equatable { case glass, solid }
        var layout: Layout
        var surface: Surface
    }

    private enum LipDisplayState {
        case hidden
        case visible
        case retracting

        var showsLip: Bool { self != .hidden }
    }

    private var mountedChrome: MountedChrome?
    var chrome: HUDChromeWrapper?
    private var lip: ErrorLipBand?
    private var settledCardHeight: CGFloat = HUDMetrics.minCardHeight
    private var layoutCard: CGFloat = HUDMetrics.minCardHeight
    private var lipState: LipDisplayState = .hidden
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var menuBegin: NSObjectProtocol?
    private var menuEnd: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var activationObservers: [NSObjectProtocol] = []
    var settingsWindow: NSWindow?
    var debugWindow: NSWindow?
    var transcriptWindow: NSWindow?
    var capture: VoiceCapture?
    var voiceState: VoiceSessionState = .off
    var voiceTask: Task<Void, Never>?
    var voicePoll: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?

    init(store: EndpointStore) {
        self.store = store
        self.model = HUDModel(store: store)
        super.init()
        model.onOpenSettings = { [weak self] in self?.openSettings() }
        model.onAddContext = { [weak self] in self?.addContext() }
        model.onCaptureScreen = { [weak self] in self?.captureForSend() }
        model.onCancelCapture = { [weak self] in
            self?.captureTask?.cancel()
            self?.captureTask = nil
        }
        model.onLayout = { [weak self] in
            guard let self else { return }
            self.syncFrame(animated: self.panel.isVisible && !self.panel.isFadingOut)
        }
        panel.onFrameStep = { [weak self] frameMoved in
            self?.layoutChrome(frameMoved: frameMoved)
        }
        model.onToggleDictation = { [weak self] in self?.toggleDictation() }
        model.onSetWake = { [weak self] on in self?.setWake(on) }
        model.onSendBegan = { [weak self] in self?.handleSendBegan() }
        store.onAppearanceChange = { [weak self] in self?.applyAppearance() }
        // Any focus change can move you into or out of Settings, its sheet, or its popover.
        for name in [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification
        ] {
            activationObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restackAuxiliaryWindows() }
            })
        }
        DebugPreviewStore.shared.setDebugEnabled(store.showsDebug())
        store.onDebugToolsChange = { [weak self] on in
            guard let self else { return }
            DebugPreviewStore.shared.setDebugEnabled(on)
            if !on {
                DebugHTTPTranscript.setArmed(false)
                model.debugDriven = false
                debugWindow?.close()
                transcriptWindow?.close()
            }
        }
        DebugPreviewStore.shared.onChange = { [weak self] in
            self?.refreshActiveGlow()
        }
        panel.onCancel = { [weak self] in self?.userDismiss(clickOutside: false) }
        panel.delegate = self
        installChrome()
        installMonitors()
    }

    func toggle() {
        if panel.isVisible && !panel.isFadingOut {
            userDismiss(clickOutside: false)
        } else {
            show()
        }
    }

    func show() {
        if panel.isVisible && !panel.isFadingOut {
            panel.orderFrontRegardless()
            panel.makeKey()
            DispatchQueue.main.async { [weak self] in
                self?.model.focusField()
            }
            return
        }
        if !panel.isVisible {
            rebuildChromeIfNeeded()
            let answerLines = model.wrappedDisplayAnswerLines
            let showsReply = HistoryChromePolicy.showsReplyRegion(
                answer: model.session.displayAnswer,
                phase: model.session.phase,
                historyExpanded: model.historyExpanded,
                toolLine: model.toolLine
            )
            let card = HUDLayout.settledHeight(
                proposed: measuredMetrics(answerLines: answerLines, showsReply: showsReply).fitted,
                previous: settledCardHeight,
                lineCount: model.promptLineCount,
                multiline: model.displayedMultiline,
                minimum: store.usesNewUI ? HUDMetrics.rowHeight : HUDMetrics.minCardHeight
            )
            settledCardHeight = card
            panel.centerOnMouseScreen(
                height: HUDSplitChromeLayout.panelHeight(
                    splitEnabled: store.usesNewUI,
                    settledCapsuleHeight: card,
                    hasLip: model.lipMessage != nil
                )
            )
            syncFrame(animated: false)
            if store.usesNewUI {
                chrome?.beginPour(opening: true)
            }
        } else if panel.isFadingOut, store.usesNewUI {
            // Shown again mid-dismiss: turn the pills around from where they are.
            chrome?.beginPour(opening: true)
        }
        panel.reveal()
        model.cardIsKey = true
        DispatchQueue.main.async { [weak self] in
            self?.model.focusField()
        }
    }

    func shutdown() {
        captureTask?.cancel()
        captureTask = nil
        voiceTask?.cancel()
        voiceTask = nil
        voicePoll?.cancel()
        voicePoll = nil
        capture?.stop()
        capture = nil
        voiceState = .off
        model.persistHistoryIfNeeded()
        store.historyStore.flush()
        model.cancelForQuit()
    }

    func startVoiceIfNeeded() {
        guard store.wakeOnAxiom, !model.debugDriven else { return }
        startVoiceTask { await $0.startWakeCapture(prompt: false) }
    }

    func userDismiss(clickOutside: Bool) {
        guard model.dismiss(clickOutside: clickOutside) else { return }
        endDictation(keepWakeCapture: true)
        CaptureHighlight.hidePersistent()
        guard panel.isVisible else { return }
        if store.usesNewUI {
            chrome?.beginPour(opening: false)
            panel.fadeOut(delay: HUDFrameMotion.pourDismissFadeDelay) { }
        } else {
            panel.fadeOut { }
        }
    }

    private func desiredChrome() -> MountedChrome {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let surface: MountedChrome.Surface = HUDMaterial.usesSolidCard(reduceTransparency: reduceTransparency) ? .solid : .glass
        let layout: MountedChrome.Layout = store.usesNewUI ? .split : .plate
        return MountedChrome(layout: layout, surface: surface)
    }

    private func installChrome() {
        let host = ClickThroughHosting(rootView: HUDView(model: model, store: store))
        host.safeAreaRegions = []
        host.setContentHuggingPriority(.required, for: .vertical)
        hosting = host
        let desired = desiredChrome()
        mount(host, chromeSpec: desired)
        mountedChrome = desired
        accessibilityObserver = NotificationCenter.default.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebuildChromeIfNeeded(force: true)
            }
        }
    }

    private func rebuildChromeIfNeeded(force: Bool = false) {
        let desired = desiredChrome()
        if !force && mountedChrome == desired && panel.contentView != nil { return }
        applyAppearance()
    }

    private func applyAppearance() {
        guard let hosting else { return }
        let desired = desiredChrome()
        if panel.contentView == nil || mountedChrome != desired {
            mount(hosting, chromeSpec: desired)
            mountedChrome = desired
            syncFrame(animated: false)
            // The region swap builds a new prompt editor. Settle it now so focus reaches the live one.
            hosting.layoutSubtreeIfNeeded()
            if panel.isVisible {
                DispatchQueue.main.async { [weak self] in
                    self?.model.focusField()
                }
            }
            return
        }
        if desired.surface == .glass {
            if desired.layout == .split {
                if let glass {
                    (glass as? CardGlassView)?.masksAncestors = false
                    applyGlass(
                        glass,
                        cornerRadius: HUDSplitChromeLayout.capsuleCornerRadius(height: chrome?.splitCapsuleHeight ?? HUDMetrics.rowHeight)
                    )
                }
                for case let pill as NSGlassEffectView in pillViews.values {
                    applyGlass(pill, cornerRadius: HUDSplitChromeLayout.pillHeight / 2)
                }
            } else {
                applyGlass(glass ?? CardGlassView())
            }
        }
    }

    private func refreshPressHighlights() {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let canSend = model.session.canSend || model.captureArmed || model.session.showsStop
        for (id, view) in pillViews {
            guard let pill = view as? PillGlassView else { continue }
            switch id {
            case .send:
                pill.pressHighlight = canSend
            case .shortcut:
                pill.pressHighlight = store.savesHistory
            default:
                pill.pressHighlight = true
            }
            if #available(macOS 27.0, *) {
                pill.effectIsInteractive = pill.pressHighlight && !reduce
            }
        }
    }

    private func applyGlass(_ glassView: NSGlassEffectView, cornerRadius: CGFloat = HUDMetrics.cornerRadius) {
        let style = HUDMaterial.effectStyle(matte: store.usesMatte)
        glassView.style = style == .regular ? .regular : .clear
        glassView.cornerRadius = cornerRadius
        let veil = HUDMaterial.veilOpacity(glassAmount: store.glassAmount)
        glassView.tintColor = veil == 0 ? nil : NSColor.windowBackgroundColor.withAlphaComponent(veil)
        if #available(macOS 27.0, *) {
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            // Only pills press. The card is a text surface, not a button.
            let interactive = !reduce && ((glassView as? PillGlassView)?.pressHighlight ?? false)
            glassView.effectIsInteractive = interactive
        }
        // Regular glass is opaque, so the window shadow becomes a black box while the panel is key.
        panel.hasShadow = style != .regular
        panel.invalidateShadow()
        if let card = glassView as? CardGlassView, card.masksAncestors {
            card.containKeyFringe()
        }
    }

    private func mount(_ hosting: NSView, chromeSpec: MountedChrome) {
        let anchor = promptAnchor ?? PromptAnchorView(host: hosting)
        promptAnchor = anchor
        // Setting the same contentView again is a no-op, so the glass would stay empty after a remount.
        glass?.contentView = nil
        anchor.removeFromSuperview()
        let chrome = self.chrome ?? HUDChromeWrapper(
            frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.minCardHeight)
        )
        self.chrome = chrome
        if chromeSpec.layout == .split {
            mountSplit(anchor: anchor, hosting: hosting, chrome: chrome, lip: lip, surface: chromeSpec.surface)
            return
        }
        removeSplitPills()
        panel.chromeMargin = NSEdgeInsetsZero
        chrome.margin = NSEdgeInsetsZero
        self.hosting?.rootView = HUDView(model: model, store: store, region: .plate)
        if chromeSpec.surface == .solid {
            let card = solid ?? SolidCardView(frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.minCardHeight))
            solid = card
            card.embed(anchor)
            glass?.contentView = nil
            glassContainer?.contentView = nil
            glass?.removeFromSuperview()
            chrome.plate = card
            chrome.lip = lip
            chrome.embedPlateAndLip()
            chrome.autoresizingMask = []
            panel.contentView = chrome
        } else {
            let glassView = glass ?? CardGlassView(frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.minCardHeight))
            glass = glassView
            (glassView as? CardGlassView)?.masksAncestors = true
            applyGlass(glassView)
            glassView.contentView = anchor
            let container = glassContainer ?? HUDGlassContainer(
                frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.minCardHeight)
            )
            glassContainer = container
            container.spacing = HUDMaterial.glassContainerSpacing
            (container as? HUDGlassContainer)?.passesThroughGaps = false
            solid?.removeFromSuperview()
            chrome.plate = glassView
            chrome.lip = lip
            chrome.embedPlateAndLip()
            chrome.wantsLayer = true
            chrome.layer?.isOpaque = false
            chrome.layer?.backgroundColor = NSColor.clear.cgColor
            chrome.autoresizingMask = [.width, .height]
            container.contentView = chrome
            panel.contentView = container
        }
        clipHosting(hosting)
        anchor.clipsToBounds = true
    }

    private func mountSplit(
        anchor: PromptAnchorView,
        hosting: NSView,
        chrome: HUDChromeWrapper,
        lip: ErrorLipBand?,
        surface: MountedChrome.Surface
    ) {
        self.hosting?.rootView = HUDView(model: model, store: store, region: .capsule)
        removeSplitPills()
        chrome.usesSplit = true
        panel.chromeMargin = HUDSplitChromeLayout.windowMargin
        chrome.margin = HUDSplitChromeLayout.windowMargin
        if surface == .solid {
            let card = solid ?? SolidCardView(frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.rowHeight))
            solid = card
            card.embed(anchor)
            glass?.contentView = nil
            glass?.removeFromSuperview()
            glassContainer?.contentView = nil
            chrome.plate = card
            panel.contentView = chrome
        } else {
            let glassView = glass ?? CardGlassView(frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.rowHeight))
            glass = glassView
            (glassView as? CardGlassView)?.masksAncestors = false
            applyGlass(
                glassView,
                cornerRadius: HUDSplitChromeLayout.capsuleCornerRadius(height: HUDMetrics.rowHeight)
            )
            glassView.contentView = anchor
            let container = (glassContainer as? HUDGlassContainer) ?? HUDGlassContainer(
                frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDMetrics.minCardHeight)
            )
            glassContainer = container
            container.passesThroughGaps = true
            container.spacing = HUDMaterial.glassContainerSpacing
            solid?.removeFromSuperview()
            chrome.plate = glassView
            chrome.wantsLayer = true
            chrome.layer?.isOpaque = false
            chrome.layer?.backgroundColor = NSColor.clear.cgColor
            chrome.layer?.cornerRadius = 0
            chrome.layer?.masksToBounds = false
            chrome.layer?.mask = nil
            chrome.autoresizingMask = [.width, .height]
            container.contentView = chrome
            panel.contentView = container
        }
        chrome.lip = lip
        chrome.embedPlateAndLip()
        chrome.layer?.cornerRadius = 0
        chrome.layer?.masksToBounds = false
        chrome.layer?.mask = nil
        clipHosting(hosting)
        hosting.layer?.cornerRadius = HUDSplitChromeLayout.capsuleCornerRadius(height: HUDMetrics.rowHeight)
        anchor.clipsToBounds = true
        syncSplitPills()
    }

    private func syncSplitPills() {
        guard store.usesNewUI, let chrome else { return }
        let columns = HUDPillID.columns(
            showsPreset: store.showsPresetControl
        )
        let wantSolid = (mountedChrome ?? desiredChrome()).surface == .solid
        let live = columns.leading + columns.trailing
        let removed = pillViews.keys.filter { !live.contains($0) }
        for id in removed {
            if let view = pillViews[id] {
                chrome.retirePill(view)
            }
            pillViews.removeValue(forKey: id)
        }
        func holder(for id: HUDPillID) -> NSView {
            if let existing = pillViews[id] { return existing }
            let host = ClickThroughHosting(
                rootView: HUDPillView(id: id, model: model, store: store)
            )
            host.safeAreaRegions = []
            let view: NSView
            if wantSolid {
                let pill = SolidPillView(frame: .zero)
                pill.embed(host)
                view = pill
            } else {
                let pill = PillGlassView(frame: .zero)
                applyGlass(pill, cornerRadius: HUDSplitChromeLayout.pillHeight / 2)
                pill.contentView = host
                view = pill
            }
            chrome.addSubview(view)
            pillViews[id] = view
            return view
        }
        let existed = !pillViews.isEmpty
        let inserted = live.contains { pillViews[$0] == nil }
        chrome.splitLeading = columns.leading.map(holder)
        chrome.splitTrailing = columns.trailing.map(holder)
        chrome.invalidatePillWidths()
        if existed, !removed.isEmpty || inserted, !chrome.isPouring {
            chrome.beginPillSlide()
            panel.beginChromeTick()
        }
    }

    private func removeSplitPills() {
        for view in pillViews.values {
            view.removeFromSuperview()
        }
        pillViews.removeAll()
        chrome?.cancelPillSlide()
        chrome?.cancelPour()
        chrome?.splitLeading = []
        chrome?.splitTrailing = []
        chrome?.usesSplit = false
    }

    private func clipHosting(_ hosting: NSView) {
        hosting.wantsLayer = true
        hosting.clipsToBounds = true
        hosting.layer?.isOpaque = false
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.layer?.cornerRadius = HUDMetrics.cornerRadius
        hosting.layer?.cornerCurve = .continuous
        hosting.layer?.masksToBounds = true
    }

    private static let chipRowHeight: CGFloat = ceil(PromptLayout.lineHeight(for: .systemFont(ofSize: 12))) + 14

    /// Deterministic card height computed directly from layout constants and cached line counts,
    /// avoiding an offscreen NSHostingView probe.
    private func measuredMetrics(answerLines: Int, showsReply: Bool) -> (fitted: CGFloat, chromeHeight: CGFloat) {
        guard hosting != nil else { return (HUDLayout.cardHeight(), HUDLayout.cardHeight()) }
        let promptHeight: CGFloat = model.displayedMultiline
            ? PromptLayout.rowHeight(visibleLines: model.promptLineCount, font: PromptLayout.font())
            : HUDMetrics.rowHeight
        let chipsHeight: CGFloat = model.session.chips.isEmpty ? 0 : Self.chipRowHeight
        let floor = store.usesNewUI ? HUDMetrics.rowHeight : HUDMetrics.minCardHeight
        let chromeHeight: CGFloat
        if store.usesNewUI {
            chromeHeight = max(floor, promptHeight + chipsHeight + (showsReply ? 0.5 : 0))
        } else {
            chromeHeight = max(floor, promptHeight + chipsHeight + 0.5 + HUDMetrics.rowHeight + HUDLayout.cardBottomSlack)
        }

        let showsToolStatus = (model.toolLine.map { !$0.isEmpty } ?? false) || model.hasPendingOpen
        var toolExtra: CGFloat = 0
        if showsToolStatus {
            if let line = model.toolLine, !line.isEmpty {
                let width = HUDLayout.rowWidth - HUDMetrics.controlSize
                let rect = (line as NSString).boundingRect(
                    with: NSSize(width: max(width, 40), height: 200),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: NSFont.preferredFont(forTextStyle: .callout)]
                )
                toolExtra += ceil(rect.height)
            }
            if model.hasPendingOpen {
                if toolExtra > 0 { toolExtra += 8 }
                toolExtra += 24
            }
        }

        let replyHeight: CGFloat
        if !showsReply {
            replyHeight = 0
        } else if model.historyExpanded {
            replyHeight = HUDLayout.replyBodyHeight(lines: HUDLayout.replyMaxLines) + HUDLayout.replyScrollVerticalPadding
        } else if model.session.phase == .waiting, model.session.displayAnswer.isEmpty, !showsToolStatus {
            replyHeight = 0
        } else if answerLines > HUDLayout.replyMaxLines {
            replyHeight = HUDLayout.replyBodyHeight(lines: answerLines)
                + HUDLayout.replyScrollVerticalPadding
                + (showsToolStatus ? 6 + toolExtra + 12 : 0)
        } else {
            let textHeight = model.session.displayAnswer.isEmpty ? 0 : HUDLayout.replyBodyHeight(lines: answerLines)
            let gap: CGFloat = (!model.session.displayAnswer.isEmpty && showsToolStatus) ? 6 : 0
            replyHeight = textHeight + gap + toolExtra + HUDLayout.replyScrollVerticalPadding
        }

        let rawFitted = chromeHeight + replyHeight
        let baseCap = HUDLayout.cappedCardHeight(proposed: rawFitted, chromeHeight: chromeHeight)
        let paddedCap = showsReply
            ? baseCap + HUDLayout.replyScrollVerticalPadding
            : baseCap
        let resolvedFitted: CGFloat
        if store.usesNewUI {
            resolvedFitted = min(max(floor, rawFitted), max(floor, paddedCap))
        } else {
            let capped = min(max(HUDMetrics.minCardHeight, rawFitted), paddedCap)
            resolvedFitted = HUDLayout.cardHeight(fittingHeight: capped)
        }
        return (resolvedFitted, chromeHeight)
    }

    private func ensureLipMounted() -> ErrorLipBand {
        if let existing = lip { return existing }
        let created = ErrorLipBand(frame: NSRect(x: 0, y: 0, width: HUDMetrics.cardWidth, height: HUDLayout.lipHeight))
        lip = created
        chrome?.lip = created
        chrome?.embedPlateAndLip()
        return created
    }

    private func syncFrame(animated: Bool = false) {
        let answerLines = model.wrappedDisplayAnswerLines
        let showsReply = HistoryChromePolicy.showsReplyRegion(
            answer: model.session.displayAnswer,
            phase: model.session.phase,
            historyExpanded: model.historyExpanded,
            toolLine: model.toolLine
        )
        let metrics = measuredMetrics(answerLines: answerLines, showsReply: showsReply)
        let fitted = metrics.fitted
        let chromeHeight = metrics.chromeHeight
        let card = HUDLayout.settledHeight(
            proposed: fitted,
            previous: settledCardHeight,
            lineCount: model.promptLineCount,
            multiline: model.displayedMultiline,
            minimum: store.usesNewUI ? HUDMetrics.rowHeight : HUDMetrics.minCardHeight
        )
        settledCardHeight = card
        let message = model.lipMessage
        let hasLip = message != nil
        let height = HUDSplitChromeLayout.panelHeight(
            splitEnabled: store.usesNewUI,
            settledCapsuleHeight: card,
            hasLip: hasLip
        )
        let growthLines = HUDLayout.replyGrowthLines(
            answerLines: answerLines,
            historyExpanded: model.historyExpanded
        )
        var growthChrome = chromeHeight
        if store.usesNewUI {
            growthChrome += HUDSplitChromeLayout.pillGap + HUDSplitChromeLayout.pillHeight
        }
        if hasLip {
            growthChrome += HUDLayout.lipVisible
        }
        if showsReply {
            growthChrome += HUDLayout.replyScrollVerticalPadding
        }
        if hasLip {
            lipState = .visible
        } else if lipState == .visible {
            lipState = .retracting
        }
        if store.usesNewUI, animated, chrome?.isPouring == true, abs((chrome?.splitCapsuleHeight ?? card) - card) > 0.5 {
            chrome?.handoffPourToGrowth()
        }
        panel.resizeForReply(
            to: height,
            replyLines: growthLines,
            chromeHeight: growthChrome,
            targetCapsule: store.usesNewUI ? card : nil,
            shownCapsule: store.usesNewUI ? (chrome?.splitCapsuleHeight ?? card) : nil,
            animated: animated
        )
        layoutCard = card
        if store.usesNewUI {
            syncSplitPills()
            refreshPressHighlights()
        }
        layoutChrome()
        if let message {
            ensureLipMounted().apply(
                message,
                onTap: { [weak self] in self?.handleLipTap(message.action) },
                onDismiss: { [weak self] in self?.model.dismissLip() }
            )
        }
        syncDictationGlow()
    }

    /// Plate tracks the live window rect. Content stays on the pinned edge while the frame eases.
    private func layoutChrome(frameMoved: Bool = false) {
        let card = layoutCard
        // Views fill the window, margin included. Card heights below stay in card space.
        let windowBounds = NSRect(origin: .zero, size: panel.frame.size)
        if !panel.isAnimatingFrame, lipState == .retracting {
            lipState = .hidden
        }
        let showLip = lipState.showsLip
        let reveal = HUDLayout.lipPlacement(
            windowHeight: panel.cardFrame.height,
            cardHeight: card,
            cardWidth: HUDMetrics.cardWidth,
            hasLip: showLip
        ).revealed
        chrome?.usesSplit = store.usesNewUI
        chrome?.hasLip = showLip
        if store.usesNewUI {
            let displayed = panel.displayedCapsuleHeight(fallback: card)
            chrome?.splitCapsuleHeight = displayed
            let extra = max(0, model.promptLineCount - 1)
            let nextOpacity: CGFloat = model.session.chips.isEmpty
                ? 1
                : HUDSplitChromeLayout.chipOpacity(
                    displayedCapsule: displayed,
                    promptBlock: HUDSplitChromeLayout.promptBlock(extraLines: extra)
                )
            if abs(model.splitChipOpacity - nextOpacity) > 0.001 {
                model.splitChipOpacity = nextOpacity
            }
        } else if panel.isAnimatingFrame {
            chrome?.cardHeight = max(card, panel.cardFrame.height - reveal)
        } else {
            chrome?.cardHeight = card
        }
        chrome?.frame = windowBounds
        glassContainer?.frame = windowBounds
        panel.contentView?.frame = windowBounds
        chrome?.needsLayout = true
        chrome?.layoutSubtreeIfNeeded()
        promptAnchor?.needsLayout = true
        promptAnchor?.layoutSubtreeIfNeeded()
        if frameMoved || panel.isAnimatingFrame {
            refreshActiveGlow()
        }
    }


    private func handleLipTap(_ action: HUDErrorLip.Action) {
        switch action {
        case .voice:
            model.openVoiceSettings()
        case .screen:
            model.openScreenSettings()
        case .accessibility:
            model.openAccessibilitySettings()
        case .none:
            break
        }
    }

    private func installMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                self?.clickOutside(event)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .leftMouseDown:
                MainActor.assumeIsolated {
                    self.clickOutside(event)
                }
                return event
            case .rightMouseDown:
                var consume = false
                var location = NSPoint.zero
                MainActor.assumeIsolated {
                    consume = event.window === self.panel
                        && self.panel.isVisible
                        && !self.panel.menuTracking
                    if consume {
                        location = event.locationInWindow
                    }
                }
                guard consume else { return event }
                DispatchQueue.main.async { [weak self] in
                    self?.popCardMenu(at: location)
                }
                return nil
            case .keyDown:
                var handled = false
                MainActor.assumeIsolated {
                    handled = self.panel.handleEscapeEvent(event) || self.handleCardShortcut(event)
                }
                return handled ? nil : event
            default:
                return event
            }
        }
        menuBegin = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.menuTracking = true }
        }
        menuEnd = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.menuTracking = false }
        }
    }

    private func popCardMenu(at locationInWindow: NSPoint) {
        guard panel.isVisible, !panel.menuTracking else { return }
        let debugOn = store.showsDebug()
        let proxy = CardMenuProxy(
            onSettings: { [weak self] in self?.openSettings() },
            onDebug: { [weak self] in self?.openDebug() }
        )
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in HUDCardMenu.items(debugEnabled: debugOn) {
            let row = NSMenuItem(
                title: HUDCardMenu.title(for: item),
                action: item == .settings
                    ? #selector(CardMenuProxy.openSettings)
                    : #selector(CardMenuProxy.openDebug),
                keyEquivalent: ""
            )
            row.target = proxy
            row.isEnabled = true
            menu.addItem(row)
        }
        guard let view = panel.contentView else { return }
        let point = view.convert(locationInWindow, from: nil)
        withExtendedLifetime(proxy) {
            menu.popUp(positioning: nil, at: point, in: view)
        }
    }

    private func handleCardShortcut(_ event: NSEvent) -> Bool {
        guard !event.isARepeat else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let shortcut = HUDShortcuts.action(
            keyCode: event.keyCode,
            control: flags.contains(.control),
            command: flags.contains(.command),
            option: flags.contains(.option),
            shift: flags.contains(.shift),
            panelIsKey: panel.isVisible && panel.isKeyWindow,
            menuTracking: panel.menuTracking,
            hasAttachedSheet: panel.attachedSheet != nil,
            isComposing: panel.isComposingInput,
            bindings: CardShortcutBindings.current()
        ) else {
            return false
        }
        switch shortcut {
        case .hide:
            return false
        case .send:
            model.submit()
        case .newline:
            model.insertLineBreak()
        case .cyclePreset:
            guard store.showsPresetControl else { return true }
            model.setPreset(model.session.preset == .agent ? .ask : .agent)
        case .cycleCapture:
            model.cycleCaptureShortcut()
        case .addContext:
            addContext()
        case .toggleIncognito:
            model.toggleHistoryExclusion()
        case .toggleDictation:
            model.toggleDictation()
        }
        return true
    }

    private func clickOutside(_ event: NSEvent) {
        guard panel.isVisible else { return }
        if model.voicePermissionPrompt { return }
        if store.keepHovering { return }
        if panel.menuTracking || menuWindowIsOpen || panel.attachedSheet != nil { return }
        if settingsWindow?.isVisible == true { return }
        if let window = event.window {
            if window === panel || window === settingsWindow || window === debugWindow || window === transcriptWindow {
                return
            }
            let name = String(describing: type(of: window))
            if name.contains("Menu") { return }
        }
        let point = screenPoint(of: event)
        if panel.frame.contains(point) {
            if store.usesNewUI, let chrome {
                let local = chrome.convert(panel.convertPoint(fromScreen: point), from: nil)
                if chrome.pointHitsSplitChrome(local) { return }
                userDismiss(clickOutside: true)
            }
            return
        }
        if let statusFrame = statusItemFrame, statusFrame.contains(point) { return }
        if let debug = debugWindow, debug.isVisible, debug.frame.contains(point) { return }
        if let transcript = transcriptWindow, transcript.isVisible, transcript.frame.contains(point) { return }
        userDismiss(clickOutside: true)
    }

    private func screenPoint(of event: NSEvent) -> NSPoint {
        guard let window = event.window else { return event.locationInWindow }
        return window.convertPoint(toScreen: event.locationInWindow)
    }

    var statusItemFrame: NSRect?

    private var menuWindowIsOpen: Bool {
        NSApp.windows.contains { window in
            guard window.isVisible, window !== panel else { return false }
            let name = String(describing: type(of: window))
            return name.contains("Menu")
        }
    }

    private func captureForSend() {
        captureTask?.cancel()
        let displayID = panel.screen.flatMap { screen -> CGDirectDisplayID? in
            screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        }
        let windowID = CGWindowID(panel.windowNumber)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let target = model.displayedCaptureTarget
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.captureTask = nil }
            do {
                let result = try await ScreenGrab.capture(
                    excluding: windowID,
                    displayID: displayID,
                    frontPID: frontPID,
                    target: target
                )
                guard !Task.isCancelled, self.model.isCapturingScreen else { return }
                let image = result.image
                let jpeg = await Task.detached(priority: .userInitiated) {
                    ScreenImage.jpeg(from: image)
                }.value
                guard !Task.isCancelled, self.model.isCapturingScreen else { return }
                guard !jpeg.isEmpty else {
                    self.model.reportScreenFailure(.failed)
                    return
                }
                self.model.beginSend(
                    jpeg: jpeg,
                    name: target.title,
                    highlightFrame: result.highlightFrame
                )
            } catch is CancellationError {
                return
            } catch let error as ScreenGrabError {
                guard !Task.isCancelled, self.model.isCapturingScreen else { return }
                self.model.reportScreenFailure(error)
            } catch {
                guard !Task.isCancelled, self.model.isCapturingScreen else { return }
                self.model.reportScreenFailure(.failed)
            }
        }
    }

    private func addContext() {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowedContentTypes = [
            .plainText, .utf8PlainText, .text, .json, .png, .jpeg, .gif, .webP, .heic
        ]
        picker.beginSheetModal(for: panel) { [weak self] response in
            guard let self, response == .OK else {
                self?.model.focusField()
                return
            }
            let urls = picker.urls
            self.ingest(urls)
            self.model.focusField()
        }
    }

    private func ingest(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let initialCount = model.session.chips.count
        Task { @MainActor [weak self] in
            let prepared: [Result<Chip, AttachmentError>] = await Task.detached(priority: .userInitiated) {
                var results: [Result<Chip, AttachmentError>] = []
                var count = initialCount
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                    guard let data = try? Data(contentsOf: url) else {
                        results.append(.failure(.unreadableImage))
                        continue
                    }
                    let outcome = AttachmentPolicy.prepare(
                        data: data,
                        filename: url.lastPathComponent,
                        existingCount: count
                    )
                    if case .success = outcome {
                        count += 1
                    }
                    results.append(outcome)
                }
                return results
            }.value
            guard let self else { return }
            for outcome in prepared {
                switch outcome {
                case .success(let chip):
                    self.model.addChip(chip)
                case .failure(let error):
                    self.model.reportAttachmentError(error)
                }
            }
        }
    }


    func applyDebugCommand(_ command: String) {
        let plan = DebugRouting.plan(command: command, snapshot: model.debugSnapshot())
        let preview = DebugPreviewStore.shared
        if let shimmer = plan.shimmer {
            preview.shimmerStyle = shimmer
        }
        switch plan.kind {
        case .openTranscript:
            openTranscript()
        case .flashHighlight:
            if !panel.isVisible {
                show()
            }
            flashHUDGlow()
        case .liveStream(let text, let finish):
            if !panel.isVisible {
                show()
            }
            model.simulateIncomingStream(text, finish: finish)
            syncFrame(animated: true)
        case .apply(let next):
            model.apply(next)
            hosting?.rootView = HUDView(
                model: model,
                store: store,
                region: store.usesNewUI ? .capsule : .plate
            )
            if !panel.isVisible {
                show()
            }
            syncDictationGlow()
            if next.wantsCardKey == true {
                panel.makeKey()
                DispatchQueue.main.async { [weak self] in
                    self?.model.focusField()
                }
            } else if next.wantsCardKey == false {
                debugWindow?.makeKey()
            }
        }
    }



    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        model.cardIsKey = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        (glass as? CardGlassView)?.containKeyFringe()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        model.cardIsKey = false
    }

    /// The card floats, so a normal window opens behind it. The auxiliary window you are using rises
    /// to the card's level, and ordering it front puts it over the card. It drops back when you leave it.
    func restack(_ window: NSWindow) {
        let level = AuxiliaryWindowLevel.level(
            appActive: NSApp.isActive,
            isKey: window.isKeyWindow,
            ownsFocus: window.attachedSheet != nil || !(window.childWindows ?? []).isEmpty,
            cardLevel: panel.level
        )
        guard window.level != level else { return }
        window.level = level
        if level != .normal {
            window.orderFront(nil)
        }
    }

    func restackAuxiliaryWindows() {
        for window in [settingsWindow, debugWindow, transcriptWindow].compactMap({ $0 }) where window.isVisible {
            restack(window)
        }
    }

}

