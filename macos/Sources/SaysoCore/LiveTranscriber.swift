@preconcurrency import AVFoundation
import FluidAudio
import Speech
import SpeakCore

public enum TranscriptionTermination: Equatable, Sendable {
    case cancelled
    case failed(String)
}

/// Marks one asynchronous transcription run as current until it completes or is cancelled.
struct TranscriptionRunGate: Sendable {
    private var attempt: UUID?

    var isPending: Bool { attempt != nil }
    var current: UUID? { attempt }

    mutating func begin() -> UUID? {
        guard attempt == nil else { return nil }
        let next = UUID()
        attempt = next
        return next
    }

    func isCurrent(_ candidate: UUID) -> Bool {
        attempt == candidate
    }

    mutating func finish(_ candidate: UUID) {
        guard attempt == candidate else { return }
        attempt = nil
    }

    mutating func cancel() {
        attempt = nil
    }
}

public enum SpeechCapabilities {
    public static func supports(_ language: DictationLanguage) -> Bool {
        guard let identifier = language.localeIdentifier else { return true }
        return SFSpeechRecognizer.supportedLocales().contains { $0.identifier == identifier }
    }
}

private final class AudioLevelReporter: Sendable {
    private let receive: @MainActor @Sendable (Float) -> Void

    init(receive: @escaping @MainActor @Sendable (Float) -> Void) {
        self.receive = receive
    }

    func report(_ level: Float) {
        Task { @MainActor [receive] in receive(level) }
    }
}

struct HandsFreeSpeechGate: Equatable, Sendable {
    static let requiredSpeechFrames = 3

    private(set) var hasHeardSpeech = false
    private var consecutiveSpeechFrames = 0

    mutating func observe(level: Float, threshold: Float) {
        guard !hasHeardSpeech else { return }
        if level > threshold {
            consecutiveSpeechFrames += 1
            hasHeardSpeech = consecutiveSpeechFrames >= Self.requiredSpeechFrames
        } else {
            consecutiveSpeechFrames = 0
        }
    }
}

private func audioLevel(in buffer: AVAudioPCMBuffer) -> Float {
    guard let samples = buffer.floatChannelData?[0] else { return 0 }
    var level: Float = 0
    for index in 0..<Int(buffer.frameLength) {
        level = Swift.max(level, abs(samples[index]))
    }
    return level
}

// ponytail: keep these factories outside LiveTranscriber so realtime audio taps never inherit MainActor isolation.
private func makeSpeechTap(
    request: SFSpeechAudioBufferRecognitionRequest,
    archive: SessionAudioArchive?,
    levelReporter: AudioLevelReporter
) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { [weak request, levelReporter] buffer, _ in
        request?.append(buffer)
        archive?.append(buffer)
        levelReporter.report(audioLevel(in: buffer))
    }
}

private func makePumpTap(
    pump: FluidAudioBufferPump,
    archive: SessionAudioArchive?,
    levelReporter: AudioLevelReporter
) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { [pump, levelReporter] buffer, _ in
        pump.submit(buffer)
        archive?.append(buffer)
        levelReporter.report(audioLevel(in: buffer))
    }
}

private func makeArchiveTap(
    archive: SessionAudioArchive,
    levelReporter: AudioLevelReporter
) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { [levelReporter] buffer, _ in
        archive.append(buffer)
        levelReporter.report(audioLevel(in: buffer))
    }
}

private final class StreamingConverterFeedState: @unchecked Sendable {
    var didProvide = false
}

private final class StreamingClientBox: @unchecked Sendable {
    let client: any StreamingTranscriptionClient

    init(_ client: any StreamingTranscriptionClient) {
        self.client = client
    }

    func finishAndWait() async -> String? {
        if let finalizing = client as? FinalizingStreamingTranscriptionClient {
            return await finalizing.finishAndWait()
        }
        client.stop()
        return nil
    }
}

private func makePCM16StreamingTap(
    sendAudio: @escaping (Data) -> Void,
    targetSampleRate: Int,
    inputFormat: AVAudioFormat,
    archive: SessionAudioArchive?,
    levelReporter: AudioLevelReporter,
    allowNativeFallback: Bool = false
) -> ((AVAudioPCMBuffer, AVAudioTime) -> Void)? {
    let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(targetSampleRate),
        channels: 1,
        interleaved: true
    )
    let converter = targetFormat.flatMap { AVAudioConverter(from: inputFormat, to: $0) }
    guard converter != nil || allowNativeFallback else { return nil }

    return { buffer, _ in
        archive?.append(buffer)
        levelReporter.report(audioLevel(in: buffer))

        if let targetFormat, let converter {
            let ratio = targetFormat.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 1
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            let feedState = StreamingConverterFeedState()
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
                if !feedState.didProvide {
                    feedState.didProvide = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                outStatus.pointee = .noDataNow
                return nil
            }
            if status != .error, conversionError == nil {
                let frameCount = Int(output.frameLength)
                if frameCount > 0, let samples = output.int16ChannelData {
                    sendAudio(Data(bytes: samples[0], count: frameCount * 2))
                }
            }
        } else if let floatData = buffer.floatChannelData {
            let frameCount = Int(buffer.frameLength)
            let data = PCM16Converter.data(from: floatData[0], frameCount: frameCount)
            sendAudio(data)
        }
    }
}

@MainActor
public final class LiveTranscriber: NSObject, ObservableObject {
    /// Hands-free dictation ends after this much continuous quiet audio.
    public static let defaultHandsFreeSilenceDuration: Duration = .milliseconds(1_200)
    public static let minimumHandsFreeSilenceDuration: Duration = .milliseconds(500)
    public static let maximumHandsFreeSilenceDuration: Duration = .seconds(5)
    public static let defaultHandsFreeNoSpeechDuration: Duration = .seconds(8)
    public static let defaultHandsFreeMaximumDuration: Duration = .seconds(900)
    public static let minimumHandsFreeMaximumDuration: Duration = .seconds(5)
    public static let maximumHandsFreeMaximumDuration: Duration = .seconds(3_600)
    static let handsFreeSpeechThreshold: Float = 0.015

    @Published public private(set) var phase: SessionPhase = .idle
    @Published public private(set) var partialText = ""
    @Published public private(set) var audioLevel: Float = 0
    @Published public private(set) var error: SaysoError?

