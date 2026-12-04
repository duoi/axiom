import AVFoundation
import Foundation
import Speech

enum VoiceAssetStatus: Equatable, Sendable {
    case installed
    case downloading
    case missing
    case unsupported

    var statusSentence: String {
        switch self {
        case .installed:
            return ""
        case .downloading:
            return VoiceStatusCopy.downloading
        case .missing:
            return VoiceStatusCopy.missingModel
        case .unsupported:
            return VoiceStatusCopy.unsupportedModel
        }
    }
}

enum VoicePermission {
    static var microphoneGranted: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static var speechGranted: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    static var isGranted: Bool {
        microphoneGranted && speechGranted
    }

    static func deniedSentence() -> String? {
        if !microphoneGranted { return VoiceStatusCopy.micDenied }
        if !speechGranted { return VoiceStatusCopy.speechDenied }
        return nil
    }

    /// System dialog only when undecided. Authorized/denied/restricted never prompt again.
    static func shouldRequestAccess(for status: AVAuthorizationStatus) -> Bool {
        status == .notDetermined
    }

    static func shouldRequestSpeech(for status: SFSpeechRecognizerAuthorizationStatus) -> Bool {
        status == .notDetermined
    }

    /// Settings control: request only while undecided; open Privacy pane when denied.
    static func settingsDecision(for status: AVAuthorizationStatus) -> PrivacyPromptDecision {
        switch status {
        case .notDetermined:
            return .request
        case .denied, .restricted:
            return .openSettings
        case .authorized:
            return .none
        @unknown default:
            return .openSettings
        }
    }

    static func settingsDecision(
        forSpeech status: SFSpeechRecognizerAuthorizationStatus
    ) -> PrivacyPromptDecision {
        switch status {
        case .notDetermined:
            return .request
        case .denied, .restricted:
            return .openSettings
        case .authorized:
            return .none
        @unknown default:
            return .openSettings
        }
    }

    static func requestMicrophone() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        guard shouldRequestAccess(for: status) else {
            return status == .authorized
        }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    static func requestSpeech() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard shouldRequestSpeech(for: status) else {
            return status == .authorized
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}

@MainActor
final class VoiceCapture {
    var onTranscript: (String, Bool) -> Void = { _, _ in }
    var onFailure: (String) -> Void = { _ in }

    private enum InputSource {
        case file
        case engine(AVAudioEngine, AsyncStream<AnalyzerInput>.Continuation)
        case captureSession(AnyObject, SessionRunner)

        func teardown() {
            switch self {
            case .file:
                break
            case .engine(let engine, let continuation):
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                continuation.finish()
            case .captureSession(_, let runner):
                runner.stop()
            }
        }
    }

    private struct ActiveCapture {
        var generation: Int
        var task: Task<Void, Never>
        var analyzer: SpeechAnalyzer
        var reservedLocale: Locale?
        var source: InputSource
    }

    private enum CaptureState {
        case idle
        case starting(generation: Int, task: Task<Void, Never>, reservedLocale: Locale?)
        case running(ActiveCapture)
        case failed

        var isRunning: Bool {
            switch self {
            case .starting, .running: true
            case .idle, .failed: false
            }
        }

        var generation: Int? {
            switch self {
            case .idle, .failed: nil
            case .starting(let generation, _, _): generation
            case .running(let active): active.generation
            }
        }
    }

    private var state: CaptureState = .idle
    private var nextGeneration = 0

    var isRunning: Bool { state.isRunning }

    static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
    }

