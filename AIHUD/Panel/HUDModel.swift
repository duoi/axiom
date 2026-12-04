import AppKit
import AVFoundation
import CoreGraphics
import Observation
import Speech

@MainActor
@Observable
final class HUDModel {
    var session = Session() {
        didSet { syncDerivedPillState() }
    }
    var stickToBottom = true
    weak var promptEditor: (any PromptEditing)?

    /// Narrow pill-facing flags updated only on value change so streamed tokens do not invalidate pill hosts.
    private(set) var pillPreset: Preset = .ask
    private(set) var pillCanPressSend = false
    private(set) var pillShowsStop = false
    private(set) var pillShowsComposingOrb = false

    @ObservationIgnored private var replyMarkdownCache = ReplyMarkdown.IncrementalCache()
    @ObservationIgnored private var cachedReplyText: String = ""
    @ObservationIgnored private var cachedStyledReply = AttributedString()
    @ObservationIgnored private var cachedReplyLines = 0
    @ObservationIgnored private var pendingTokens = ""
    @ObservationIgnored private var tokenFlushScheduled = false

    var styledDisplayAnswer: AttributedString {
        ensureReplyCache(for: session.displayAnswer)
        return cachedStyledReply
    }

    var wrappedDisplayAnswerLines: Int {
        ensureReplyCache(for: session.displayAnswer)
        return cachedReplyLines
    }

    private func ensureReplyCache(for text: String) {
        guard text != cachedReplyText else { return }
        let appended = !cachedReplyText.isEmpty && text.hasPrefix(cachedReplyText)
        let alreadyOverCap = appended && cachedReplyLines > HUDLayout.replyMaxLines
        cachedReplyText = text
        if text.isEmpty {
            replyMarkdownCache.reset()
            cachedStyledReply = AttributedString()
            cachedReplyLines = 0
            return
        }
        let markdown = replyMarkdownCache.attributed(text)
        let measured = HUDLayout.measuredReply(text, markdown: markdown, knownOverCap: alreadyOverCap)
        cachedStyledReply = measured.styled
        cachedReplyLines = measured.lines
    }

    private func clearReplyCache() {
        replyMarkdownCache.reset()
        cachedReplyText = ""
        cachedStyledReply = AttributedString()
        cachedReplyLines = 0
        pendingTokens = ""
        tokenFlushScheduled = false
    }