    private var audioEngine = AVAudioEngine()
    private let audioInputLeaseCoordinator: AudioInputDeviceLeaseCoordinator
    private var audioInputLease: AudioInputDeviceLease?
    private let fluidAudioModels: FluidAudioLocalModelManager
    private let sherpaPunjabiModels: SherpaPunjabiModelManager
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var fluidAudioSession: FluidAudioLocalSession?
    private var fluidAudioPump: FluidAudioBufferPump?
    private var fluidAudioRunID: UUID?
    private var usesFluidAudio = false
    private var sherpaPunjabiSession: SherpaPunjabiLocalSession?
    private var sherpaPunjabiPump: FluidAudioBufferPump?
    private var sherpaPunjabiRunID: UUID?
    private var usesSherpaPunjabi = false
    private var cloudTranscriptionConfiguration: OpenAICompatibleAudioTranscriptionConfiguration?
    private var cloudTranscriptionRunID: UUID?
    private var cloudAudioURL: URL?
    private var retainsCloudAudio = false
    private var usesCloudTranscription = false
    private var usesRealtimeControl = false
    private var onRealtimeControlStop: (() -> Void)?
    private var cloudPreviewTask: SFSpeechRecognitionTask?
    private var cloudStreamingClient: StreamingTranscriptionClient?
    private var activeExecutionMode: TranscriptionExecutionMode = .streaming
    private var usesBatchFileTranscription = false
    private var batchTranscriptionRunID: UUID?
    private var retainsBatchAudio = false
    private var batchAudioURL: URL?
    private var onFinal: (@Sendable (Transcript) -> Void)?
    private var onPartial: (@Sendable (String) -> Void)?
    private var onTermination: (@Sendable (TranscriptionTermination) -> Void)?
    private var activeLanguage: DictationLanguage = .automatic
    private var activeRoute: ProviderRoute = .appleSpeech
    private var handsFree = false
    private var handsFreeSpeechGate = HandsFreeSpeechGate()
    public private(set) var handsFreeSilenceDuration = LiveTranscriber.defaultHandsFreeSilenceDuration
    public private(set) var handsFreeMaximumDuration = LiveTranscriber.defaultHandsFreeMaximumDuration
    private var silenceTask: Task<Void, Never>?
    private var noSpeechTask: Task<Void, Never>?
    private var maximumDurationTask: Task<Void, Never>?
    private var startGate = TranscriptionRunGate()
    private var appleRecognitionRun = TranscriptionRunGate()
    private var appleFinalizationTask: Task<Void, Never>?
    private var sessionAudioArchive: SessionAudioArchive?

    @Published public private(set) var isStarting = false
    public var canStop: Bool { isStarting || phase == .listening }
    public var canStart: Bool { !isStarting && phase != .requestingPermission && phase != .listening && phase != .processing }

    public init(
        fluidAudioModels: FluidAudioLocalModelManager = .init(),
        sherpaPunjabiModels: SherpaPunjabiModelManager = .init(),
        audioInputLeaseCoordinator: AudioInputDeviceLeaseCoordinator = .init()
    ) {
        self.fluidAudioModels = fluidAudioModels
        self.sherpaPunjabiModels = sherpaPunjabiModels
        self.audioInputLeaseCoordinator = audioInputLeaseCoordinator
        super.init()
    }

    /// Keeps silence detection responsive without ending a phrase too abruptly.
    public static func clampedHandsFreeSilenceDuration(_ duration: Duration) -> Duration {
        if duration < minimumHandsFreeSilenceDuration {
            return minimumHandsFreeSilenceDuration
        }
        if duration > maximumHandsFreeSilenceDuration {
            return maximumHandsFreeSilenceDuration
        }
        return duration
    }

    public static func clampedHandsFreeMaximumDuration(_ duration: Duration) -> Duration {
        if duration < minimumHandsFreeMaximumDuration {
            return minimumHandsFreeMaximumDuration
        }
        if duration > maximumHandsFreeMaximumDuration {
            return maximumHandsFreeMaximumDuration
        }
        return duration
    }

    public func requiresSpeechRecognition(language: DictationLanguage, route: ProviderRoute) -> Bool {
        if route == .byok { return false }
        if FileTranscriber.prefersSherpaPunjabi(language: language, route: route, localModelReady: sherpaPunjabiModels.state.isInstalled) {
            return false
        }
        if route == .local, language == .punjabi {
            return false
        }
        return !FileTranscriber.prefersFluidAudio(
            language: language,
            route: route,
            localModelReady: fluidAudioModels.isInstalled(for: language)
        )
    }

    public func start(
        language: DictationLanguage,
        route: ProviderRoute,
        handsFree: Bool = false,
        handsFreeSilenceDuration: Duration = LiveTranscriber.defaultHandsFreeSilenceDuration,
        handsFreeMaximumDuration: Duration = LiveTranscriber.defaultHandsFreeMaximumDuration,
        preferredAudioInputUID: AudioInputDeviceUID? = nil,
        saveAudio: Bool = false,
        cloudTranscription: OpenAICompatibleAudioTranscriptionConfiguration? = nil,
        executionMode: TranscriptionExecutionMode = .streaming,
        onPartial: @escaping @Sendable (String) -> Void = { _ in },
        onTermination: @escaping @Sendable (TranscriptionTermination) -> Void = { _ in },
        onFinal: @escaping @Sendable (Transcript) -> Void
    ) async -> Bool {
        error = nil
        guard !startGate.isPending,
              phase != .requestingPermission, phase != .listening, phase != .processing else {
            return false
        }
        guard route.supportsDictation else {
            fail(.unavailable("Your provider is available for translation, not transcription"))
            return false
        }
        guard let attempt = startGate.begin() else {
            return false
        }
        isStarting = true
        defer { finishStartAttempt(attempt) }
        self.onFinal = onFinal
        self.onPartial = onPartial
        self.onTermination = onTermination
        activeLanguage = language
        activeRoute = route
        self.activeExecutionMode = executionMode
        self.handsFree = handsFree
        handsFreeSpeechGate = .init()
        cancelHandsFreeTimers()
        self.handsFreeSilenceDuration = Self.clampedHandsFreeSilenceDuration(handsFreeSilenceDuration)
        self.handsFreeMaximumDuration = Self.clampedHandsFreeMaximumDuration(handsFreeMaximumDuration)
        error = nil
        partialText = ""
        discardSessionAudio()
        phase = .requestingPermission

        if route == .byok {
            guard let cloudTranscription else {
                fail(.unavailable("Configure your cloud transcription provider before dictating."))
                return false
            }
            guard await microphoneAuthorized(attempt: attempt), isStartCurrent(attempt) else { return false }
            return await startCloudTranscription(
                language: language,
                route: route,
                configuration: cloudTranscription,
                preferredAudioInputUID: preferredAudioInputUID,
                saveAudio: saveAudio,
                attempt: attempt
            )
        }

        if executionMode == .batch {
            guard await microphoneAuthorized(attempt: attempt), isStartCurrent(attempt) else { return false }
            return await startBatchLocalTranscription(
                language: language,
                route: route,
                preferredAudioInputUID: preferredAudioInputUID,
                saveAudio: saveAudio,
                attempt: attempt
            )
        }

        if route == .local, language == .punjabi {
            guard sherpaPunjabiModels.state.isInstalled else {
                fail(.unavailable("Download the local Punjabi model before dictating."))
                return false
            }
            guard await microphoneAuthorized(attempt: attempt), isStartCurrent(attempt) else { return false }
            return await startSherpaPunjabi(
                language: language,
                route: route,
                preferredAudioInputUID: preferredAudioInputUID,
                saveAudio: saveAudio,
                attempt: attempt
            )
        }
        if route == .local, language != .automatic, !FluidAudioLocalModelManager.supportsNativeModel(for: language) {
            fail(.unavailable("On-device recognition is unavailable for \(language.displayName)"))
            return false
        }
        if shouldUseFluidAudio(language: language, route: route) {
            guard await microphoneAuthorized(attempt: attempt), isStartCurrent(attempt) else { return false }
            return await startFluidAudio(
                language: language,
                route: route,
                preferredAudioInputUID: preferredAudioInputUID,
                saveAudio: saveAudio,
                attempt: attempt
            )
        }
        guard SpeechCapabilities.supports(language) else {
            fail(.unavailable("Speech locale \(language.displayName)"))
            return false
        }
        guard await microphoneAuthorized(attempt: attempt), isStartCurrent(attempt),
              await speechAuthorized(attempt: attempt), isStartCurrent(attempt) else { return false }

        let locale = Locale(identifier: language.localeIdentifier ?? Locale.current.identifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            fail(.unavailable("Speech recognizer for \(language.displayName)"))
            return false
        }
        guard route != .local || recognizer.supportsOnDeviceRecognition else {
            fail(.unavailable("On-device recognition is unavailable for \(language.displayName)"))
            return false
        }
        guard let appleRunID = appleRecognitionRun.begin() else {
            fail(.unavailable("Speech recognition is already active"))
            return false
        }

        self.recognizer = recognizer
        phase = .listening

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = route == .local
        recognitionRequest = request

        await prepareAudioInput(preferredAudioInputUID)
        guard isStartCurrent(attempt) else {
            stopAudioEngine()
            return false
        }

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        do {
            try prepareSessionAudio(enabled: saveAudio, inputFormat: format)
        } catch {
            fail(.unavailable("Audio history storage could not start: \(error.localizedDescription)"))
            return false
        }
        let levelReporter = AudioLevelReporter { [weak self] level in self?.observeAudio(level: level) }
        input.installTap(
            onBus: 0,
            bufferSize: 1_024,
            format: format,
            block: makeSpeechTap(request: request, archive: sessionAudioArchive, levelReporter: levelReporter)
        )

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, recognitionError in
            Task { @MainActor [weak self] in
                self?.receiveAppleRecognition(
                    result: result,
                    error: recognitionError,
                    language: language,
                    route: route,
                    runID: appleRunID
                )
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            scheduleHandsFreeStopsIfNeeded()
            return true
        } catch {
            fail(.unavailable("Microphone capture"))
            return false
        }
    }