    static func makeModules() async -> [any SpeechModule] {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) ?? .current
        return [makeTranscriber(locale: locale)]
    }

    static func assetStatus(for modules: [any SpeechModule]? = nil) async -> VoiceAssetStatus {
        let resolved = if let modules {
            modules
        } else {
            await makeModules()
        }
        switch await AssetInventory.status(forModules: resolved) {
        case .installed:
            return .installed
        case .downloading:
            return .downloading
        case .supported:
            return .missing
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    static func ensureInstalled(_ requested: [any SpeechModule]? = nil) async -> VoiceAssetStatus {
        let modules: [any SpeechModule]
        if let requested {
            modules = requested
        } else {
            modules = await makeModules()
        }
        var status = await AssetInventory.status(forModules: modules)
        if status == .installed {
            return .installed
        }
        if status == .supported || status == .downloading {
            if let request = try? await AssetInventory.assetInstallationRequest(supporting: modules) {
                try? await request.downloadAndInstall()
            }
            status = await AssetInventory.status(forModules: modules)
        }
        switch status {
        case .installed:
            return .installed
        case .downloading:
            return .downloading
        case .supported:
            return .missing
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    func start() {
        guard !state.isRunning else { return }
        nextGeneration += 1
        let generation = nextGeneration
        let task = Task<Void, Never> { [weak self] in
            await self?.runPipeline(generation: generation)
        }
        state = .starting(generation: generation, task: task, reservedLocale: nil)
    }

    func transcribe(file url: URL) {
        guard !state.isRunning else { return }
        nextGeneration += 1
        let generation = nextGeneration
        let task = Task<Void, Never> { [weak self] in
            await self?.runFile(url, generation: generation)
        }
        state = .starting(generation: generation, task: task, reservedLocale: nil)
    }

    func stop() {
        nextGeneration += 1
        let prior = state
        state = .idle
        teardown(prior)
    }

    private func isCurrent(_ generation: Int) -> Bool {
        state.generation == generation
    }

    private func teardown(_ prior: CaptureState) {
        switch prior {
        case .idle, .failed:
            return
        case .starting(_, let task, let locale):
            task.cancel()
            releaseAsync(analyzer: nil, locale: locale)
        case .running(let active):
            active.task.cancel()
            active.source.teardown()
            releaseAsync(analyzer: active.analyzer, locale: active.reservedLocale)
        }
    }

    private func releaseAsync(analyzer: SpeechAnalyzer?, locale: Locale?) {
        guard analyzer != nil || locale != nil else { return }
        Task {
            await analyzer?.cancelAndFinishNow()
            if let locale {
                _ = await AssetInventory.release(reservedLocale: locale)
            }
        }
    }

    private func runPipeline(generation: Int) async {
        if let denied = VoicePermission.deniedSentence() {
            fail(denied, generation: generation)
            return
        }
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) ?? .current
        guard !Task.isCancelled, isCurrent(generation) else { return }
        var reserved: Locale?
        if (try? await AssetInventory.reserve(locale: locale)) == true {
            reserved = locale
        }
        guard !Task.isCancelled, isCurrent(generation) else {
            releaseAsync(analyzer: nil, locale: reserved)
            return
        }
        if case .starting(_, let task, _) = state {
            state = .starting(generation: generation, task: task, reservedLocale: reserved)
        }
        let transcriber = Self.makeTranscriber(locale: locale)
        let modules: [any SpeechModule] = [transcriber]
        let asset = await Self.ensureInstalled(modules)
        guard !Task.isCancelled, isCurrent(generation) else {
            releaseAsync(analyzer: nil, locale: reserved)
            return
        }
        guard asset == .installed else {
            fail(asset.statusSentence, generation: generation)
            return
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        if let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) {
            try? await analyzer.prepareToAnalyze(in: format)
        }
        guard !Task.isCancelled, isCurrent(generation) else {
            releaseAsync(analyzer: analyzer, locale: reserved)
            return
        }

        let textTask = Self.collectTranscripts(transcriber) { [weak self] text, isFinal in
            guard let self, self.isCurrent(generation) else { return }
            self.onTranscript(text, isFinal)
        } onFailure: { [weak self] in
            self?.fail(VoiceStatusCopy.captureFailed, generation: generation)
        }

        do {
            try await startInput(analyzer: analyzer, modules: modules, generation: generation, reservedLocale: reserved)
        } catch is CancellationError {
            // Stop requested.
        } catch {
            fail(VoiceStatusCopy.captureFailed, generation: generation)
        }
        textTask.cancel()
        _ = await textTask.result
        if isCurrent(generation) {
            let prior = state
            state = .idle
            teardown(prior)
        }
    }

    private func startInput(
        analyzer: SpeechAnalyzer,
        modules: [any SpeechModule],
        generation: Int,
        reservedLocale: Locale?
    ) async throws {
        guard case .starting(_, let task, _) = state else { throw CancellationError() }
        if #available(macOS 27.0, *) {
            guard let device = AVCaptureDevice.default(for: .audio) else {
                throw VoiceCaptureError.noDevice
            }
            let provider = try await CaptureInputSequenceProvider.providerWithSession(
                from: device,
                compatibleWith: modules
            )
            guard !Task.isCancelled, isCurrent(generation) else {
                releaseAsync(analyzer: analyzer, locale: reservedLocale)
                throw CancellationError()
            }
            let runner = SessionRunner(provider.captureSession)
            state = .running(ActiveCapture(
                generation: generation,
                task: task,
                analyzer: analyzer,
                reservedLocale: reservedLocale,
                source: .captureSession(provider, runner)
            ))
            let running = await Task.detached { runner.start() }.value
            guard !Task.isCancelled, isCurrent(generation) else {
                runner.stop()
                throw CancellationError()
            }
            guard running else {
                throw VoiceCaptureError.sessionIdle
            }
            _ = try await analyzer.analyzeSequence(provider.analyzerInputs)
            return
        }
        try await startEngine(analyzer: analyzer, task: task, generation: generation, reservedLocale: reservedLocale)
    }

    private func runFile(_ url: URL, generation: Int) async {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) ?? .current
        guard !Task.isCancelled, isCurrent(generation) else { return }
        let transcriber = Self.makeTranscriber(locale: locale)
        let modules: [any SpeechModule] = [transcriber]
        let asset = await Self.ensureInstalled(modules)
        guard !Task.isCancelled, isCurrent(generation) else { return }
        guard asset == .installed else {
            fail(asset.statusSentence, generation: generation)
            return
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        guard case .starting(_, let task, let reserved) = state else {
            releaseAsync(analyzer: analyzer, locale: nil)
            return
        }
        state = .running(ActiveCapture(
            generation: generation,
            task: task,
            analyzer: analyzer,
            reservedLocale: reserved,
            source: .file
        ))
        let textTask = Self.collectTranscripts(transcriber) { [weak self] text, isFinal in
            guard let self, self.isCurrent(generation) else { return }
            self.onTranscript(text, isFinal)
        } onFailure: { [weak self] in
            self?.fail(VoiceStatusCopy.captureFailed, generation: generation)
        }
        do {
            let file = try AVAudioFile(forReading: url)
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch is CancellationError {
            // Stop requested.
        } catch {
            fail(VoiceStatusCopy.captureFailed, generation: generation)
        }
        let drained = await Self.waitForResults(textTask, seconds: 5)
        if !drained {
            textTask.cancel()
        }
        _ = await textTask.result
        if isCurrent(generation) {
            let prior = state
            state = .idle
            teardown(prior)
        }
    }

    private func startEngine(
        analyzer: SpeechAnalyzer,
        task: Task<Void, Never>,
        generation: Int,
        reservedLocale: Locale?
    ) async throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeTap(continuation))
        state = .running(ActiveCapture(
            generation: generation,
            task: task,
            analyzer: analyzer,
            reservedLocale: reservedLocale,
            source: .engine(engine, continuation)
        ))
        engine.prepare()
        try engine.start()
        _ = try await analyzer.analyzeSequence(stream)
    }

    private static func collectTranscripts(
        _ transcriber: SpeechTranscriber,
        onTranscript: @escaping @MainActor (String, Bool) -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task.detached {
            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { return }
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    await onTranscript(text, isFinal)
                }
            } catch is CancellationError {
                return
            } catch {
                await onFailure()
            }
        }
    }

    private static func waitForResults(_ task: Task<Void, Never>, seconds: TimeInterval) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await task.value
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            let finished = await group.next() ?? false
            group.cancelAll()
            return finished
        }
    }

    private func fail(_ message: String, generation: Int) {
        guard isCurrent(generation) else { return }
        nextGeneration += 1
        let prior = state
        state = .failed
        teardown(prior)
        onFailure(message.isEmpty ? VoiceStatusCopy.captureFailed : message)
    }

    /// Built outside the main actor: the engine calls the tap on its audio thread, and a closure
    /// made inside this class would inherit main-actor isolation and trap there.
    nonisolated static func makeTap(_ continuation: AsyncStream<AnalyzerInput>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            continuation.yield(AnalyzerInput(buffer: int16Copy(buffer)))
        }
    }

    private nonisolated static func copyPCM(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return buffer
        }
        copy.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if let source = buffer.floatChannelData, let destination = copy.floatChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: frames)
            }
        } else if let source = buffer.int16ChannelData, let destination = copy.int16ChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: frames)
            }
        } else if let source = buffer.int32ChannelData, let destination = copy.int32ChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: frames)
            }
        }
        return copy
    }

    private nonisolated static func int16Copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        if buffer.format.commonFormat == .pcmFormatInt16 {
            return copyPCM(buffer)
        }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: buffer.format.sampleRate,
            channels: buffer.format.channelCount,
            interleaved: false
        ), let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength) else {
            return copyPCM(buffer)
        }
        output.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard let source = buffer.floatChannelData, let destination = output.int16ChannelData else {
            return copyPCM(buffer)
        }
        for channel in 0..<channels {
            for frame in 0..<frames {
                let sample = max(-1, min(1, source[channel][frame]))
                destination[channel][frame] = Int16(sample * 32767)
            }
        }
        return output
    }
}

private final class SessionRunner: @unchecked Sendable {
    private let session: AVCaptureSession

    init(_ session: AVCaptureSession) {
        self.session = session
    }

    func start() -> Bool {
        if !session.isRunning {
            session.startRunning()
        }
        return session.isRunning
    }

    func stop() {
        if session.isRunning {
            session.stopRunning()
        }
    }
}

private enum VoiceCaptureError: Error {
    case noDevice
    case sessionIdle
}