    private func enqueueStreamToken(_ token: String) {
        pendingTokens += token
        if session.displayAnswer.isEmpty {
            flushPendingTokens()
            return
        }
        guard !tokenFlushScheduled else { return }
        tokenFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
            MainActor.assumeIsolated {
                self?.flushPendingTokens()
            }
        }
    }

    private func flushPendingTokens() {
        tokenFlushScheduled = false
        guard !pendingTokens.isEmpty else { return }
        let chunk = pendingTokens
        pendingTokens = ""
        applySession { $0.receiveToken(chunk) }
        onLayout()
    }

    private func syncDerivedPillState() {
        let nextPreset = session.preset
        if pillPreset != nextPreset { pillPreset = nextPreset }
        let nextStop = session.showsStop
        if pillShowsStop != nextStop { pillShowsStop = nextStop }
        let nextCanPress = session.canSend || captureArmed || nextStop
        if pillCanPressSend != nextCanPress { pillCanPressSend = nextCanPress }
        let nextOrb = ReplyWaitingChrome.showsComposingOrb(
            phase: session.phase,
            answer: session.displayAnswer
        )
        if pillShowsComposingOrb != nextOrb { pillShowsComposingOrb = nextOrb }
    }

    let store: EndpointStore
    var onOpenSettings: () -> Void = {}
    var onAddContext: () -> Void = {}
    var onCaptureScreen: () -> Void = {}
    var onCancelCapture: () -> Void = {}
    var onLayout: () -> Void = {}
    var historyExpanded = false
    var historyExcluded = false
    var splitChipOpacity: CGFloat = 1
    private enum RequestActivity {
        case streaming
        case awaitingApproval(question: String, continuation: CheckedContinuation<Bool, Never>)
        case runningTool(status: String)
    }

    private struct ActiveRequest {
        var task: Task<Void, Never>
        var activity: RequestActivity = .streaming
        var restoreArmedCapture: Bool
    }

    private enum RequestState {
        case idle
        case capturingScreen
        case active(ActiveRequest)
    }

    var isCapturingScreen: Bool {
        if case .capturingScreen = requestState { return true }
        return false
    }

    var screenNotice: String? {
        didSet {
            if screenNotice != oldValue {
                onLayout()
            }
        }
    }
    var captureArmState: CaptureArmState = .disarmed {
        didSet { syncDerivedPillState() }
    }
    var captureArmed: Bool {
        get { captureArmState.isArmed }
        set { captureArmState = newValue ? .armed(switchedTarget: false) : .disarmed }
    }
    var cardIsKey = true
    var dictating = false
    /// One status line while an experimental tool runs. Nil leaves the card unchanged.
    var toolLine: String? {
        guard case .active(let request) = requestState else { return nil }
        switch request.activity {
        case .streaming:
            return nil
        case .awaitingApproval(let question, _):
            return question
        case .runningTool(let status):
            return status
        }
    }
    var voiceStatus: String? {
        didSet {
            if voiceStatus != oldValue {
                onLayout()
            }
        }
    }
    var lipDismissed = false
    var voicePermissionPrompt = false
    var onToggleDictation: () -> Void = {}
    var onSetWake: (Bool) -> Void = { _ in }
    var onSendBegan: () -> Void = {}
    var debugDriven = false
    var promptLineCount = 1
    var logoOverride: ProviderLogoKind?
    var captureTargetOverride: CaptureTarget?
    var multilineOverride: Bool?

    var lipMessage: HUDErrorLip.Message? {
        HUDErrorLip.message(
            phase: session.phase,
            blockingMessage: store.blockingMessage,
            screenNotice: screenNotice,
            voiceStatus: voiceStatus,
            dismissed: lipDismissed
        )
    }

    var displayedCaptureTarget: CaptureTarget {
        captureTargetOverride ?? store.captureTarget
    }

    var displayedMultiline: Bool {
        multilineOverride ?? store.usesMultilinePrompt
    }

    private var requestState: RequestState = .idle
    @ObservationIgnored private var sharedChatSession: (session: URLSession, guardDelegate: RedirectGuard, timeout: TimeInterval)?

    private func chatSession() -> URLSession {
        let timeout = ChatTimeoutSettings.clamp(store.requestTimeoutSeconds)
        if let existing = sharedChatSession, existing.timeout == timeout {
            return existing.session
        }
        sharedChatSession?.session.finishTasksAndInvalidate()
        let (session, guardDelegate) = ChatClient.makeSession(requestTimeout: timeout)
        sharedChatSession = (session, guardDelegate, timeout)
        return session
    }

    init(store: EndpointStore) {
        self.store = store
        session.preset = store.startingPreset
        syncDerivedPillState()
    }

    func simulateIncomingStream(_ text: String, finish: Bool = true) {
        cancelForQuit()
        debugDriven = true
        lipDismissed = false
        historyExpanded = false
        stickToBottom = true
        session = DebugRouting.apply("waiting", to: Session())
        pushDraftToField("")
        onLayout()
        for chunk in DebugRouting.streamChunks(text) {
            var streaming = session
            streaming.receiveToken(chunk)
            session = streaming
            onLayout()
        }
        guard finish else { return }
        var done = session
        done.finish()
        session = done
        persistHistoryIfNeeded()
        onLayout()
    }

    func debugSnapshot() -> DebugSnapshot {
        DebugSnapshot(
            session: session,
            captureArmed: captureArmed,
            dictating: dictating,
            voiceStatus: voiceStatus,
            screenNotice: screenNotice,
            logoOverride: logoOverride,
            captureTargetOverride: captureTargetOverride,
            multilineOverride: multilineOverride,
            historyExpanded: historyExpanded
        )
    }

    func apply(_ snapshot: DebugSnapshot) {
        debugDriven = true
        cancelForQuit()
        lipDismissed = false
        session = snapshot.session
        captureArmed = snapshot.captureArmed
        dictating = snapshot.dictating
        voiceStatus = snapshot.voiceStatus
        screenNotice = snapshot.screenNotice
        logoOverride = snapshot.logoOverride
        captureTargetOverride = snapshot.captureTargetOverride
        multilineOverride = snapshot.multilineOverride
        historyExpanded = snapshot.historyExpanded
        pushDraftToField(session.draft)
        onLayout()
    }

    func applyDebugLogoAsChat() {
        guard let logo = logoOverride else { return }
        let current = ChatModelSelection(
            chatID: store.defaultEndpointID,
            chatModelID: store.chatModelID,
            visionID: store.visionEndpointID,
            visionModelID: store.visionModelID
        )
        guard let pick = DebugChatApply.readyPick(
            logo: logo,
            endpoints: store.endpoints,
            current: current,
            secret: { store.apiKey(for: $0) },
            onDeviceReady: OnDeviceChat.availability == .available
        ), let providerID = pick.chatID else {
            return
        }
        store.selectChat(
            providerID: providerID,
            modelID: pick.chatModelID
        )
        onLayout()
    }

    func setDraft(_ text: String) {
        guard PromptInFlightPolicy.isEditable(phase: session.phase) else { return }
        session.draft = text
        pushDraftToField(text)
        if displayedMultiline {
            onLayout()
        }
    }

    #if DEBUG
    /// Types `text` into the field a few characters at a time, then sends it as Return would.
    func typeDemoPrompt(_ text: String) async {
        var typed = ""
        for character in text {
            typed.append(character)
            setDraft(typed)
            try? await Task.sleep(for: .milliseconds(45))
        }
        try? await Task.sleep(for: .milliseconds(350))
        submit()
    }
    #endif

    func pushDraftToField(_ text: String) {
        promptEditor?.applyPrompt(text)
    }

    func setPreset(_ preset: Preset) {
        let showsControl = store.showsPresetControl
        session.preset = showsControl ? preset : .ask
    }

    func applyModelPreset() {
        setPreset(
            store.startingPreset
        )
    }

    func removeChip(_ id: UUID) {
        session.chips.removeAll { $0.id == id }
        onLayout()
    }

    func addChip(_ chip: Chip) {
        session.chips.append(chip)
        if case .failed = session.phase {
            session.phase = .composing
        }
        onLayout()
    }

    func reportAttachmentError(_ error: AttachmentError) {
        let message: String
        switch error {
        case .tooMany: message = String(localized: "You can attach up to \(AttachmentPolicy.maxFiles) files.")
        case .tooLarge: message = String(localized: "That file is larger than 4 MB.")
        case .binary: message = String(localized: "That file is not text.")
        case .unsupported: message = String(localized: "That file type is not supported.")
        case .unreadableImage: message = String(localized: "That image could not be read.")
        }
        switch session.phase {
        case .composing, .failed:
            lipDismissed = false
            session.phase = .failed(message)
        case .waiting, .streaming, .finished:
            break
        }
        onLayout()
    }

    func submitOrStop() {
        if session.showsStop {
            stop()
        } else {
            submit()
        }
    }

    func insertLineBreak() {
        guard displayedMultiline else { return }
        promptEditor?.insertLineBreak()
    }

    func submit() {
        guard !session.showsStop, !isCapturingScreen else { return }
        if captureArmed {
            requestState = .capturingScreen
            onCaptureScreen()
            return
        }
        beginSend(jpeg: nil, name: "")
    }

    func beginSend(jpeg: Data?, name: String, highlightFrame: CGRect? = nil) {
        if case .capturingScreen = requestState {
            requestState = .idle
        }
        let hasImage = jpeg != nil || session.chips.contains { chip in
            if case .jpeg = chip.payload { return true }
            return false
        }
        let endpointID = store.sendEndpoint(hasImage: hasImage)?.id
        let toolsEnabled = agentToolsEnabled(hasImage: hasImage)
        let prompt = SystemPrompt.composed(
            override: store.sendEndpoint(hasImage: hasImage)?.systemPrompt ?? "",
            global: store.defaultSystemPrompt,
            preset: session.preset,
            now: Date(),
            toolsEnabled: toolsEnabled
        )
        let outcome = session.send(attachedJPEG: jpeg, attachmentName: name, systemPrompt: prompt)
        guard case .request(let messages) = outcome else {
            onLayout()
            return
        }
        if CaptureHighlight.shouldFlashOnSend(hasJPEG: jpeg != nil) {
            CaptureHighlight.flash(
                frame: highlightFrame,
                cornerRadius: IntelligenceGlowPolicy.cornerRadius(isHUD: false),
                context: .capture,
                space: .captureQuartz
            )
        }
        switch store.route(for: messages) {
        case .blocked(let message):
            lipDismissed = false
            session.fail(message)
            onLayout()
        case .cloud(let target):
            switch target {
            case .blocked(let message):
                lipDismissed = false
                session.fail(message)
                onLayout()
            case .ready(let url, let model, let key, let kind):
                let wasCaptureArmed = captureArmed
                captureArmState = .disarmed
                stickToBottom = true
                onSendBegan()
                if toolsEnabled {
                    startAgentLoop(
                        url: url,
                        model: model,
                        apiKey: key,
                        endpointID: endpointID,
                        kind: kind,
                        messages: messages,
                        restoreArmedCapture: wasCaptureArmed
                    )
                } else {
                    startStream(
                        url: url,
                        model: model,
                        apiKey: key,
                        endpointID: endpointID,
                        kind: kind,
                        messages: messages,
                        restoreArmedCapture: wasCaptureArmed
                    )
                }
                onLayout()
                focusField()
            }
        case .onDevice:
            let wasCaptureArmed = captureArmed
            captureArmState = .disarmed
            stickToBottom = true
            onSendBegan()
            startOnDeviceStream(messages: messages, restoreArmedCapture: wasCaptureArmed)
            onLayout()
            focusField()
        }
    }

    func stop() {
        flushPendingTokens()
        let shouldRestoreCapture: Bool = if case .active(let request) = requestState {
            request.restoreArmedCapture
        } else {
            false
        }
        endActiveRequest(cancelTask: true)
        applySession { $0.stop() }
        if session.phase == .finished {
            persistHistoryIfNeeded()
        } else if session.phase == .composing, shouldRestoreCapture {
            // Nothing came back, so the prompt goes back to the composer. Its screenshot goes with it.
            captureArmState = .armed(switchedTarget: false)
        }
        onLayout()
    }

    func cancelForQuit() {
        endActiveRequest(cancelTask: true)
        sharedChatSession?.session.finishTasksAndInvalidate()
        sharedChatSession = nil
    }

    @discardableResult
    func dismiss(clickOutside: Bool) -> Bool {
        flushPendingTokens()
        let snapshot = session
        let excluded = historyExcluded
        let hide = session.dismiss(clickOutside: clickOutside)
        if hide {
            endActiveRequest(cancelTask: true)
            store.historyStore.record(
                session: snapshot,
                excludeFromHistory: excluded,
                historyEnabled: store.savesHistory,
                saveScreenshots: store.savesHistoryScreenshots
            )
            historyExpanded = false
            historyExcluded = false
            screenNotice = nil
            voiceStatus = nil
            lipDismissed = false
            captureArmState = .disarmed
            dictating = false
            clearReplyCache()
        }
        onLayout()
        return hide
    }

    func persistHistoryIfNeeded() {
        store.historyStore.record(
            session: session,
            excludeFromHistory: historyExcluded,
            historyEnabled: store.savesHistory,
            saveScreenshots: store.savesHistoryScreenshots
        )
    }

    func toggleHistoryExclusion() {
        historyExcluded.toggle()
        onLayout()
    }

    func dismissLip() {
        var state = HUDErrorLip.State(
            phase: session.phase,
            errorMessage: session.errorMessage,
            screenNotice: screenNotice,
            voiceStatus: voiceStatus,
            dismissed: lipDismissed
        )
        HUDErrorLip.dismiss(&state, blockingMessage: store.blockingMessage)
        lipDismissed = state.dismissed
        session.phase = state.phase
        screenNotice = state.screenNotice
        voiceStatus = state.voiceStatus
        onLayout()
    }

    func openSettings() {
        onOpenSettings()
    }

    func selectChat(providerID: UUID, modelID: String) {
        let pick = HUDModelMenu.picking(
            providerID: providerID,
            modelID: modelID,
            in: ChatModelSelection(
                chatID: store.defaultEndpointID,
                chatModelID: store.chatModelID,
                visionID: store.visionEndpointID,
                visionModelID: store.visionModelID
            ),
            secret: store.apiKey(for: providerID)
        )
        store.selectChat(
            providerID: pick.selection.chatID ?? providerID,
            modelID: pick.selection.chatModelID
        )
        applyModelPreset()
        onLayout()
    }

    func addContext() {
        onAddContext()
    }

    func toggleCapture() {
        captureArmState = captureArmState.isArmed ? .disarmed : .armed(switchedTarget: false)
        screenNotice = nil
        onLayout()
    }

    func cycleCaptureShortcut() {
        let next = HUDCaptureCycle.advance(
            state: captureArmState,
            target: displayedCaptureTarget
        )
        captureArmState = next.state
        if next.target != displayedCaptureTarget {
            setCaptureTarget(next.target)
        }
        screenNotice = nil
        onLayout()
    }

    func toggleDictation() {
        onToggleDictation()
        onLayout()
    }

    func setCaptureTarget(_ target: CaptureTarget) {
        store.captureTarget = target
    }

    func openScreenSettings() {
        guard let url = PrivacyPromptURL.screenRecording else { return }
        NSWorkspace.shared.open(url)
    }

    func openAccessibilitySettings() {
        guard let url = PrivacyPromptURL.accessibility else { return }
        NSWorkspace.shared.open(url)
    }

    func openVoiceSettings() {
        guard let status = voiceStatus,
              let url = VoiceStatusCopy.systemSettingsURL(for: status)
        else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Settings General: force the mic/speech system prompts or open Privacy panes.
    func promptVoicePrivacyFromSettings() {
        Task { @MainActor in
            let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            switch VoicePermission.settingsDecision(for: micStatus) {
            case .request:
                _ = await VoicePermission.requestMicrophone()
            case .openSettings:
                if let url = PrivacyPromptURL.microphone {
                    NSWorkspace.shared.open(url)
                }
            case .none, .requestAndOpenSettings:
                break
            }

            let speechStatus = SFSpeechRecognizer.authorizationStatus()
            switch VoicePermission.settingsDecision(forSpeech: speechStatus) {
            case .request:
                _ = await VoicePermission.requestSpeech()
            case .openSettings:
                if let url = PrivacyPromptURL.speechRecognition {
                    NSWorkspace.shared.open(url)
                }
            case .none, .requestAndOpenSettings:
                break
            }

            voiceStatus = VoicePermission.deniedSentence()
        }
    }

    /// Settings General: force Screen Recording prompt and/or open its Privacy pane.
    func promptScreenPrivacyFromSettings() {
        switch ScreenGrab.settingsDecision(preflightGranted: CGPreflightScreenCaptureAccess()) {
        case .none:
            return
        case .request, .openSettings, .requestAndOpenSettings:
            _ = ScreenGrab.requestAccessFromSettings()
            openScreenSettings()
        }
    }

    /// Settings General: prompt Accessibility once when not trusted; open the pane as a fallback.
    func promptAccessibilityPrivacyFromSettings() {
        switch AccessibilityPermission.settingsDecision(trusted: AccessibilityPermission.isTrusted) {
        case .none:
            return
        case .request, .openSettings, .requestAndOpenSettings:
            let trusted = AccessibilityPermission.promptFromSettingsIfNeeded()
            if !trusted {
                openAccessibilitySettings()
            }
        }
    }

    func toggleHistory() {
        historyExpanded.toggle()
        onLayout()
    }

    func reportScreenFailure(_ error: ScreenGrabError) {
        if case .capturingScreen = requestState {
            requestState = .idle
        }
        screenNotice = SendFailureCopy.message(for: error)
        onLayout()
    }

    func focusField() {
        guard let promptEditor else { return }
        let view = promptEditor.promptFocusView
        view.window?.makeFirstResponder(view)
    }

    private func startOnDeviceStream(messages: [OutboundMessage], restoreArmedCapture: Bool) {
        consume(
            restoreArmedCapture: restoreArmedCapture,
            ignoreCancelledURLError: false,
            failureText: { _ in
                String(localized: "The on-device model failed.")
            }
        ) {
            OnDeviceChat.stream(messages: messages)
        }
    }

    private func startStream(
        url: URL,
        model: String,
        apiKey: String,
        endpointID: UUID?,
        kind: CloudSendKind,
        messages: [OutboundMessage],
        restoreArmedCapture: Bool
    ) {
        let session = chatSession()
        let effort = store.reasoningEffort
        let request = ChatRequest(
            url: url,
            model: model,
            apiKey: apiKey,
            messages: messages,
            reasoningEffort: effort
        )
        consume(
            restoreArmedCapture: restoreArmedCapture,
            ignoreCancelledURLError: true,
            failureText: { error in
                SendFailureCopy.message(for: error)
            }
        ) { [weak self] in
            switch kind {
            case .openaiCompletions:
                return ChatClient(session: session).stream(request)
            case .anthropicMessages:
                return AnthropicClient(session: session).stream(request)
            case .chatgptResponses:
                let credential = try await ChatGPTAuth.freshCredential(apiKey)
                let secret = ChatGPTAuth.serialize(credential)
                if let id = endpointID, secret != apiKey {
                    self?.store.replaceChatSecret(secret, id: id)
                }
                return ChatGPTClient(session: session).stream(
                    ChatRequest(
                        url: url,
                        model: model,
                        apiKey: secret,
                        messages: messages,
                        reasoningEffort: effort
                    )
                )
            }
        }
    }

    private func consume(
        restoreArmedCapture: Bool,
        ignoreCancelledURLError: Bool,
        failureText: @escaping (Error) -> String,
        makeEvents: @escaping () async throws -> AsyncThrowingStream<ChatStreamEvent, Error>
    ) {
        endActiveRequest(cancelTask: true)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let events = try await makeEvents()
                for try await event in events {
                    if Task.isCancelled { return }
                    switch event {
                    case .token(let token):
                        self.enqueueStreamToken(token)
                    case .toolCalls:
                        self.flushPendingTokens()
                    case .done:
                        self.flushPendingTokens()
                        self.endActiveRequest(cancelTask: false)
                        self.applySession { $0.finish() }
                        self.persistHistoryIfNeeded()
                        self.onLayout()
                        return
                    case .failure(let message):
                        self.flushPendingTokens()
                        self.endActiveRequest(cancelTask: false)
                        self.lipDismissed = false
                        self.applySession { $0.fail(message) }
                        self.onLayout()
                        return
                    }
                }
                self.flushPendingTokens()
                self.endActiveRequest(cancelTask: false)
                self.commitStreamIfNeeded()
            } catch is CancellationError {
                return
            } catch let error as URLError where ignoreCancelledURLError && error.code == .cancelled {
                return
            } catch {
                self.endActiveRequest(cancelTask: false)
                self.lipDismissed = false
                self.applySession { $0.fail(failureText(error)) }
                self.onLayout()
            }
        }
        requestState = .active(ActiveRequest(
            task: task,
            activity: .streaming,
            restoreArmedCapture: restoreArmedCapture
        ))
    }

    private func applySession(_ mutate: (inout Session) -> Void) {
        var next = session
        mutate(&next)
        session = next
    }

    /// If the stream ends without an explicit `.done` after tokens arrived, commit the live reply.
    private func commitStreamIfNeeded() {
        guard session.showsStop, !session.displayAnswer.isEmpty else { return }
        applySession { $0.finish() }
        persistHistoryIfNeeded()
        onLayout()
    }

    var hasPendingOpen: Bool {
        if case .active(let request) = requestState, case .awaitingApproval = request.activity {
            return true
        }
        return false
    }

    func allowPendingOpen() {
        resolveOpen(true)
    }

    func denyPendingOpen() {
        resolveOpen(false)
    }

    private func agentToolsEnabled(hasImage: Bool) -> Bool {
        let agentMode = store.sendEndpoint(hasImage: hasImage)?.prefersAgent == true
        guard AgentModePolicy.toolsEnabled(
            experimental: store.experimentalAgent,
            preset: session.preset,
            prefersAgent: agentMode
        ) else { return false }
        let preview = OutboundMessage(
            role: "user",
            text: "x",
            imageJPEGs: hasImage ? [Data([0xFF])] : []
        )
        guard case .cloud(let target) = store.route(for: [preview]) else { return false }
        if case .ready = target { return true }
        return false
    }

    private func startAgentLoop(
        url: URL,
        model: String,
        apiKey: String,
        endpointID: UUID?,
        kind: CloudSendKind,
        messages initial: [OutboundMessage],
        restoreArmedCapture: Bool
    ) {
        endActiveRequest(cancelTask: true)
        let task = Task { [weak self] in
            guard let self else { return }
            var messages = initial
            // ChatGPT refresh tokens are single use, so each step must start from the last refreshed secret.
            var apiKey = apiKey
            do {
                _ = try await AgentLoop.run(
                    sample: { _ in
                        try Task.checkCancellation()
                        self.setRequestActivity(.streaming)
                        let events = try await self.cloudEvents(
                            url: url,
                            model: model,
                            apiKey: &apiKey,
                            endpointID: endpointID,
                            kind: kind,
                            messages: messages,
                            tools: AgentTools.definitions
                        )
                        let sample = try await self.collectSample(events)
                        return AgentLoop.Turn(text: sample.text, calls: sample.calls, truncated: sample.truncated)
                    },
                    execute: { call in
                        try Task.checkCancellation()
                        return try await self.executeTool(call)
                    },
                    record: { turn, results in
                        messages.append(contentsOf: self.toolExchange(text: turn.text, calls: turn.calls, results: results))
                    }
                )
                self.finishAgentTurn()
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch let error as AgentSampleFailure {
                self.endActiveRequest(cancelTask: false)
                self.lipDismissed = false
                self.applySession { $0.fail(error.message) }
                self.onLayout()
            } catch {
                self.endActiveRequest(cancelTask: false)
                self.lipDismissed = false
                self.applySession { $0.fail(SendFailureCopy.message(for: error)) }
                self.onLayout()
            }
        }
        requestState = .active(ActiveRequest(
            task: task,
            activity: .streaming,
            restoreArmedCapture: restoreArmedCapture
        ))
    }

    private func finishAgentTurn() {
        endActiveRequest(cancelTask: false)
        applySession { $0.finish() }
        persistHistoryIfNeeded()
        onLayout()
    }

    private func setRequestActivity(_ activity: RequestActivity) {
        guard case .active(var request) = requestState else { return }
        if case .awaitingApproval(_, let continuation) = request.activity {
            request.activity = activity
            requestState = .active(request)
            continuation.resume(returning: false)
            return
        }
        request.activity = activity
        requestState = .active(request)
    }

    private func endActiveRequest(cancelTask: Bool) {
        switch requestState {
        case .idle:
            return
        case .capturingScreen:
            requestState = .idle
            onCancelCapture()
        case .active(let request):
            requestState = .idle
            if case .awaitingApproval(_, let continuation) = request.activity {
                continuation.resume(returning: false)
            }
            if cancelTask {
                request.task.cancel()
            }
        }
    }

    private func cloudEvents(
        url: URL,
        model: String,
        apiKey: inout String,
        endpointID: UUID?,
        kind: CloudSendKind,
        messages: [OutboundMessage],
        tools: [AgentToolDefinition]
    ) async throws -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let session = chatSession()
        let effort = store.reasoningEffort
        let request = ChatRequest(
            url: url,
            model: model,
            apiKey: apiKey,
            messages: messages,
            reasoningEffort: effort,
            tools: tools
        )
        switch kind {
        case .openaiCompletions:
            return ChatClient(session: session).stream(request)
        case .anthropicMessages:
            return AnthropicClient(session: session).stream(request)
        case .chatgptResponses:
            let credential = try await ChatGPTAuth.freshCredential(apiKey)
            let secret = ChatGPTAuth.serialize(credential)
            if let id = endpointID, secret != apiKey {
                store.replaceChatSecret(secret, id: id)
            }
            apiKey = secret
            return ChatGPTClient(session: session).stream(
                ChatRequest(
                    url: url,
                    model: model,
                    apiKey: secret,
                    messages: messages,
                    reasoningEffort: effort,
                    tools: tools
                )
            )
        }
    }

    private func collectSample(
        _ events: AsyncThrowingStream<ChatStreamEvent, Error>
    ) async throws -> AssembledTools {
        var text = ""
        var calls: [ToolCall] = []
        var truncated = false
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .token(let token):
                text += token
                setRequestActivity(.streaming)
                enqueueStreamToken(token)
            case .toolCalls(let found, let cut):
                flushPendingTokens()
                calls = found
                truncated = cut
            case .done:
                flushPendingTokens()
                return AssembledTools(text: text, calls: calls, truncated: truncated)
            case .failure(let message):
                flushPendingTokens()
                throw AgentSampleFailure(message: message)
            }
        }
        flushPendingTokens()
        return AssembledTools(text: text, calls: calls, truncated: truncated)
    }

    private func toolExchange(text: String, calls: [ToolCall], results: [ToolResult]) -> [OutboundMessage] {
        var messages = [
            OutboundMessage(role: "assistant", text: text, imageJPEGs: [], toolCalls: calls)
        ]
        for result in results {
            messages.append(
                OutboundMessage(
                    role: "tool",
                    text: result.text,
                    imageJPEGs: [],
                    toolCallID: result.toolCallID,
                    toolIsError: result.isError
                )
            )
        }
        return messages
    }

    private func executeTool(_ call: ToolCall) async throws -> ToolResult {
        guard AgentTools.definitions.contains(where: { $0.name == call.name }) else {
            return AgentTools.unknownResult(call)
        }
        if AgentTools.isFolderSearch(call.name) {
            return try await searchFolder(call)
        }
        guard let url = FetchURLPolicy.url(from: call.arguments) else {
            return ToolResult(
                toolCallID: call.id,
                name: call.name,
                text: String(localized: "The tool arguments need a url string."),
                isError: true
            )
        }
        let opens = call.name == AgentTools.openName
        let permitted = opens
            ? FetchURLPolicy.allowsOpen(url)
            : FetchURLPolicy.allows(url, allowedCleartextHosts: store.allowedCleartextHosts)
        guard permitted else {
            return ToolResult(
                toolCallID: call.id,
                name: call.name,
                text: opens
                    ? String(localized: "That URL cannot be opened.")
                    : String(localized: "That URL is not allowed."),
                isError: true
            )
        }
        // A fetched page or a file can tell the model to send folder text to any URL, often hidden in the
        // query string. Show the whole URL and ask.
        if AgentTools.needsApproval(call.name) {
            let shown = FetchURLPolicy.shown(url)
            let question = opens ? String(localized: "Open \(shown)?") : String(localized: "Fetch \(shown)?")
            guard try await approve(question) else {
                return ToolResult(
                    toolCallID: call.id,
                    name: call.name,
                    text: opens
                        ? String(localized: "The user declined to open that link.")
                        : String(localized: "The user declined to fetch that URL."),
                    isError: true
                )
            }
        }
        if opens {
            NSWorkspace.shared.open(url)
            return ToolResult(
                toolCallID: call.id,
                name: call.name,
                text: String(localized: "Opened \(url.absoluteString)."),
                isError: false
            )
        }
        let host = url.host ?? url.absoluteString
        setRequestActivity(.runningTool(status: String(localized: "Fetching \(host)")))
        onLayout()
        let session = chatSession()
        do {
            let loaded = try await FetchURLTool.load(url: url, session: session)
            setRequestActivity(.streaming)
            onLayout()
            switch loaded {
            case .text(let text):
                return ToolResult(toolCallID: call.id, name: call.name, text: text, isError: false)
            case .failed(let message):
                return ToolResult(toolCallID: call.id, name: call.name, text: message, isError: true)
            }
        } catch is CancellationError {
            setRequestActivity(.streaming)
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            setRequestActivity(.streaming)
            throw CancellationError()
        } catch {
            setRequestActivity(.streaming)
            onLayout()
            return ToolResult(toolCallID: call.id, name: call.name, text: String(localized: "The fetch failed."), isError: true)
        }
    }

    private func searchFolder(_ call: ToolCall) async throws -> ToolResult {
        let arguments = AgentTools.stringObject(from: call.arguments)
        setRequestActivity(.runningTool(status: AgentTools.folderStatus(name: call.name, arguments: arguments)))
        onLayout()
        let root = FolderGrant.url(from: .standard)
        let started = root?.startAccessingSecurityScopedResource() ?? false
        if let root, !started, !FileManager.default.isReadableFile(atPath: root.path) {
            setRequestActivity(.streaming)
            onLayout()
            return ToolResult(
                toolCallID: call.id,
                name: call.name,
                text: String(localized: "The selected folder cannot be read. Choose it again in Settings, Experimental."),
                isError: true
            )
        }
        defer {
            if started, let root {
                root.stopAccessingSecurityScopedResource()
            }
        }
        let hit = await Task.detached {
            FolderSearch.run(root: root, name: call.name, arguments: arguments)
        }.value
        try Task.checkCancellation()
        setRequestActivity(.streaming)
        onLayout()
        return ToolResult(toolCallID: call.id, name: call.name, text: hit.text, isError: hit.isError)
    }

    /// Shows `question` on the card and waits for Allow or Deny.
    private func approve(_ question: String) async throws -> Bool {
        let allowed = await withCheckedContinuation { continuation in
            if case .active(var request) = requestState {
                request.activity = .awaitingApproval(question: question, continuation: continuation)
                requestState = .active(request)
                onLayout()
            } else {
                continuation.resume(returning: false)
            }
        }
        try Task.checkCancellation()
        setRequestActivity(.streaming)
        onLayout()
        return allowed
    }

    private func resolveOpen(_ allowed: Bool) {
        guard case .active(var request) = requestState,
              case .awaitingApproval(_, let continuation) = request.activity
        else {
            return
        }
        request.activity = .streaming
        requestState = .active(request)
        continuation.resume(returning: allowed)
    }
}

private struct AgentSampleFailure: Error {
    var message: String
}