    /// Sends PCM from the existing microphone and device-lease path without creating a recording.
    public func startRealtimeControlAudio(
        preferredAudioInputUID: AudioInputDeviceUID?,
        onAudio: @escaping @Sendable (Data) -> Void,
        onStop: @escaping () -> Void
    ) async -> Bool {
        guard canStart, let attempt = startGate.begin() else { return false }
        isStarting = true
        onRealtimeControlStop = onStop
        defer {
            finishStartAttempt(attempt)
            if !usesRealtimeControl { onRealtimeControlStop = nil }
        }
        error = nil
        partialText = ""
        phase = .requestingPermission
        guard await microphoneAuthorized(attempt: attempt), isStartCurrent(attempt) else { return false }
        await prepareAudioInput(preferredAudioInputUID)
        guard isStartCurrent(attempt) else {
            stopAudioEngine()
            return false
        }
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        let levels = AudioLevelReporter { [weak self] level in
            guard self?.usesRealtimeControl == true else { return }
            self?.audioLevel = level
        }
        guard let tap = makePCM16StreamingTap(
            sendAudio: onAudio, targetSampleRate: OpenAIControlRealtimeSession.sampleRate,
            inputFormat: format, archive: nil, levelReporter: levels
        ) else {
            fail(.unavailable("Live voice microphone format"))
            return false
        }
        input.installTap(onBus: 0, bufferSize: 1_024, format: format, block: tap)
        do {
            audioEngine.prepare()
            try audioEngine.start()
            usesRealtimeControl = true
            phase = .listening
            return true
        } catch {
            fail(.unavailable("Live voice microphone capture"))
            return false
        }
    }

    public func stop() {
        let realtimeStopped = onRealtimeControlStop
        onRealtimeControlStop = nil
        defer { realtimeStopped?() }
        audioLevel = 0
        cancelHandsFreeTimers()
        if startGate.isPending {
            cancelStartAttempt()
            discardSessionAudio()
            phase = .idle
            partialText = ""
            terminate(.cancelled)
            return
        }
        if usesRealtimeControl {
            usesRealtimeControl = false
            stopAudioEngine()
            phase = .idle
            return
        }
        if usesCloudTranscription {
            stopCloudTranscription()
            return
        }
        if usesBatchFileTranscription {
            stopBatchLocalTranscription()
            return
        }
        if usesFluidAudio {
            stopFluidAudio()
            return
        }
        if usesSherpaPunjabi {
            stopSherpaPunjabi()
            return
        }
        guard phase == .listening || audioEngine.isRunning else { return }
        phase = .processing
        finishAppleAudioCapture()
    }

    private func observeAudio(level: Float) {
        audioLevel = level
        guard handsFree, phase == .listening else { return }
        handsFreeSpeechGate.observe(level: level, threshold: Self.handsFreeSpeechThreshold)
        if level > Self.handsFreeSpeechThreshold {
            guard handsFreeSpeechGate.hasHeardSpeech else { return }
            silenceTask?.cancel()
            silenceTask = nil
            noSpeechTask?.cancel()
            noSpeechTask = nil
            return
        }
        guard handsFreeSpeechGate.hasHeardSpeech, silenceTask == nil else { return }
        let silenceDuration = handsFreeSilenceDuration
        silenceTask = Task { [weak self] in
            try? await Task.sleep(for: silenceDuration)
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    private func scheduleNoSpeechStopIfNeeded() {
        guard handsFree else { return }
        noSpeechTask?.cancel()
        let duration = max(handsFreeSilenceDuration, Self.defaultHandsFreeNoSpeechDuration)
        noSpeechTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled,
                  let self,
                  self.phase == .listening,
                  !self.handsFreeSpeechGate.hasHeardSpeech else { return }
            self.stop()
        }
    }

    private func scheduleHandsFreeStopsIfNeeded() {
        scheduleNoSpeechStopIfNeeded()
        guard handsFree else { return }
        maximumDurationTask?.cancel()
        let duration = handsFreeMaximumDuration
        maximumDurationTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.phase == .listening else { return }
            self.stop()
        }
    }

