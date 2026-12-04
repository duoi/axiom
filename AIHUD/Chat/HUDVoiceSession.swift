import AppKit

enum VoiceSessionState {
    struct Dictation {
        var base: String
        var silentSince: Date?
        var openedFromWakeAt: Date?
        var lastWake: Date?
    }

    case off
    case requestingPermission
    case wakeListening(lastWake: Date?)
    case dictating(Dictation)

    var isDictating: Bool {
        if case .dictating = self { return true }
        return false
    }

    var isRequestingPermission: Bool {
        if case .requestingPermission = self { return true }
        return false
    }

    var lastWake: Date? {
        switch self {
        case .off, .requestingPermission:
            return nil
        case .wakeListening(let lastWake):
            return lastWake
        case .dictating(let dictation):
            return dictation.lastWake
        }
    }
}

extension HUDController {
    func startVoiceTask(_ body: @escaping @MainActor (HUDController) async -> Void) {
        voiceTask?.cancel()
        voiceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await body(self)
        }
    }

    func transitionVoice(to next: VoiceSessionState) {
        let wasDictating = model.dictating
        voiceState = next
        model.voicePermissionPrompt = next.isRequestingPermission
        model.dictating = next.isDictating
        if next.isDictating {
            startVoicePolling()
        } else {
            stopVoicePolling()
        }
        if wasDictating != next.isDictating {
            model.onLayout()
            syncDictationGlow()
        }
    }

    func setWake(_ on: Bool) {
        if on {
            startVoiceTask { await $0.startWakeCapture(prompt: true) }
            return
        }
        voiceTask?.cancel()
        voiceTask = nil
        store.wakeOnAxiom = false
        if !voiceState.isDictating {
            transitionVoice(to: .off)
            stopCapture()
        }
    }

    func toggleDictation() {
        guard PromptInFlightPolicy.isEditable(phase: model.session.phase) else { return }
        if store.wakeOnAxiom {
            if let denied = VoicePermission.deniedSentence() {
                model.voiceStatus = denied
                return
            }
            if capture == nil {
                startVoiceTask { await $0.startWakeCapture(prompt: false) }
            }
            if case .dictating(let dictation) = voiceState {
                transitionVoice(to: .wakeListening(lastWake: dictation.lastWake))
            } else {
                transitionVoice(to: .dictating(.init(
                    base: model.session.draft,
                    silentSince: nil,
                    openedFromWakeAt: nil,
                    lastWake: voiceState.lastWake
                )))
            }
            return
        }
        if voiceState.isDictating {
            voiceTask?.cancel()
            voiceTask = nil
            transitionVoice(to: .off)
            stopCapture()
            return
        }
        if let denied = VoicePermission.deniedSentence() {
            model.voiceStatus = denied
            return
        }
        startVoiceTask { await $0.startDictationCapture() }
    }

    func startWakeCapture(prompt: Bool) async {
        guard !Task.isCancelled, !model.debugDriven else { return }
        if prompt {
            let allowed = await requestVoicePermission()
            guard !Task.isCancelled, !model.debugDriven else { return }
            if !allowed {
                store.wakeOnAxiom = false
                model.voiceStatus = VoicePermission.deniedSentence() ?? VoiceStatusCopy.micDenied
                transitionVoice(to: .off)
                return
            }
            let asset = await VoiceCapture.ensureInstalled()
            guard !Task.isCancelled, !model.debugDriven else { return }
            guard asset == .installed else {
                store.wakeOnAxiom = false
                model.voiceStatus = asset.statusSentence
                transitionVoice(to: .off)
                return
            }
            store.wakeOnAxiom = true
            model.voiceStatus = nil
            if !voiceState.isDictating {
                transitionVoice(to: .wakeListening(lastWake: voiceState.lastWake))
            }
            beginCapture()
            return
        }
        if VoicePermission.deniedSentence() != nil {
            return
        }
        let asset = await VoiceCapture.ensureInstalled()
        guard !Task.isCancelled, !model.debugDriven else { return }
        guard asset == .installed else {
            return
        }
        if !voiceState.isDictating {
            transitionVoice(to: .wakeListening(lastWake: voiceState.lastWake))
        }
        beginCapture()
    }

    func startDictationCapture() async {
        guard !Task.isCancelled, !model.debugDriven else { return }
        if let denied = VoicePermission.deniedSentence() {
            model.voiceStatus = denied
            return
        }
        let asset = await VoiceCapture.ensureInstalled()
        guard !Task.isCancelled, !model.debugDriven else { return }
        guard asset == .installed else {
            model.voiceStatus = asset.statusSentence
            return
        }
        model.voiceStatus = nil
        transitionVoice(to: .dictating(.init(
            base: model.session.draft,
            silentSince: nil,
            openedFromWakeAt: nil,
            lastWake: voiceState.lastWake
        )))
        beginCapture()
    }

    func requestVoicePermission() async -> Bool {
        transitionVoice(to: .requestingPermission)
        let mic = await VoicePermission.requestMicrophone()
        let speech = await VoicePermission.requestSpeech()
        if case .requestingPermission = voiceState {
            model.voicePermissionPrompt = false
        }
        return mic && speech
    }

    func beginCapture() {
        if model.debugDriven { return }
        if let capture, capture.isRunning { return }
        capture?.stop()
        let session = VoiceCapture()
        session.onTranscript = { [weak self] text, isFinal in
            self?.handleTranscript(text, isFinal: isFinal)
        }
        session.onFailure = { [weak self] message in
            self?.handleCaptureFailure(message)
        }
        capture = session
        session.start()
    }

    func stopCapture() {
        capture?.stop()
        capture = nil
    }

    func handleCaptureFailure(_ message: String) {
        if model.debugDriven { return }
        if voiceState.isDictating || voiceState.isRequestingPermission {
            model.voiceStatus = message
        }
        voiceTask?.cancel()
        voiceTask = nil
        transitionVoice(to: .off)
        stopCapture()
    }

    func handleTranscript(_ text: String, isFinal: Bool) {
        if model.debugDriven { return }
        let recognized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recognized.isEmpty else { return }
        switch voiceState {
        case .dictating:
            applyDictation(recognized, isFinal: isFinal)
        case .requestingPermission:
            return
        case .wakeListening, .off:
            let lastWake: Date? = if case .wakeListening(let date) = voiceState { date } else { nil }
            guard store.wakeOnAxiom else { return }
            guard VoiceParser.wake(in: recognized) != nil else { return }
            let now = Date()
            if VoiceParser.cooldownBlocks(lastWake: lastWake, now: now) { return }
            let base = panel.isVisible ? model.session.draft : ""
            show()
            transitionVoice(to: .dictating(.init(
                base: base,
                silentSince: now,
                openedFromWakeAt: now,
                lastWake: now
            )))
            applyDictation(recognized, isFinal: isFinal)
            model.focusField()
        }
    }

    func applyDictation(_ recognized: String, isFinal: Bool) {
        guard case .dictating(var dictation) = voiceState else { return }
        dictation.silentSince = Date()
        guard PromptInFlightPolicy.isEditable(phase: model.session.phase) else {
            voiceState = .dictating(dictation)
            return
        }
        let tail: String
        if dictation.openedFromWakeAt != nil, let wake = VoiceParser.wake(in: recognized) {
            tail = wake.remainder
        } else {
            tail = recognized
        }
        let applied = VoiceParser.applyTranscript(base: dictation.base, transcript: tail, isFinal: isFinal)
        dictation.base = applied.base
        voiceState = .dictating(dictation)
        model.setDraft(applied.display)
    }

    func handleSendBegan() {
        endDictation(keepWakeCapture: true)
    }

    func endDictation(keepWakeCapture: Bool) {
        let lastWake = voiceState.lastWake
        if keepWakeCapture, store.wakeOnAxiom {
            transitionVoice(to: .wakeListening(lastWake: lastWake))
            return
        }
        voiceTask?.cancel()
        voiceTask = nil
        transitionVoice(to: .off)
        stopCapture()
    }

    func startVoicePolling() {
        guard voicePoll == nil else { return }
        voicePoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.pollVoice()
            }
        }
    }

    func stopVoicePolling() {
        voicePoll?.cancel()
        voicePoll = nil
    }

    func pollVoice() {
        guard !model.debugDriven, case .dictating(let dictation) = voiceState else { return }
        let now = Date()
        let silentFor = dictation.silentSince.map { now.timeIntervalSince($0) } ?? 0
        let send = VoiceParser.shouldAutoSend(
            optionOn: store.pauseToSend,
            draft: model.session.draft,
            silentFor: silentFor,
            phase: model.session.phase,
            dictating: true
        )
        if send {
            model.submit()
        }
        if silentFor >= VoiceParser.emptyWakeHideAfter,
           let openedAt = dictation.openedFromWakeAt,
           VoiceParser.shouldHideEmptyWake(
               openedFromWake: true,
               draft: model.session.draft,
               openedAt: openedAt,
               now: now
           )
        {
            userDismiss(clickOutside: false)
        }
    }
}