    private func cancelHandsFreeTimers() {
        silenceTask?.cancel()
        silenceTask = nil
        noSpeechTask?.cancel()
        noSpeechTask = nil
        maximumDurationTask?.cancel()
        maximumDurationTask = nil
    }

    private func receiveAppleRecognition(
        result: SFSpeechRecognitionResult?,
        error: Error?,
        language: DictationLanguage,
        route: ProviderRoute,
        runID: UUID
    ) {
        guard appleRecognitionRun.isCurrent(runID) else { return }
        if let result {
            partialText = result.bestTranscription.formattedString
            onPartial?(result.bestTranscription.formattedString)
            if result.isFinal {
                finish(text: result.bestTranscription.formattedString, language: language, route: route)
            }
        }
        if error != nil {
            if phase == .listening {
                fail(.unavailable("Speech recognition ended"))
            } else if phase == .processing {
                completeAppleFinalization(runID: runID)
            }
        }
    }

    static func prefersNativeFluidAudio(
        language: DictationLanguage,
        route: ProviderRoute,
        models: FluidAudioLocalModelManager
    ) -> Bool {
        FileTranscriber.prefersFluidAudio(
            language: language,
            route: route,
            localModelReady: models.isInstalled(for: language)
        )
    }

    private func shouldUseFluidAudio(language: DictationLanguage, route: ProviderRoute) -> Bool {
        Self.prefersNativeFluidAudio(language: language, route: route, models: fluidAudioModels)
    }

    private func startFluidAudio(
        language: DictationLanguage,
        route: ProviderRoute,
        preferredAudioInputUID: AudioInputDeviceUID?,
        saveAudio: Bool,
        attempt: UUID
    ) async -> Bool {
        do {
            let session = try await fluidAudioModels.makeReadySession(for: language)
            guard isStartCurrent(attempt) else {
                await session.reset()
                return false
            }
            await session.reset()
            guard isStartCurrent(attempt) else { return false }
            let runID = UUID()
            fluidAudioSession = session
            fluidAudioRunID = runID
            usesFluidAudio = true
            await session.setPartialCallback { [weak self] text in
                Task { @MainActor [weak self] in self?.receiveFluidAudioPartial(text, runID: runID) }
            }
            guard isStartCurrent(attempt) else {
                clearFluidAudioRun(runID: runID)
                await session.reset()
                return false
            }
            let pump = FluidAudioBufferPump { [weak self, session] buffer in
                do {
                    _ = try await session.process(audioBuffer: buffer)
                } catch {
                    Task { @MainActor [weak self] in self?.stopFluidAudio() }
                    throw error
                }
            }
            fluidAudioPump = pump

            await prepareAudioInput(preferredAudioInputUID)
            guard isStartCurrent(attempt) else {
                stopAudioEngine()
                await session.reset()
                clearFluidAudioRun()
                return false
            }

            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            do {
                try prepareSessionAudio(enabled: saveAudio, inputFormat: format)
            } catch {
                await session.reset()
                clearFluidAudioRun()
                fail(.unavailable("Audio history storage could not start: \(error.localizedDescription)"))
                return false
            }
            let levelReporter = AudioLevelReporter { [weak self] level in self?.observeAudio(level: level) }
            input.installTap(
                onBus: 0,
                bufferSize: 1_024,
                format: format,
                block: makePumpTap(pump: pump, archive: sessionAudioArchive, levelReporter: levelReporter)
            )
            audioEngine.prepare()
            try audioEngine.start()
            phase = .listening
            scheduleHandsFreeStopsIfNeeded()
            return true
        } catch {
            guard isStartCurrent(attempt) else { return false }
            stopAudioEngine()
            discardSessionAudio()
            if let session = fluidAudioSession { await session.reset() }
            clearFluidAudioRun()
            fail(.unavailable("Local \(language.displayName) model could not start: \(error.localizedDescription)"))
            return false
        }
    }

    private func receiveFluidAudioPartial(_ text: String, runID: UUID) {
        guard fluidAudioRunID == runID, phase == .listening else { return }
        partialText = text
        onPartial?(text)
    }

    private func startSherpaPunjabi(
        language: DictationLanguage,
        route: ProviderRoute,
        preferredAudioInputUID: AudioInputDeviceUID?,
        saveAudio: Bool,
        attempt: UUID
    ) async -> Bool {
        do {
            let session = try sherpaPunjabiModels.makeReadySession(for: language)
            guard isStartCurrent(attempt) else {
                await session.reset()
                return false
            }
            await session.reset()
            guard isStartCurrent(attempt) else { return false }
            let runID = UUID()
            sherpaPunjabiSession = session
            sherpaPunjabiRunID = runID
            usesSherpaPunjabi = true
            let pump = FluidAudioBufferPump { [weak self, session] buffer in
                do {
                    try await session.append(audioBuffer: buffer)
                } catch {
                    Task { @MainActor [weak self] in self?.stopSherpaPunjabi() }
                    throw error
                }
            }
            sherpaPunjabiPump = pump

            await prepareAudioInput(preferredAudioInputUID)
            guard isStartCurrent(attempt) else {
                stopAudioEngine()
                await session.reset()
                clearSherpaPunjabiRun()
                return false
            }

            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            do {
                try prepareSessionAudio(enabled: saveAudio, inputFormat: format)
            } catch {
                await session.reset()
                clearSherpaPunjabiRun()
                fail(.unavailable("Audio history storage could not start: \(error.localizedDescription)"))
                return false
            }
            let levelReporter = AudioLevelReporter { [weak self] level in self?.observeAudio(level: level) }
            input.installTap(
                onBus: 0,
                bufferSize: 1_024,
                format: format,
                block: makePumpTap(pump: pump, archive: sessionAudioArchive, levelReporter: levelReporter)
            )
            audioEngine.prepare()
            try audioEngine.start()
            phase = .listening
            scheduleHandsFreeStopsIfNeeded()
            return true
        } catch {
            guard isStartCurrent(attempt) else { return false }
            stopAudioEngine()
            discardSessionAudio()
            if let session = sherpaPunjabiSession { await session.reset() }
            clearSherpaPunjabiRun()
            fail(.unavailable("Local Punjabi model could not start: \(error.localizedDescription)"))
            return false
        }
    }

    private func startCloudTranscription(
        language: DictationLanguage,
        route: ProviderRoute,
        configuration: OpenAICompatibleAudioTranscriptionConfiguration,
        preferredAudioInputUID: AudioInputDeviceUID?,
        saveAudio: Bool,
        attempt: UUID
    ) async -> Bool {
        await prepareAudioInput(preferredAudioInputUID)
        guard isStartCurrent(attempt) else {
            stopAudioEngine()
            return false
        }
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        do {
            try prepareSessionAudio(enabled: true, inputFormat: format)
            guard let archive = sessionAudioArchive else {
                fail(.unavailable("Audio capture"))
                return false
            }
            let runID = UUID()
            cloudTranscriptionConfiguration = configuration
            cloudTranscriptionRunID = runID
            retainsCloudAudio = saveAudio
            usesCloudTranscription = true
            let levelReporter = AudioLevelReporter { [weak self] level in self?.observeAudio(level: level) }

            let catalogModelID: String = {
                if configuration.model.contains("/") {
                    return configuration.model
                }
                return "\(configuration.providerId)/\(configuration.model)"
            }()

            var streamingClient: StreamingTranscriptionClient?
            var streamingRoute: LiveTranscriptionRoute?
            if activeExecutionMode == .streaming,
               let resolvedRoute = LiveTranscriptionRouting.route(for: catalogModelID) {
                streamingRoute = resolvedRoute
                streamingClient = LiveTranscriptionClientFactory.makeClient(
                    for: resolvedRoute,
                    apiKey: configuration.apiKey,
                    language: language.localeIdentifier ?? language.rawValue,
                    keywords: []
                )
            }

            if let streamingClient, let streamingRoute {
                self.cloudStreamingClient = streamingClient
                streamingClient.start(
                    onTranscript: { @Sendable [weak self] text, _ in
                        Task { @MainActor [weak self] in
                            guard self?.cloudTranscriptionRunID == runID, self?.phase == .listening else { return }
                            self?.partialText = text
                            self?.onPartial?(text)
                        }
                    },
                    onError: { @Sendable [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard self?.cloudTranscriptionRunID == runID else { return }
                        }
                    }
                )
                guard let tap = makePCM16StreamingTap(
                    sendAudio: streamingClient.sendAudio, targetSampleRate: streamingRoute.sampleRate,
                    inputFormat: format, archive: archive, levelReporter: levelReporter, allowNativeFallback: true
                ) else {
                    fail(.unavailable("Streaming microphone format"))
                    return false
                }
                input.installTap(onBus: 0, bufferSize: 1_024, format: format, block: tap)
            } else {
                var previewRequest: SFSpeechAudioBufferRecognitionRequest?
                if activeExecutionMode == .streaming,
                   SFSpeechRecognizer.authorizationStatus() == .authorized,
                   let recognizer = SFSpeechRecognizer(), recognizer.isAvailable {
                    let req = SFSpeechAudioBufferRecognitionRequest()
                    req.shouldReportPartialResults = true
                    req.taskHint = .dictation
                    previewRequest = req
                    cloudPreviewTask = recognizer.recognitionTask(with: req) { @Sendable [weak self] result, _ in
                        if let text = result?.bestTranscription.formattedString {
                            Task { @MainActor [weak self] in
                                guard self?.cloudTranscriptionRunID == runID, self?.phase == .listening else { return }
                                self?.partialText = text
                                self?.onPartial?(text)
                            }
                        }
                    }
                }

                if let previewRequest {
                    input.installTap(
                        onBus: 0,
                        bufferSize: 1_024,
                        format: format,
                        block: makeSpeechTap(request: previewRequest, archive: archive, levelReporter: levelReporter)
                    )
                } else {
                    input.installTap(
                        onBus: 0,
                        bufferSize: 1_024,
                        format: format,
                        block: makeArchiveTap(archive: archive, levelReporter: levelReporter)
                    )
                }
            }

            audioEngine.prepare()
            try audioEngine.start()
            phase = .listening
            scheduleHandsFreeStopsIfNeeded()
            return true
        } catch {
            guard isStartCurrent(attempt) else { return false }
            stopAudioEngine()
            discardSessionAudio()
            clearCloudTranscriptionRun()
            fail(.unavailable("Cloud audio capture could not start: \(error.localizedDescription)"))
            return false
        }
    }

    private func stopCloudTranscription() {
        guard usesCloudTranscription, phase == .listening,
              let runID = cloudTranscriptionRunID,
              let configuration = cloudTranscriptionConfiguration else { return }
        cloudPreviewTask?.cancel()
        cloudPreviewTask = nil
        phase = .processing
        stopAudioEngine()
        cancelHandsFreeTimers()
        let audioFileURL = sessionAudioArchive?.finish()
        sessionAudioArchive = nil

        if let streamingClient = cloudStreamingClient {
            self.cloudStreamingClient = nil
            let clientBox = StreamingClientBox(streamingClient)
            Task { [weak self] in
                var text = self?.partialText ?? ""
                if let fullText = await clientBox.finishAndWait(), !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = fullText
                }
                guard let self else { return }
                if let audioFileURL {
                    self.finishCloudTranscription(runID: runID, text: text, audioFileURL: audioFileURL)
                } else {
                    guard self.cloudTranscriptionRunID == runID else { return }
                    self.clearCloudTranscriptionRun()
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        self.phase = .idle
                        self.terminate(.cancelled)
                        return
                    }
                    let transcript = Transcript(
                        text: text,
                        language: self.activeLanguage,
                        route: self.activeRoute,
                        isFinal: true,
                        audioFileURL: nil
                    )
                    self.phase = .idle
                    self.onFinal?(transcript)
                    self.onFinal = nil
                    self.onPartial = nil
                    self.onTermination = nil
                }
            }
            return
        }

        guard let audioFileURL else {
            clearCloudTranscriptionRun()
            phase = .idle
            terminate(.cancelled)
            return
        }
        cloudAudioURL = audioFileURL
        let language = activeLanguage
        Task { [weak self] in
            do {
                let text = try await OpenAICompatibleAudioTranscriber(configuration: configuration)
                    .transcribe(fileURL: audioFileURL, language: language)
                self?.finishCloudTranscription(runID: runID, text: text, audioFileURL: audioFileURL)
            } catch {
                self?.failCloudTranscription(runID: runID, audioFileURL: audioFileURL, error: error)
            }
        }
    }

    private func finishCloudTranscription(runID: UUID, text: String, audioFileURL: URL) {
        guard cloudTranscriptionRunID == runID else {
            SessionAudioArchive.deleteManagedRecording(audioFileURL)
            return
        }
        let keepAudio = retainsCloudAudio
        clearCloudTranscriptionRun()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            SessionAudioArchive.deleteManagedRecording(audioFileURL)
            phase = .idle
            terminate(.cancelled)
            return
        }
        if !keepAudio { SessionAudioArchive.deleteManagedRecording(audioFileURL) }
        let transcript = Transcript(
            text: text,
            language: activeLanguage,
            route: activeRoute,
            isFinal: true,
            audioFileURL: keepAudio ? audioFileURL : nil
        )
        phase = .idle
        onFinal?(transcript)
        onFinal = nil
        onPartial = nil
        onTermination = nil
    }

    private func failCloudTranscription(runID: UUID, audioFileURL: URL, error: Error) {
        guard cloudTranscriptionRunID == runID else {
            SessionAudioArchive.deleteManagedRecording(audioFileURL)
            return
        }
        SessionAudioArchive.deleteManagedRecording(audioFileURL)
        clearCloudTranscriptionRun()
        fail(.unavailable("Cloud transcription failed: \(error.localizedDescription)"))
    }

    private func clearCloudTranscriptionRun() {
        cloudStreamingClient?.stop()
        cloudStreamingClient = nil
        cloudPreviewTask?.cancel()
        cloudPreviewTask = nil
        cloudTranscriptionConfiguration = nil
        cloudTranscriptionRunID = nil
        cloudAudioURL = nil
        retainsCloudAudio = false
        usesCloudTranscription = false
    }

    private func startBatchLocalTranscription(
        language: DictationLanguage,
        route: ProviderRoute,
        preferredAudioInputUID: AudioInputDeviceUID?,
        saveAudio: Bool,
        attempt: UUID
    ) async -> Bool {
        await prepareAudioInput(preferredAudioInputUID)
        guard isStartCurrent(attempt) else {
            stopAudioEngine()
            return false
        }
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        do {
            try prepareSessionAudio(enabled: true, inputFormat: format)
            guard let archive = sessionAudioArchive else {
                fail(.unavailable("Audio capture"))
                return false
            }
            let runID = UUID()
            batchTranscriptionRunID = runID
            retainsBatchAudio = saveAudio
            usesBatchFileTranscription = true
            let levelReporter = AudioLevelReporter { [weak self] level in self?.observeAudio(level: level) }

            input.installTap(
                onBus: 0,
                bufferSize: 1_024,
                format: format,
                block: makeArchiveTap(archive: archive, levelReporter: levelReporter)
            )
            audioEngine.prepare()
            try audioEngine.start()
            phase = .listening
            scheduleHandsFreeStopsIfNeeded()
            return true
        } catch {
            guard isStartCurrent(attempt) else { return false }
            stopAudioEngine()
            discardSessionAudio()
            clearBatchLocalTranscriptionRun()
            fail(.unavailable("Audio capture could not start: \(error.localizedDescription)"))
            return false
        }
    }

    private func stopBatchLocalTranscription() {
        guard usesBatchFileTranscription, phase == .listening,
              let runID = batchTranscriptionRunID else { return }
        phase = .processing
        stopAudioEngine()
        cancelHandsFreeTimers()
        let audioFileURL = sessionAudioArchive?.finish()
        sessionAudioArchive = nil
        guard let audioFileURL else {
            clearBatchLocalTranscriptionRun()
            phase = .idle
            terminate(.cancelled)
            return
        }
        batchAudioURL = audioFileURL
        let language = activeLanguage
        let route = activeRoute
        Task { [weak self] in
            do {
                let transcript = try await FileTranscriber.transcribe(
                    fileURL: audioFileURL,
                    language: language,
                    route: route
                )
                self?.finishBatchLocalTranscription(runID: runID, transcript: transcript, audioFileURL: audioFileURL)
            } catch {
                self?.failBatchLocalTranscription(runID: runID, audioFileURL: audioFileURL, error: error)
            }
        }
    }

    private func finishBatchLocalTranscription(runID: UUID, transcript: Transcript, audioFileURL: URL) {
        guard batchTranscriptionRunID == runID else {
            SessionAudioArchive.deleteManagedRecording(audioFileURL)
            return
        }
        let keepAudio = retainsBatchAudio
        clearBatchLocalTranscriptionRun()
        guard !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            SessionAudioArchive.deleteManagedRecording(audioFileURL)
            phase = .idle
            terminate(.cancelled)
            return
        }
        if !keepAudio { SessionAudioArchive.deleteManagedRecording(audioFileURL) }
        var result = transcript
        if keepAudio {
            result = Transcript(
                id: transcript.id,
                createdAt: transcript.createdAt,
                text: transcript.text,
                translatedText: transcript.translatedText,
                translatedLanguage: transcript.translatedLanguage,
                language: transcript.language,
                route: transcript.route,
                isFinal: true,
                audioFileURL: audioFileURL
            )
        }
        phase = .idle
        onFinal?(result)
        onFinal = nil
        onPartial = nil
        onTermination = nil
    }

    private func failBatchLocalTranscription(runID: UUID, audioFileURL: URL, error: Error) {
        guard batchTranscriptionRunID == runID else {
            SessionAudioArchive.deleteManagedRecording(audioFileURL)
            return
        }
        SessionAudioArchive.deleteManagedRecording(audioFileURL)
        clearBatchLocalTranscriptionRun()
        fail(.unavailable("Batch transcription failed: \(error.localizedDescription)"))
    }

    private func clearBatchLocalTranscriptionRun() {
        usesBatchFileTranscription = false
        batchTranscriptionRunID = nil
        retainsBatchAudio = false
        batchAudioURL = nil
    }

    private func stopFluidAudio() {
        guard usesFluidAudio, (phase == .listening || audioEngine.isRunning) else { return }
        guard let runID = fluidAudioRunID, let session = fluidAudioSession else { return }
        phase = .processing
        stopAudioEngine()
        cancelHandsFreeTimers()
        let pump = fluidAudioPump
        Task { [weak self] in
            let terminal = await pump?.closeAndDrain()
            guard let self else { return }
            switch terminal {
            case let .failed(_, _, message):
                await session.reset()
                self.finishFluidAudioRun(runID: runID, result: .failure(SaysoError.unavailable(message)))
            case let .drained(_, dropped) where dropped > 0:
                await session.reset()
                self.finishFluidAudioRun(
                    runID: runID,
                    result: .failure(SaysoError.unavailable("Local audio processing dropped \(dropped) buffers"))
                )
            case .drained, .none:
                do {
                    let text = try await session.finish()
                    await session.reset()
                    self.finishFluidAudioRun(runID: runID, result: .success(text))
                } catch {
                    await session.reset()
                    self.finishFluidAudioRun(runID: runID, result: .failure(error))
                }
            }
        }
    }

    private func stopSherpaPunjabi() {
        guard usesSherpaPunjabi, (phase == .listening || audioEngine.isRunning) else { return }
        guard let runID = sherpaPunjabiRunID, let session = sherpaPunjabiSession else { return }
        phase = .processing
        stopAudioEngine()
        cancelHandsFreeTimers()
        let pump = sherpaPunjabiPump
        Task { [weak self] in
            let terminal = await pump?.closeAndDrain()
            guard let self else { return }
            switch terminal {
            case let .failed(_, _, message):
                await session.reset()
                self.finishSherpaPunjabiRun(runID: runID, result: .failure(SaysoError.unavailable(message)))
            case let .drained(_, dropped) where dropped > 0:
                await session.reset()
                self.finishSherpaPunjabiRun(
                    runID: runID,
                    result: .failure(SaysoError.unavailable("Local audio processing dropped \(dropped) buffers"))
                )
            case .drained, .none:
                do {
                    let text = try await session.finish()
                    await session.reset()
                    self.finishSherpaPunjabiRun(runID: runID, result: .success(text))
                } catch {
                    await session.reset()
                    self.finishSherpaPunjabiRun(runID: runID, result: .failure(error))
                }
            }
        }
    }

    private func finishFluidAudioRun(runID: UUID, result: Result<String, any Error>) {
        guard fluidAudioRunID == runID else { return }
        clearFluidAudioRun(runID: runID)
        switch result {
        case let .success(text):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                discardSessionAudio()
                phase = .idle
                terminate(.cancelled)
            } else {
                finish(text: text, language: activeLanguage, route: activeRoute)
            }
        case let .failure(error):
            fail(.unavailable("Local English transcription ended: \(error.localizedDescription)"))
        }
    }

    private func clearFluidAudioRun(runID: UUID? = nil) {
        guard runID == nil || fluidAudioRunID == runID else { return }
        fluidAudioPump = nil
        fluidAudioSession = nil
        fluidAudioRunID = nil
        usesFluidAudio = false
    }

    private func finishSherpaPunjabiRun(runID: UUID, result: Result<String, any Error>) {
        guard sherpaPunjabiRunID == runID else { return }
        clearSherpaPunjabiRun()
        switch result {
        case let .success(text):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                discardSessionAudio()
                phase = .idle
                terminate(.cancelled)
            } else {
                finish(text: text, language: activeLanguage, route: activeRoute)
            }
        case let .failure(error):
            fail(.unavailable("Local Punjabi transcription ended: \(error.localizedDescription)"))
        }
    }

    private func clearSherpaPunjabiRun() {
        sherpaPunjabiPump = nil
        sherpaPunjabiSession = nil
        sherpaPunjabiRunID = nil
        usesSherpaPunjabi = false
    }

    private func stopAudioEngine() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        releaseAudioInput()
    }

    private func prepareAudioInput(_ preferredDeviceUID: AudioInputDeviceUID?) async {
        if let audioInputLease {
            await audioInputLeaseCoordinator.release(audioInputLease)
        }
        audioInputLease = await audioInputLeaseCoordinator.acquire(preferredDeviceUID: preferredDeviceUID)
        audioEngine = AVAudioEngine()
    }

    private func releaseAudioInput() {
        guard let audioInputLease else { return }
        self.audioInputLease = nil
        Task { [audioInputLeaseCoordinator] in
            await audioInputLeaseCoordinator.release(audioInputLease)
        }
    }

    private func prepareSessionAudio(enabled: Bool, inputFormat: AVAudioFormat) throws {
        discardSessionAudio()
        guard enabled else { return }
        sessionAudioArchive = try SessionAudioArchive(inputFormat: inputFormat)
    }

    private func discardSessionAudio() {
        sessionAudioArchive?.discard()
        sessionAudioArchive = nil
    }

    private func finishAppleAudioCapture() {
        guard let runID = appleRecognitionRun.current else {
            stopAppleAudioCapture()
            discardSessionAudio()
            phase = .idle
            terminate(.cancelled)
            return
        }
        stopAudioEngine()
        recognitionRequest?.endAudio()
        cancelHandsFreeTimers()

        let trimmedPartial = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPartial.isEmpty {
            appleFinalizationTask?.cancel()
            appleFinalizationTask = nil
            finish(text: trimmedPartial, language: activeLanguage, route: activeRoute)
            return
        }

        appleFinalizationTask?.cancel()
        appleFinalizationTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.completeAppleFinalization(runID: runID)
        }
    }

    private func completeAppleFinalization(runID: UUID) {
        guard appleRecognitionRun.isCurrent(runID), phase == .processing else { return }
        if partialText.isEmpty {
            stopAppleAudioCapture()
            discardSessionAudio()
            phase = .idle
            terminate(.cancelled)
        } else {
            finish(text: partialText, language: activeLanguage, route: activeRoute)
        }
    }

    private func stopAppleAudioCapture() {
        stopAudioEngine()
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        cancelHandsFreeTimers()
        appleFinalizationTask?.cancel()
        appleFinalizationTask = nil
        appleRecognitionRun.cancel()
        recognitionTask = nil
        recognitionRequest = nil
    }

    private func finish(text: String, language: DictationLanguage, route: ProviderRoute) {
        guard phase != .idle else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if !usesFluidAudio { stopAppleAudioCapture() }
            discardSessionAudio()
            phase = .idle
            terminate(.cancelled)
            return
        }
        if !usesFluidAudio { stopAppleAudioCapture() }
        let audioFileURL = sessionAudioArchive?.finish()
        sessionAudioArchive = nil
        let transcript = Transcript(
            text: text,
            language: language,
            route: route,
            isFinal: true,
            audioFileURL: audioFileURL
        )
        phase = .idle
        onFinal?(transcript)
        onFinal = nil
        onPartial = nil
        onTermination = nil
    }

    private func fail(_ error: SaysoError) {
        audioLevel = 0
        cancelStartAttempt()
        stopAppleAudioCapture()
        discardSessionAudio()
        if let cloudAudioURL {
            SessionAudioArchive.deleteManagedRecording(cloudAudioURL)
        }
        clearCloudTranscriptionRun()
        if let batchAudioURL {
            SessionAudioArchive.deleteManagedRecording(batchAudioURL)
        }
        clearBatchLocalTranscriptionRun()
        self.error = error
        phase = .failed
        terminate(.failed(error.localizedDescription))
    }

    private func terminate(_ termination: TranscriptionTermination) {
        onTermination?(termination)
        onFinal = nil
        onPartial = nil
        onTermination = nil
    }

    private func isStartCurrent(_ attempt: UUID) -> Bool {
        startGate.isCurrent(attempt)
    }

    private func finishStartAttempt(_ attempt: UUID) {
        startGate.finish(attempt)
        isStarting = startGate.isPending
    }

    private func cancelStartAttempt() {
        startGate.cancel()
        isStarting = false
    }

    private func microphoneAuthorized(attempt: UUID) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard isStartCurrent(attempt) else { return false }
            guard granted else {
                fail(.permissionDenied("Microphone"))
                return false
            }
            return true
        default:
            guard isStartCurrent(attempt) else { return false }
            fail(.permissionDenied("Microphone"))
            return false
        }
    }

    private func speechAuthorized(attempt: UUID) async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        if status == .notDetermined {
            let requested = await withCheckedContinuation { continuation in
                // @Sendable: Apple calls this handler off the main actor (#143).
                SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
            }
            if isStartCurrent(attempt), requested == .authorized { return true }
        }
        guard isStartCurrent(attempt) else { return false }
        fail(.permissionDenied("Speech Recognition"))
        return false
    }
}

@MainActor
public enum FileTranscriber {
    private static let maximumAudioFileBytes = 512 * 1024 * 1024

    static func prefersFluidAudio(
        language: DictationLanguage,
        route: ProviderRoute,
        localModelReady: Bool
    ) -> Bool {
        route == .local && FluidAudioLocalModelManager.supportsCurrentHardware
            && FluidAudioLocalModelManager.supportsNativeModel(for: language) && localModelReady
    }

    static func prefersSherpaPunjabi(
        language: DictationLanguage,
        route: ProviderRoute,
        localModelReady: Bool
    ) -> Bool {
        route == .local && language == .punjabi && localModelReady
    }

    public static func transcribe(
        fileURL: URL,
        language: DictationLanguage,
        route: ProviderRoute
    ) async throws -> Transcript {
        try Task.checkCancellation()
        guard route != .byok else {
            throw SaysoError.unavailable("Cloud file transcription requires provider configuration")
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw SaysoError.invalidAction("Audio file was not found")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let size = attributes[.size] as? NSNumber, size.intValue > maximumAudioFileBytes {
            throw SaysoError.invalidAction("Audio file exceeds \(maximumAudioFileBytes) bytes")
        }
        let sherpaPunjabiModel = SherpaPunjabiModelManager()
        if route == .local, language == .punjabi {
            guard sherpaPunjabiModel.state.isInstalled else {
                throw SaysoError.unavailable("Download the local Punjabi model before dictating.")
            }
            return try await transcribeWithSherpaPunjabi(
                fileURL: fileURL,
                language: language,
                route: route,
                model: sherpaPunjabiModel
            )
        }
        if route == .local, language != .automatic, !FluidAudioLocalModelManager.supportsNativeModel(for: language) {
            throw SaysoError.unavailable("On-device recognition is unavailable for \(language.displayName)")
        }
        let localModel = FluidAudioLocalModelManager()
        if LocalBatchEngine.choose(route: route, language: language, parakeetV3Installed: ParakeetV3Transcriber.isInstalled) == .parakeetV3,
           let text = try await LocalBatchEngine.attempt({ @Sendable in
               try await ParakeetV3Transcriber.shared.transcribe(fileURL: fileURL)
           }) {
            return Transcript(text: text, language: language, route: route, isFinal: true)
        }
        if prefersFluidAudio(language: language, route: route, localModelReady: localModel.isInstalled(for: language)) {
            return try await transcribeWithFluidAudio(fileURL: fileURL, language: language, route: route, model: localModel)
        }
        let authorization = SFSpeechRecognizer.authorizationStatus()
        guard authorization == .authorized else { throw SaysoError.permissionDenied("Speech Recognition") }
        let locale = Locale(identifier: language.localeIdentifier ?? Locale.current.identifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SaysoError.unavailable("Speech recognizer for \(language.displayName)")
        }
        guard route != .local || recognizer.supportsOnDeviceRecognition else {
            throw SaysoError.unavailable("On-device recognition is unavailable for \(language.displayName)")
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = route == .local
        let completion = FileRecognitionCompletion()
        let timeoutSeconds = fileTranscriptionTimeout(for: fileURL)
        let timeout = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            completion.resume(
                throwing: SaysoError.unavailable("File transcription timed out. Try a shorter recording."),
                cancellingTask: true
            )
        }
        defer { timeout.cancel() }
        let text: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion.setContinuation(continuation)
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        completion.resume(returning: result.bestTranscription.formattedString)
                    } else if let error {
                        completion.resume(throwing: error)
                    }
                }
                completion.setTask(task)
            }
        } onCancel: {
            completion.resume(throwing: CancellationError(), cancellingTask: true)
        }
        return Transcript(text: text, language: language, route: route, isFinal: true)
    }

    private static func fileTranscriptionTimeout(for fileURL: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: fileURL),
              file.processingFormat.sampleRate > 0 else { return 120 }
        let duration = Double(file.length) / file.processingFormat.sampleRate
        return max(120, duration * 4 + 60)
    }

    private static func transcribeWithFluidAudio(
        fileURL: URL,
        language: DictationLanguage,
        route: ProviderRoute,
        model: FluidAudioLocalModelManager
    ) async throws -> Transcript {
        let session = try await model.makeReadySession(for: language)
        do {
            let file = try AVAudioFile(forReading: fileURL)
            let chunkFrames = AVAudioFrameCount(max(1_024, Int(file.processingFormat.sampleRate / 5)))
            while file.framePosition < file.length {
                try Task.checkCancellation()
                let remaining = file.length - file.framePosition
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: min(chunkFrames, AVAudioFrameCount(remaining))
                ) else {
                    throw SaysoError.unavailable("Audio buffer")
                }
                try file.read(into: buffer)
                if buffer.frameLength > 0 {
                    _ = try await session.process(audioBuffer: buffer)
                }
            }
            let text = try await session.finish()
            await session.reset()
            return Transcript(text: text, language: language, route: route, isFinal: true)
        } catch {
            await session.reset()
            throw error
        }
    }

    private static func transcribeWithSherpaPunjabi(
        fileURL: URL,
        language: DictationLanguage,
        route: ProviderRoute,
        model: SherpaPunjabiModelManager
    ) async throws -> Transcript {
        let session = try model.makeReadySession(for: language)
        do {
            let file = try AVAudioFile(forReading: fileURL)
            let chunkFrames = AVAudioFrameCount(max(1_024, Int(file.processingFormat.sampleRate / 5)))
            while file.framePosition < file.length {
                try Task.checkCancellation()
                let remaining = file.length - file.framePosition
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: min(chunkFrames, AVAudioFrameCount(remaining))
                ) else {
                    throw SaysoError.unavailable("Audio buffer")
                }
                try file.read(into: buffer)
                try await session.append(audioBuffer: buffer)
            }
            let text = try await session.finish()
            await session.reset()
            return Transcript(text: text, language: language, route: route, isFinal: true)
        } catch {
            await session.reset()
            throw error
        }
    }
}

private final class FileRecognitionCompletion: @unchecked Sendable {
    private let lock = NSLock()
    var task: SFSpeechRecognitionTask?
    private var continuation: CheckedContinuation<String, Error>?
    private var result: Result<String, Error>?

    func setContinuation(_ continuation: CheckedContinuation<String, Error>) {
        lock.lock()
        let result = result
        if result == nil { self.continuation = continuation }
        lock.unlock()
        if let result { continuation.resume(with: result) }
    }

    func setTask(_ task: SFSpeechRecognitionTask) {
        lock.lock()
        let shouldCancel = result != nil
        if !shouldCancel { self.task = task }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func resume(returning text: String) {
        complete(.success(text), cancellingTask: false)
    }

    func resume(throwing error: Error, cancellingTask: Bool = false) {
        complete(.failure(error), cancellingTask: cancellingTask)
    }

    private func complete(
        _ result: Result<String, Error>,
        cancellingTask: Bool
    ) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        let task = self.task
        self.task = nil
        lock.unlock()
        if cancellingTask { task?.cancel() }
        continuation?.resume(with: result)
    }
}
