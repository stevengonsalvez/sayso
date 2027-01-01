import ApplicationServices
import Foundation
import Testing
@testable import SaysoCore

@Test func hardGateLanguagesHaveStableLocales() {
    #expect(DictationLanguage.english.localeIdentifier == "en-GB")
    #expect(DictationLanguage.hindi.localeIdentifier == "hi-IN")
    #expect(DictationLanguage.tamil.localeIdentifier == "ta-IN")
    #expect(DictationLanguage.malayalam.localeIdentifier == "ml-IN")
    #expect(DictationLanguage.telugu.localeIdentifier == "te-IN")
    #expect(DictationLanguage.kannada.localeIdentifier == "kn-IN")
}

@Test func allConfiguredSpeechRoutesAreSelectable() {
    #expect(ProviderRoute.dictationRoutes == [.local, .appleSpeech, .byok])
    #expect(ProviderRoute.byok.supportsDictation)
}

@Test @MainActor func genericFileTranscriptionRejectsUnconfiguredBYOK() async {
    await #expect(throws: SaysoError.self) {
        try await FileTranscriber.transcribe(
            fileURL: URL(fileURLWithPath: "/tmp/missing-sayso-audio.m4a"),
            language: .english,
            route: .byok
        )
    }
}

@Test func settingsMigrationDefaultsMissingDictationProfile() throws {
    let legacy = Data("{\"mode\":\"control\",\"language\":\"en-GB\"}".utf8)
    let settings = try JSONDecoder().decode(SaysoSettings.self, from: legacy)

    #expect(settings.mode == .control)
    #expect(settings.language == .english)
    #expect(settings.dictationProfile == .default)
    #expect(!settings.voiceEditCloudConsent)
    #expect(settings.byokTranscriptionModel == "gpt-4o-mini-transcribe")
    #expect(settings.byokRewriteModel == "gpt-6-luna")
    #expect(settings.byokTranslationModel == "gpt-6-luna")
    #expect(!settings.legacyLexiconMigrated)
    #expect(!settings.autoCorrectionsEnabled)
    #expect(settings.autoCorrectionsPromotionThreshold == 3)
    #expect(!settings.cleanupEnabled)
    #expect(!settings.cloudCleanupEnabled)
    #expect(settings.byokCleanupModel == "openai/gpt-oss-20b")
    #expect(settings.speechLanguage == .english)
    #expect(settings.speechVoiceIdentifier == nil)
    #expect(settings.speechRate == 0.5)
    #expect(settings.dictationProfileOverrides.isEmpty)
    #expect(!settings.livePartialInsertion)
    #expect(settings.transcriptionExecutionMode == .streaming)
    #expect(!settings.handsFreeContinuous)
    #expect(settings.handsFreeSilenceSeconds == 1.2)
    #expect(settings.handsFreeMaximumDurationSeconds == 900)
    #expect(settings.handsFreeMaximumSessionDurationSeconds == 900)

    let appProfile = DictationProfile(id: "mail", name: "Mail", capitalizesSentences: true)
    var profileSettings = SaysoSettings()
    profileSettings.dictationProfile = .init(id: "default", name: "Default")
    profileSettings.dictationProfileOverrides = [
        .init(bundleIdentifier: "com.apple.mail", profile: appProfile),
    ]
    #expect(profileSettings.resolvedDictationProfile(forBundleIdentifier: "COM.APPLE.MAIL") == appProfile)
    #expect(profileSettings.resolvedDictationProfile(forBundleIdentifier: "com.apple.notes") == profileSettings.dictationProfile)

    let translatedLegacy = Data("{\"outputLanguage\":\"hi-IN\",\"speechRate\":0.9}".utf8)
    let migrated = try JSONDecoder().decode(SaysoSettings.self, from: translatedLegacy)
    #expect(migrated.speechLanguage == .hindi)
    #expect(migrated.speechRate == 0.6)

    let automaticSpeech = Data("{\"speechLanguage\":\"automatic\"}".utf8)
    #expect(try JSONDecoder().decode(SaysoSettings.self, from: automaticSpeech).speechLanguage == .english)

    let invalidSilence = Data("{\"handsFreeSilenceSeconds\":10}".utf8)
    #expect(try JSONDecoder().decode(SaysoSettings.self, from: invalidSilence).handsFreeSilenceSeconds == 5)

    let invalidMaximum = Data("{\"handsFreeMaximumDurationSeconds\":4000}".utf8)
    #expect(try JSONDecoder().decode(SaysoSettings.self, from: invalidMaximum).handsFreeMaximumDurationSeconds == 3_600)

    let invalidSessionMaximum = Data("{\"handsFreeMaximumSessionDurationSeconds\":10}".utf8)
    #expect(try JSONDecoder().decode(SaysoSettings.self, from: invalidSessionMaximum).handsFreeMaximumSessionDurationSeconds == 30)
}

@Test func autoCorrectionsRemainOptInAcrossOlderSettingsAndRoundTrip() throws {
    #expect(!SaysoSettings().autoCorrectionsEnabled)
    let older = Data("{\"mode\":\"dictation\"}".utf8)
    #expect(!(try JSONDecoder().decode(SaysoSettings.self, from: older)).autoCorrectionsEnabled)

    var enabled = SaysoSettings()
    enabled.autoCorrectionsEnabled = true
    let saved = try JSONEncoder().encode(enabled)
    #expect(try JSONDecoder().decode(SaysoSettings.self, from: saved).autoCorrectionsEnabled)
}

@Test func firstRunMigratesAutomaticLanguageToEnglish() {
    var settings = SaysoSettings()
    settings.language = .automatic
    settings.applyFirstRunDefaults()
    #expect(settings.language == .english)

    settings.onboardingCompleted = true
    settings.language = .automatic
    settings.applyFirstRunDefaults()
    #expect(settings.language == .automatic)
}

@Test func permissionRequestsOpenTheirExactPrivacyPanes() {
    #expect(PermissionKind.microphone.settingsURL.absoluteString.contains("Privacy_Microphone"))
    #expect(PermissionKind.speechRecognition.settingsURL.absoluteString.contains("Privacy_SpeechRecognition"))
    #expect(PermissionKind.accessibility.settingsURL.absoluteString.contains("Privacy_Accessibility"))
    #expect(PermissionKind.inputMonitoring.settingsURL.absoluteString.contains("Privacy_ListenEvent"))
}

@Test func onboardingReadinessRequiresSelectedEngineAndPermissions() {
    #expect(!OnboardingReadiness.engineIsReady(
        route: .local, language: .automatic, hasLocalModel: true, routeConsentGranted: false
    ))
    #expect(OnboardingReadiness.engineIsReady(
        route: .local, language: .english, hasLocalModel: true, routeConsentGranted: false
    ))
    #expect(!OnboardingReadiness.engineIsReady(
        route: .appleSpeech, language: .english, hasLocalModel: false, routeConsentGranted: false
    ))
    #expect(OnboardingReadiness.engineIsReady(
        route: .appleSpeech, language: .english, hasLocalModel: false, routeConsentGranted: true
    ))
    #expect(!OnboardingReadiness.engineIsReady(
        route: .byok, language: .english, hasLocalModel: false, routeConsentGranted: false, byokConfigured: false
    ))
    #expect(!OnboardingReadiness.engineIsReady(
        route: .byok, language: .english, hasLocalModel: false, routeConsentGranted: true, byokConfigured: false
    ))
    #expect(!OnboardingReadiness.engineIsReady(
        route: .byok, language: .english, hasLocalModel: false, routeConsentGranted: false, byokConfigured: true
    ))
    #expect(OnboardingReadiness.engineIsReady(
        route: .byok, language: .english, hasLocalModel: false, routeConsentGranted: true, byokConfigured: true
    ))
    #expect(OnboardingReadiness.hasRequiredPermissions(
        route: .local, microphoneGranted: true, speechRecognitionGranted: false
    ))
    #expect(!OnboardingReadiness.hasRequiredPermissions(
        route: .appleSpeech, microphoneGranted: true, speechRecognitionGranted: false
    ))
    #expect(OnboardingReadiness.hasRequiredPermissions(
        route: .appleSpeech, microphoneGranted: true, speechRecognitionGranted: true
    ))
    #expect(OnboardingReadiness.hasRequiredPermissions(
        route: .byok, microphoneGranted: true, speechRecognitionGranted: false
    ))
    #expect(!OnboardingReadiness.hasRequiredPermissions(
        route: .byok, microphoneGranted: false, speechRecognitionGranted: true
    ))
}

@Test func byokConfigurationValidationEnforcesHTTPSModelAndKey() {
    #expect(OnboardingReadiness.isBYOKConfigured(
        baseURLString: "https://api.openai.com/v1", transcriptionModel: "gpt-4o-mini-transcribe", hasAPIKey: true
    ))
    #expect(OnboardingReadiness.isBYOKConfigured(
        baseURLString: "http://localhost:8080/v1", transcriptionModel: "whisper-1", hasAPIKey: true
    ))
    #expect(OnboardingReadiness.isBYOKConfigured(
        baseURLString: "http://127.0.0.1:11434/v1", transcriptionModel: "whisper-1", hasAPIKey: true
    ))
    #expect(!OnboardingReadiness.isBYOKConfigured(
        baseURLString: "http://insecure-api.example.com/v1", transcriptionModel: "whisper-1", hasAPIKey: true
    ))
    #expect(!OnboardingReadiness.isBYOKConfigured(
        baseURLString: "https://api.openai.com/v1", transcriptionModel: "   ", hasAPIKey: true
    ))
    #expect(!OnboardingReadiness.isBYOKConfigured(
        baseURLString: "https://api.openai.com/v1", transcriptionModel: "whisper-1", hasAPIKey: false
    ))
    #expect(!OnboardingReadiness.isBYOKConfigured(
        baseURLString: "https://", transcriptionModel: "whisper-1", hasAPIKey: true
    ))
    #expect(!OnboardingReadiness.isBYOKConfigured(
        baseURLString: "https:foo", transcriptionModel: "whisper-1", hasAPIKey: true
    ))
    #expect(!OnboardingReadiness.isBYOKConfigured(
        baseURLString: "invalid-url", transcriptionModel: "whisper-1", hasAPIKey: true
    ))
}

/// Set by `Scripts/with-test-keychain.py` to a disposable keychain. Without it this test is skipped, so a
/// plain `swift test` never reaches the user's own keychain.
private let testKeychainPath = ProcessInfo.processInfo.environment["SAYSO_TEST_KEYCHAIN"]

@Test(.enabled(if: testKeychainPath != nil)) func byokKeychainSecretStoreStoresAndRemovesKeys() throws {
    let store = try KeychainSecretStore(
        service: "ai.sayso.notch.test.\(UUID().uuidString)",
        keychainPath: try #require(testKeychainPath)
    )
    let account = "test-byok-api-key"

    defer { store.remove(named: account) }

    #expect(store.secret(named: account) == nil)
    try store.store("sk-test-secret-key-123", named: account)
    #expect(store.secret(named: account) == "sk-test-secret-key-123")
    try store.store("sk-test-secret-key-456", named: account)
    #expect(store.secret(named: account) == "sk-test-secret-key-456")
    store.remove(named: account)
    #expect(store.secret(named: account) == nil)
}

@Test func routeSpecificConsentIndependence() {
    var settings = SaysoSettings()
    #expect(settings.hasConsent(for: .local) == true)
    #expect(settings.hasConsent(for: .appleSpeech) == false)
    #expect(settings.hasConsent(for: .byok) == false)

    settings.cloudConsentGranted = true
    #expect(settings.hasConsent(for: .appleSpeech) == true)
    #expect(settings.hasConsent(for: .byok) == false)

    settings.byokConsentGranted = true
    #expect(settings.hasConsent(for: .byok) == true)

    // Route changes preserve both consent flags independently
    settings.route = .byok
    #expect(settings.cloudConsentGranted == true)
    #expect(settings.byokConsentGranted == true)
    settings.route = .local
    #expect(settings.cloudConsentGranted == true)
    #expect(settings.byokConsentGranted == true)
}

@Test func profileModelOverridesApplyToResolvedSettings() {
    var settings = SaysoSettings()
    settings.byokTranscriptionModel = "global-transcribe"
    settings.byokCleanupModel = "global-cleanup"

    let profile = DictationProfile(
        name: "Coding",
        transcriptionModelOverride: "whisper-large-v3",
        cleanupModelOverride: "gpt-4o",
        cleanupDirectives: ["Keep code snippets raw"]
    )
    settings.dictationProfileOverrides = [
        .init(bundleIdentifier: "com.apple.dt.Xcode", profile: profile)
    ]

    let resolved = settings.resolvedDictationSettings(forBundleIdentifier: "com.apple.dt.Xcode")
    #expect(resolved.byokTranscriptionModel == "whisper-large-v3")
    #expect(resolved.byokCleanupModel == "gpt-4o")
    #expect(resolved.dictationProfile.cleanupDirectives == ["Keep code snippets raw"])

    // Fallback retains global settings
    let fallback = settings.resolvedDictationSettings(forBundleIdentifier: "com.apple.Safari")
    #expect(fallback.byokTranscriptionModel == "global-transcribe")
    #expect(fallback.byokCleanupModel == "global-cleanup")
}

@Test func legacyDictationProfileDecodingWithoutModelOverrides() throws {
    let legacyJSON = """
    {
        "id": "test-id",
        "name": "Legacy",
        "corrections": [],
        "normalizesWhitespace": true,
        "capitalizesSentences": false
    }
    """.data(using: .utf8)!

    let decoded = try JSONDecoder().decode(DictationProfile.self, from: legacyJSON)
    #expect(decoded.id == "test-id")
    #expect(decoded.name == "Legacy")
    #expect(decoded.transcriptionModelOverride == nil)
    #expect(decoded.cleanupModelOverride == nil)
    #expect(decoded.cleanupDirectives == [])
}

@Test func legacySettingsDecodingCarriesCloudConsentToByokWhenMissing() throws {
    let legacyJSON = """
    {
        "cloudConsentGranted": true
    }
    """.data(using: .utf8)!

    let decoded = try JSONDecoder().decode(SaysoSettings.self, from: legacyJSON)
    #expect(decoded.cloudConsentGranted == true)
    #expect(decoded.byokConsentGranted == true)

    let emptyJSON = "{}".data(using: .utf8)!
    let defaultDecoded = try JSONDecoder().decode(SaysoSettings.self, from: emptyJSON)
    #expect(defaultDecoded.cloudConsentGranted == false)
    #expect(defaultDecoded.byokConsentGranted == false)
}

@Test func whitespaceOnlyProfileModelOverrideIsIgnored() {
    var settings = SaysoSettings()
    settings.byokTranscriptionModel = "global-transcribe"
    settings.byokCleanupModel = "global-cleanup"

    let profile = DictationProfile(
        name: "Whitespace",
        transcriptionModelOverride: "   \n  ",
        cleanupModelOverride: " \t "
    )
    settings.dictationProfileOverrides = [
        .init(bundleIdentifier: "com.apple.dt.Xcode", profile: profile)
    ]

    let resolved = settings.resolvedDictationSettings(forBundleIdentifier: "com.apple.dt.Xcode")
    #expect(resolved.byokTranscriptionModel == "global-transcribe")
    #expect(resolved.byokCleanupModel == "global-cleanup")
}

@Test @MainActor func byokRouteExemptFromSpeechRecognition() {
    let transcriber = LiveTranscriber(
        fluidAudioModels: FluidAudioLocalModelManager(),
        sherpaPunjabiModels: SherpaPunjabiModelManager()
    )
    #expect(!transcriber.requiresSpeechRecognition(language: .english, route: .byok))
    #expect(!transcriber.requiresSpeechRecognition(language: .hindi, route: .byok))
}

@Test func lexiconCorrectionsApplyBeforeOutput() {
    #expect(LexiconCorrections.apply("Ship say so", replacements: ["say so": "Sayso"]) == "Ship Sayso")
}

@Test func selectedTextEditAnchorRequiresExactUTF16Selection() throws {
    let value = "Hi 👋 Stevie"
    let location = "Hi 👋 ".utf16.count
    let range = TextUTF16Range(location: location, length: "Stevie".utf16.count)
    let anchor = try #require(SelectedTextEditAnchor(value: value, range: range))

    #expect(anchor.selectedText == "Stevie")
    #expect(anchor.stillMatches(value: value, range: range))
    #expect(!anchor.stillMatches(value: value, range: .init(location: 0, length: "Stevie".utf16.count)))
    #expect(!anchor.stillMatches(value: "Hi 👋 Steven", range: range))
    #expect(anchor.replacing(with: "team", in: value) == "Hi 👋 team")
    #expect(anchor.replacing(with: "team", in: "Yo 👋 Stevie") == "Yo 👋 team")
    #expect(SelectedTextEditAnchor(value: value, range: .init(location: location, length: 0)) == nil)
    #expect(SelectedTextEditAnchor(value: value, range: .init(location: value.utf16.count, length: 1)) == nil)
    #expect(SelectedTextEditAnchor(value: value, range: .init(location: 4, length: 1)) == nil)

    let decomposed = "Cafe\u{301}"
    let accent = try #require(SelectedTextEditAnchor(
        value: decomposed,
        range: .init(location: "Caf".utf16.count, length: "e\u{301}".utf16.count)
    ))
    #expect(accent.selectedText == "e\u{301}")
    #expect(accent.replacing(with: "é", in: decomposed) == "Café")

    let flag = "A 🇮🇳 B"
    let flagRange = TextUTF16Range(location: "A ".utf16.count, length: "🇮🇳".utf16.count)
    let flagAnchor = try #require(SelectedTextEditAnchor(value: flag, range: flagRange))
    #expect(flagAnchor.selectedText == "🇮🇳")
    #expect(flagAnchor.replacing(with: "🇬🇧", in: flag) == "A 🇬🇧 B")
}

@Test func selectedTextEditUnverifiedWriteDoesNotAskForPaste() {
    #expect(SelectedTextEdit.ApplyResult.replacementUnverified.userMessage.contains("copied to clipboard") == false)
}

@Test func providerEndpointsRequireHTTPSOutsideLocalhost() throws {
    #expect(ProviderEndpointPolicy.allows(try #require(URL(string: "https://api.example.com/v1"))))
    #expect(ProviderEndpointPolicy.allows(try #require(URL(string: "http://localhost:11434/v1"))))
    #expect(ProviderEndpointPolicy.allows(try #require(URL(string: "http://[::1]:11434/v1"))))
    #expect(!ProviderEndpointPolicy.allows(try #require(URL(string: "http://api.example.com/v1"))))
}

@Test func lexiconCorrectionsPreferLongestPhrase() {
    #expect(
        LexiconCorrections.apply(
            "say so say",
            replacements: ["say": "SAY", "say so": "Sayso"]
        ) == "Sayso SAY"
    )
}

@Test func voiceEditsRequireExactCommandShape() {
    #expect(VoiceEdits.apply("Sayso replace world with Stevie", to: "Hello world") == "Hello Stevie")
    #expect(VoiceEdits.apply("Sayso delete world", to: "Hello world") == "Hello")
    #expect(VoiceEdits.apply("replace world", to: "Hello world") == nil)
}

@Test func voiceEditsApplyEveryExactTargetAndRejectMissingTargets() {
    #expect(
        VoiceEdits.outcome("Sayso replace world with Stevie", to: "world world")
            == .applied("Stevie Stevie")
    )
    #expect(
        VoiceEdits.outcome("Sayso delete missing", to: "Hello world")
            == .targetNotFound
    )
}

@Test func voiceEditsMatchWholeTokensOnly() {
    #expect(VoiceEdits.outcome("Sayso delete cat", to: "concatenate cat cat") == .applied("concatenate"))
    #expect(VoiceEdits.outcome("Sayso delete cat", to: "one cat two cat three") == .applied("one two three"))
    #expect(VoiceEdits.outcome("Sayso delete cat", to: "concatenate") == .targetNotFound)
    #expect(VoiceEdits.outcome("Sayso replace art with craft", to: "start art artful art") == .applied("start craft artful craft"))
    #expect(VoiceEdits.outcome("Sayso replace new york with Delhi", to: "I love New York.") == .applied("I love Delhi."))
    #expect(VoiceEdits.outcome("Sayso delete world", to: "world's end") == .targetNotFound)
    #expect(VoiceEdits.outcome("Sayso delete world", to: "world’s end") == .targetNotFound)
    #expect(VoiceEdits.outcome("Sayso delete very", to: "a very good day") == .applied("a good day"))
    #expect(VoiceEdits.outcome("Sayso delete Hello", to: "Hello world") == .applied("world"))
    #expect(VoiceEdits.outcome("Sayso delete world", to: "Hello world.") == .applied("Hello."))
}

@Test func textOutputTargetIdentityAllowsCapturedAppFallbackWithoutAXFocus() {
    let start = Date(timeIntervalSinceReferenceDate: 123)
    let captured = TextOutputTargetIdentity(
        processIdentifier: 42,
        bundleIdentifier: "ai.sayso.target",
        launchDate: start,
        processStartTime: nil
    )
    let reusedProcess = TextOutputTargetIdentity(
        processIdentifier: 42,
        bundleIdentifier: "ai.sayso.reused",
        launchDate: start,
        processStartTime: nil
    )
    let missingBundle = TextOutputTargetIdentity(
        processIdentifier: 42,
        bundleIdentifier: nil,
        launchDate: start,
        processStartTime: nil
    )
    let missingLaunchDate = TextOutputTargetIdentity(
        processIdentifier: 42,
        bundleIdentifier: "ai.sayso.target",
        launchDate: nil,
        processStartTime: nil
    )

    #expect(captured.matches(captured))
    #expect(captured.allowsDelivery(to: captured, isFrontmost: true, capturedFieldOwnsFocus: true))
    #expect(captured.allowsDelivery(to: captured, isFrontmost: true, capturedFieldOwnsFocus: nil))
    #expect(!captured.allowsDelivery(to: reusedProcess, isFrontmost: true, capturedFieldOwnsFocus: nil))
    #expect(!missingBundle.allowsDelivery(to: missingBundle, isFrontmost: true, capturedFieldOwnsFocus: nil))
    #expect(!missingLaunchDate.allowsDelivery(to: missingLaunchDate, isFrontmost: true, capturedFieldOwnsFocus: nil))
    #expect(captured.allowsDelivery(to: captured, isFrontmost: false, capturedFieldOwnsFocus: true))
    #expect(captured.allowsDelivery(to: captured, isFrontmost: false, capturedFieldOwnsFocus: nil))
    #expect(captured.allowsDelivery(to: captured, isFrontmost: true, capturedFieldOwnsFocus: false))
    #expect(!captured.allowsDelivery(to: captured, isFrontmost: false, capturedFieldOwnsFocus: false))
    #expect(
        !captured.matches(reusedProcess)
    )
    #expect(
        !captured.matches(.init(
            processIdentifier: 42,
            bundleIdentifier: "ai.sayso.target",
            launchDate: start.addingTimeInterval(1),
            processStartTime: nil
        ))
    )
}

@Test func textOutputTargetIdentityMatchesNilLaunchDatesOnlyWithAProcessStartTime() {
    let start = Date(timeIntervalSinceReferenceDate: 123)
    let started = Date(timeIntervalSinceReferenceDate: 456)
    let restarted = Date(timeIntervalSinceReferenceDate: 789)
    let identity: (pid_t, String?, Date?, Date?) -> TextOutputTargetIdentity = {
        TextOutputTargetIdentity(
            processIdentifier: $0,
            bundleIdentifier: $1,
            launchDate: $2,
            processStartTime: $3
        )
    }
    let captured = identity(42, "com.apple.finder", nil, started)

    #expect(captured.matches(identity(42, "com.apple.finder", nil, started)))
    #expect(!captured.matches(identity(42, "com.apple.finder", nil, restarted)), "same pid, different process start: pid reuse")
    #expect(!captured.matches(identity(42, "com.apple.finder", nil, nil)))
    #expect(!identity(42, "com.apple.finder", nil, nil).matches(captured))
    #expect(!captured.matches(identity(42, "com.apple.finder", start, started)))
    #expect(!identity(42, "com.apple.finder", start, started).matches(captured))
    #expect(identity(42, "com.apple.finder", start, nil).matches(identity(42, "com.apple.finder", start, nil)))
    #expect(identity(42, "com.apple.finder", start, started).matches(identity(42, "com.apple.finder", start, restarted)), "a launch date on both sides decides")
    #expect(!identity(42, "com.apple.finder", start, nil).matches(identity(42, "com.apple.finder", start.addingTimeInterval(1), nil)))
    #expect(!captured.matches(identity(43, "com.apple.finder", nil, started)))
    #expect(!captured.matches(identity(42, "ai.sayso.other", nil, started)))
    let noBundle = TextOutputTargetIdentity(processIdentifier: 42, bundleIdentifier: nil, launchDate: nil, processStartTime: started)
    #expect(!noBundle.matches(noBundle), "a missing bundle id never matches, even with equal start times")
}

@Test func processStartTimeIsStableAndReadableForTheCurrentProcessAndNilForAnImpossiblePid() {
    let pid = ProcessInfo.processInfo.processIdentifier
    #expect(TextOutputTargetIdentity.processStartTime(of: pid) != nil)
    #expect(TextOutputTargetIdentity.processStartTime(of: pid) == TextOutputTargetIdentity.processStartTime(of: pid))
    #expect(TextOutputTargetIdentity.processStartTime(of: 2_147_483_000) == nil)
}

@Test func appPasteFallbackAllowsOnlyExplicitMissingAXFocus() {
    #expect(AppPasteFocusPolicy.allowsFallback(for: .noValue))
    #expect(AppPasteFocusPolicy.allowsFallback(for: .attributeUnsupported))
    #expect(!AppPasteFocusPolicy.allowsFallback(for: .apiDisabled))
    #expect(!AppPasteFocusPolicy.allowsFallback(for: .cannotComplete))

    #expect(AppPasteFocusPolicy.allowsDelivery(hasCurrentElement: false, isProtected: false, lookupAllowsFallback: true))
    #expect(!AppPasteFocusPolicy.allowsDelivery(hasCurrentElement: false, isProtected: false, lookupAllowsFallback: false))
    #expect(AppPasteFocusPolicy.allowsDelivery(hasCurrentElement: true, isProtected: false, lookupAllowsFallback: false))
    #expect(!AppPasteFocusPolicy.allowsDelivery(hasCurrentElement: true, isProtected: true, lookupAllowsFallback: false))
}

@MainActor
@Test func deniedAccessibilityExplainsOnlyAutomaticClipboardFallback() {
    let copied = TextOutput.DeliveryResult.delivered(.clipboard)
    let blocked = copied.checkingInsertionAccess(autoInsert: true, trusted: false)
    #expect(blocked == .pasteFailed(.accessibilityRequired))
    #expect(TextOutput.PasteFailure.accessibilityRequired.fallbackDelivery == .clipboard)
    #expect(TextOutput.PasteFailure.accessibilityRequired.userMessage.contains("Grant Accessibility"))
    #expect(copied.checkingInsertionAccess(autoInsert: false, trusted: false) == copied)
    #expect(copied.checkingInsertionAccess(autoInsert: true, trusted: true) == copied)
    for result in [TextOutput.DeliveryResult.delivered(.directInsertion), .delivered(.pidPaste), .pasteFailed(.clipboardUnavailable)] {
        #expect(result.checkingInsertionAccess(autoInsert: true, trusted: false) == result)
    }
}

@Test func clipboardRestorePreservesUserChangesAndCoalescesOwnedPastes() {
    #expect(ClipboardRestorePolicy.ownsPasteboard(expectedChangeCount: 8, currentChangeCount: 8))
    #expect(!ClipboardRestorePolicy.ownsPasteboard(expectedChangeCount: 8, currentChangeCount: 9))
}

@MainActor
@Test func pasteFailureMessagesMatchVerifiedClipboardOutcomes() {
    let retained = TextOutput.PasteFailure.finalTextCopiedToClipboard
    #expect(retained.fallbackDelivery == .clipboard)
    #expect(retained.userMessage == "Could not paste final text. Final text copied to clipboard.")

    let restored = TextOutput.PasteFailure.clipboardRestored
    #expect(restored.fallbackDelivery == nil)
    #expect(restored.userMessage == "Could not paste final text. Clipboard was restored.")

    let changed = TextOutput.PasteFailure.clipboardChangedBeforeRestore
    #expect(changed.fallbackDelivery == nil)
    #expect(changed.userMessage == "Could not paste final text. Clipboard changed before Sayso could restore it.")

    let restoreFailed = TextOutput.PasteFailure.clipboardRestoreFailed
    #expect(restoreFailed.fallbackDelivery == nil)
    #expect(restoreFailed.userMessage == "Could not paste final text. Clipboard could not be restored.")

    let unavailable = TextOutput.PasteFailure.clipboardUnavailable
    #expect(unavailable.fallbackDelivery == nil)
    #expect(unavailable.userMessage == "Could not paste final text or copy it to the clipboard.")
}

@Test func historyInsightsCountWordsAndDays() {
    let entries = [Transcript(text: "two words", language: .english, route: .local, isFinal: true)]
    #expect(HistoryInsights.make(from: entries).words == 2)
    #expect(HistoryInsights.make(from: entries).activeDays == 1)
}

@Test func historyClearRemovesPersistedEntries() async {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = HistoryStore(fileURL: file)
    await store.append(Transcript(text: "private note", language: .english, route: .local, isFinal: true))
    #expect(await store.all().count == 1)
    await store.clear()
    #expect(await store.all().isEmpty)
}

@Test func historyExportUsesTranslatedText() async {
    let store = HistoryStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    await store.append(Transcript(text: "hello", translatedText: "नमस्ते", language: .english, route: .local, isFinal: true))
    #expect(await store.plainTextExport().contains("नमस्ते"))
}

@Test func transcriptSpokenLanguageMatchesDisplayedText() {
    let original = Transcript(text: "hello", language: .english, route: .local, isFinal: true)
    let translated = Transcript(
        text: "hello", translatedText: "नमस्ते", translatedLanguage: .hindi,
        language: .english, route: .local, isFinal: true
    )
    let legacyTranslation = Transcript(text: "hello", translatedText: "नमस्ते", language: .english, route: .local, isFinal: true)
    #expect(original.spokenLanguage(outputLanguage: .hindi) == .english)
    #expect(translated.spokenLanguage(outputLanguage: .tamil) == .hindi)
    #expect(legacyTranslation.spokenLanguage(outputLanguage: .hindi) == .hindi)
}

@Test func historyExportFallsBackFromWhitespaceTranslation() async {
    let store = HistoryStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    await store.append(Transcript(text: "hello", translatedText: "   ", language: .english, route: .local, isFinal: true))
    #expect(await store.plainTextExport().contains("hello"))
}

@Test func controlRejectsLowConfidence() {
    let step = ControlPlanStep(
        action: .scroll(lines: 1, expectedFingerprint: "target"), confidence: 0.59, reason: "uncertain target"
    )
    #expect(!ControlPolicy.canAutoRun(step))
}

@Test func executorRefusesALowConfidenceStepEvenWhenApproved() async {
    // The confidence gate runs before any Accessibility call, so an approval can never lift a weak plan.
    let step = ControlPlanStep(
        action: .scroll(lines: 1, expectedFingerprint: "target"), confidence: 0.4, reason: "uncertain target",
        requiresConfirmation: true
    )

    await #expect(throws: SaysoError.invalidAction("Confidence below Sayso control threshold")) {
        _ = try await AXDesktopController().execute(step, approved: true, mode: .drive)
    }
}

@Test func controlAllowsConfiguredThreshold() {
    let step = ControlPlanStep(
        action: .scroll(lines: 1, expectedFingerprint: "target"), confidence: 0.60, reason: "grounded"
    )
    #expect(ControlPolicy.canAutoRun(step))
    #expect(step.planningSource == .deterministic)
}

@Test func controlPolicyForegroundsOnlyInteractiveTargetActions() {
    let interactive = [
        DesktopAction.type(text: "hello", expectedFingerprint: "target"),
        .scroll(lines: 1, expectedFingerprint: "target"),
        .press(elementID: "button", expectedFingerprint: "target"),
        .key(.return, expectedFingerprint: "target"),
    ]
    let external = [
        DesktopAction.open(url: URL(string: "https://example.com")!),
        .activate(bundleIdentifier: "com.apple.Safari"),
        .activateApplication(bundleIdentifier: "com.apple.Safari", applicationURL: URL(fileURLWithPath: "/Applications/Safari.app")),
        .quit(bundleIdentifier: "com.apple.Safari"),
    ]

    #expect(interactive.allSatisfy { ControlPolicy.requiresActiveTarget(for: $0) })
    #expect(external.allSatisfy { !ControlPolicy.requiresActiveTarget(for: $0) })
}

@Test func controlOutcomeRequiresObservedEffect() {
    let before = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "before", isProtected: false
    )
    let type = DesktopAction.type(text: "after", expectedFingerprint: before.fingerprint)
    #expect(ControlOutcome.effect(for: type, before: before, after: before) == .notObserved)
    #expect(ControlOutcome.effect(for: type, before: before, after: nil) == .unknown)

    let after = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "after", isProtected: false
    )
    #expect(ControlOutcome.effect(for: type, before: before, after: after) == .observed)
    #expect(ControlOutcome.result(for: type, effect: .observed) == "observed text change")

    let select = DesktopAction.select(elementID: "row", expectedFingerprint: before.fingerprint)
    #expect(ControlOutcome.effect(for: select, before: before, after: before) == .unknown)
}

@Test func desktopFingerprintIgnoresTransientPointerVisibility() {
    let hidden = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Finder", windowTitle: "Downloads",
        focusedRole: "AXOutline", focusedValue: "", isProtected: false,
        elements: [.init(
            id: "downloads", role: "AXRow", title: "Downloads", supportsPress: false,
            supportsSelection: true, supportsPointerClick: false
        )]
    )
    let visible = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Finder", windowTitle: "Downloads",
        focusedRole: "AXOutline", focusedValue: "", isProtected: false,
        elements: [.init(
            id: "downloads", role: "AXRow", title: "Downloads", supportsPress: false,
            supportsSelection: true, supportsPointerClick: true
        )]
    )

    #expect(hidden.fingerprint == visible.fingerprint)
}

@Test func liveObservationsNeitherStalePlansNorHidePressEffects() {
    let before = DesktopSnapshot(
        processIdentifier: 42,
        applicationName: "Calculator",
        windowTitle: "Calculator",
        focusedRole: "AXWindow",
        focusedValue: "",
        isProtected: false,
        observations: ["12×3"]
    )
    let after = DesktopSnapshot(
        processIdentifier: 42,
        applicationName: "Calculator",
        windowTitle: "Calculator",
        focusedRole: "AXWindow",
        focusedValue: "",
        isProtected: false,
        observations: ["36"]
    )

    // A clock or result changing between planning and execution must not reject the plan as stale...
    #expect(before.fingerprint == after.fingerprint)
    // ...but it is still evidence that a pressed control had an effect.
    let press = DesktopAction.press(elementID: "equals", expectedFingerprint: before.fingerprint)
    #expect(ControlOutcome.effect(for: press, before: before, after: after) == .observed)
    #expect(ControlOutcome.effect(for: press, before: before, after: before) == .unknown)
}

@Test func controlObservationStopsAtFirstObservedRecapture() async throws {
    actor Snapshots {
        private var values: [DesktopSnapshot]
        private(set) var captures = 0

        init(_ values: [DesktopSnapshot]) {
            self.values = values
        }

        func capture() -> DesktopSnapshot? {
            captures += 1
            return values.isEmpty ? nil : values.removeFirst()
        }
    }

    let before = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "before", isProtected: false
    )
    let after = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "after", isProtected: false
    )
    let snapshots = Snapshots([before, after, after])
    let observation = try await ControlObservation.observe(
        maximumAttempts: 3,
        interval: .zero,
        capture: { await snapshots.capture() },
        hasObservedEffect: { $0.focusedValue != before.focusedValue }
    )

    #expect(observation.effectObserved)
    #expect(observation.attempts == 2)
    #expect(observation.snapshot == after)
    #expect(await snapshots.captures == 2)
}

@Test func controlObservationReturnsLastRecaptureAtBound() async throws {
    actor Snapshots {
        private var captures = 0
        private let snapshot: DesktopSnapshot

        init(_ snapshot: DesktopSnapshot) {
            self.snapshot = snapshot
        }

        func capture() -> DesktopSnapshot {
            captures += 1
            return snapshot
        }

        func captureCount() -> Int { captures }
    }

    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "same", isProtected: false
    )
    let snapshots = Snapshots(snapshot)
    let observation = try await ControlObservation.observe(
        maximumAttempts: 2,
        interval: .zero,
        capture: { await snapshots.capture() },
        hasObservedEffect: { _ in false }
    )

    #expect(!observation.effectObserved)
    #expect(observation.attempts == 2)
    #expect(observation.snapshot == snapshot)
    #expect(await snapshots.captureCount() == 2)
}

@Test func controlOutcomeRequiresObservedApplicationEffect() {
    let before = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false
    )
    let action = DesktopAction.activate(bundleIdentifier: "com.apple.Safari")

    #expect(ControlOutcome.effect(for: action, before: before, after: before) == .unknown)
    #expect(ControlOutcome.effect(for: action, before: before, after: nil, externalEffect: .notObserved) == .notObserved)
    #expect(ControlOutcome.result(for: action, effect: .unknown) == "unknown effect")
    #expect(ControlOutcome.result(for: action, effect: .notObserved) == "no observed target active")
    #expect(ControlOutcome.result(for: action, effect: .observed) == "observed target active")
}

@Test func explicitActivationsExposeOnlyValidatedHandoffTargets() {
    let safari = "com.apple.Safari"
    let activation = DesktopAction.activate(bundleIdentifier: safari)
    let launch = DesktopAction.activateApplication(
        bundleIdentifier: safari,
        applicationURL: URL(fileURLWithPath: "/Applications/Safari.app")
    )
    let nonActivations = [
        DesktopAction.open(url: URL(string: "https://example.com")!),
        .quit(bundleIdentifier: safari),
        .type(text: "hello", expectedFingerprint: "target"),
        .scroll(lines: 1, expectedFingerprint: "target"),
        .press(elementID: "button", expectedFingerprint: "target"),
        .key(.return, expectedFingerprint: "target"),
    ]

    #expect(activation.validatedNextTargetBundleIdentifier == safari)
    #expect(launch.validatedNextTargetBundleIdentifier == safari)
    #expect(DesktopAction.activate(bundleIdentifier: "com..apple").validatedNextTargetBundleIdentifier == nil)
    #expect(nonActivations.allSatisfy { $0.validatedNextTargetBundleIdentifier == nil })
}

@Test func externalControlEffectsRequireExactTargetAndNavigation() {
    let targetURL = URL(string: "https://example.com/docs?version=1#read")!

    #expect(ControlExternalEffect.isTargetActive(observedProcessIdentifier: 42, targetProcessIdentifier: 42))
    #expect(!ControlExternalEffect.isTargetActive(observedProcessIdentifier: 43, targetProcessIdentifier: 42))
    #expect(ControlExternalEffect.isProcessTerminated(targetProcessIdentifier: 42, runningProcessIdentifiers: [43]))
    #expect(!ControlExternalEffect.isProcessTerminated(targetProcessIdentifier: 42, runningProcessIdentifiers: [42, 43]))
    #expect(openOutcome(beforeURL: nil, observedURL: targetURL) == .navigated)
    #expect(openOutcome(beforeURL: URL(string: "https://example.com/")!, observedURL: targetURL) == .navigated)
    #expect(openOutcome(beforeURL: nil, targetWasFrontmost: true, observedURL: targetURL) == .targetAlreadyActive)
    #expect(openOutcome(beforeURL: nil, targetWasFrontmost: true, observedURL: targetURL).effect == .unknown)
    #expect(openOutcome(beforeURL: nil, observedBundle: "com.google.Chrome", observedURL: targetURL) == .notObserved)
    #expect(openOutcome(beforeURL: nil, observedURL: nil) == .notObserved)
}

@Test func openNavigationIsUnknownWhenFrontmostHandlerExposesNoURL() {
    // Browsers such as Arc expose no document URL through Accessibility. That is unknown, not a failed navigation.
    let outcome = openOutcome(beforeURL: nil, targetWasFrontmost: true, observedURL: nil)
    #expect(outcome == .targetAlreadyActive)
    #expect(outcome.effect == .unknown)
}

@Test func openNavigationWithoutAnExposedURLStaysNotObservedWhenTheTargetHadADocument() {
    // The target was frontmost but already showing a document, so a missing URL now is not "already active".
    let before = URL(string: "https://news.example.org/")!
    #expect(openOutcome(beforeURL: before, targetWasFrontmost: true, observedURL: nil) == .notObserved)
}

@Test func openNavigationDoesNotClaimAlreadyOpenOrRedirectedTargets() {
    let targetURL = URL(string: "https://example.com/docs?version=1#read")!
    let redirected = URL(string: "https://www.example.com/docs?version=1#read")!
    let previous = URL(string: "https://news.example.org/")!

    #expect(openOutcome(beforeURL: targetURL, observedURL: targetURL) == .alreadyOpen)
    #expect(openOutcome(beforeURL: targetURL, observedURL: targetURL).effect == .unknown)
    #expect(openOutcome(beforeURL: previous, observedURL: redirected) == .differentURL(redirected))
    #expect(openOutcome(beforeURL: previous, observedURL: redirected).effect == .unknown)
    #expect(openOutcome(beforeURL: previous, observedURL: previous) == .notObserved)
    #expect(openOutcome(beforeURL: previous, observedURL: previous).effect == .notObserved)
}

private func openOutcome(
    beforeURL: URL?,
    targetWasFrontmost: Bool = false,
    observedBundle: String = "com.apple.Safari",
    observedURL: URL?
) -> OpenNavigationOutcome {
    ControlExternalEffect.openNavigation(
        targetBundleIdentifier: "com.apple.Safari",
        targetURL: URL(string: "https://example.com/docs?version=1#read")!,
        targetWasFrontmost: targetWasFrontmost,
        beforeURL: beforeURL,
        observedBundleIdentifier: observedBundle,
        observedURL: observedURL
    )
}

@Test func controlSessionStepResultComesFromTypedEffect() {
    #expect(ControlSessionStepResult(ControlEffect.observed) == .effectObserved)
    #expect(ControlSessionStepResult(ControlEffect.alreadySatisfied) == .effectObserved)
    #expect(ControlSessionStepResult(ControlEffect.notObserved) == .noEffectObserved)
    #expect(ControlSessionStepResult(ControlEffect.unknown) == .effectUnknown)
}

@Test func controlAuditEntryDecodesLegacyEntriesAsUnknownEffect() throws {
    let action = DesktopAction.activate(bundleIdentifier: "com.example.Fixture")
    let step = ControlPlanStep(action: action, confidence: 1, reason: "fixture", planningSource: .jev)
    let entry = ControlAuditEntry(
        step: step, effect: .notObserved, executionMethod: .pointerClick, result: "observed target active"
    )
    let encoded = try JSONEncoder().encode(entry)
    #expect(try JSONDecoder().decode(ControlAuditEntry.self, from: encoded).effect == .notObserved)
    #expect(try JSONDecoder().decode(ControlAuditEntry.self, from: encoded).planningSource == .jev)
    #expect(try JSONDecoder().decode(ControlAuditEntry.self, from: encoded).executionMethod == .pointerClick)

    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy["actionKind"] = nil
    legacy["action"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(action))
    legacy["beforeFingerprint"] = "fixture"
    legacy["result"] = "observed target active"
    legacy["effect"] = nil
    legacy["planningSource"] = nil
    legacy["executionMethod"] = nil
    let decoded = try JSONDecoder().decode(
        ControlAuditEntry.self, from: JSONSerialization.data(withJSONObject: legacy)
    )
    #expect(decoded.effect == .unknown)
    #expect(decoded.planningSource == .unknown)
    #expect(decoded.executionMethod == .unspecified)
    #expect(decoded.result == "observed target active")
}

@Test func controlPlanStepDecodesLegacyEntriesAsDeterministic() throws {
    let step = ControlPlanStep(
        action: .scroll(lines: 1, expectedFingerprint: "target"),
        confidence: 0.9,
        reason: "Exact scroll command"
    )
    let encoded = try JSONEncoder().encode(step)
    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy["planningSource"] = nil
    let decoded = try JSONDecoder().decode(
        ControlPlanStep.self, from: JSONSerialization.data(withJSONObject: legacy)
    )
    #expect(decoded.planningSource == .deterministic)
}

@Test func permissionInteractionsKeepDecidedDictationInTargetAndRefreshSettingsGrants() {
    for kind in [PermissionKind.microphone, .speechRecognition] {
        #expect(PermissionCenter.needsSystemPrompt(kind, state: .undetermined))
        #expect(!PermissionCenter.needsSystemPrompt(kind, state: .granted))
        #expect(!PermissionCenter.needsSystemPrompt(kind, state: .denied))
        #expect(PermissionCenter.interaction(for: kind, state: .granted) == .none)
        #expect(PermissionCenter.interaction(for: kind, state: .denied) == .systemSettings)
    }
    for kind in [PermissionKind.accessibility, .inputMonitoring] {
        #expect(!PermissionCenter.needsSystemPrompt(kind, state: .denied))
        #expect(PermissionCenter.interaction(for: kind, state: .denied) == .systemSettings)
    }
    #expect(PermissionCenter.needsSystemPrompt(.inputMonitoring, state: .undetermined))
    #expect(PermissionCenter.interaction(for: .inputMonitoring, state: .undetermined) == .nativePrompt)
}

@Test func controlPlannerGroundsTypeAgainstCurrentTarget() throws {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false
    )
    let plan = try ControlPlanner.plan(command: "type hello", snapshot: snapshot)
    #expect(plan.action == .type(text: "hello", expectedFingerprint: snapshot.fingerprint))
    #expect(plan.confidence >= ControlPolicy.minimumConfidence)
}

@Test func controlPlannerRejectsUnsafeOrAmbiguousCommands() {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false
    )
    #expect(throws: SaysoError.self) { try ControlPlanner.plan(command: "delete everything", snapshot: snapshot) }
    #expect(throws: SaysoError.self) {
        try ControlPlanner.plan(command: "open example.com", snapshot: snapshot, installedApplications: [])
    }
}

@Test func controlPlannerUsesOnlyExactVisibleControlTitle() throws {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false,
        elements: [.init(id: "AXButton|Send", role: "AXButton", title: "Send")]
    )
    let plan = try ControlPlanner.plan(command: "click Send", snapshot: snapshot)
    #expect(plan.action == .press(elementID: "AXButton|Send", expectedFingerprint: snapshot.fingerprint))
    #expect(throws: SaysoError.self) { try ControlPlanner.plan(command: "click sen", snapshot: snapshot) }
}

@Test func controlPlannerRequiresReviewForDestructiveVisibleControl() throws {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Mail", windowTitle: "Compose",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false,
        elements: [.init(id: "stable-send", role: "AXButton", title: "Send")]
    )

    let step = try ControlPlanner.plan(command: "click Send", snapshot: snapshot)
    #expect(step.candidateTitle == "Send")
    #expect(ControlPolicy.requiresConfirmation(step))
}

@Test func controlPlannerSeparatesBoundedCommandStepsWithoutSplittingTypedText() throws {
    #expect(try ControlPlanner.commands(from: "scroll down then scroll up") == ["scroll down", "scroll up"])
    #expect(try ControlPlanner.commands(from: "scroll down Then scroll up") == ["scroll down", "scroll up"])
    #expect(try ControlPlanner.commands(from: "type now and then later") == ["type now and then later"])
    #expect(try ControlPlanner.commands(from: "scroll down then type now and then later") == ["scroll down", "type now and then later"])
    #expect(throws: SaysoError.self) { try ControlPlanner.commands(from: "scroll down then ") }
    let overBudget = Array(repeating: "scroll down", count: ControlSessionLimits().maxActions + 1).joined(separator: " then ")
    #expect(throws: SaysoError.self) { try ControlPlanner.commands(from: overBudget) }
}

@Test func controlPlannerExpandsSpokenCalculatorMultiplicationIntoBoundedSteps() throws {
    let task = try #require(ControlPlanner.calculatorTask(from: "Open Calculator and find 12 times three."))
    #expect(task.expectedResult == "36")
    #expect(task.resultIsVisible(in: ["‎36"]))
    #expect(!task.resultIsVisible(in: ["12×3"]))
    #expect(task.commands == [
        "open Calculator",
        "click 1",
        "click 2",
        "click Multiply",
        "click 3",
        "click Equals",
    ])
    #expect(try ControlPlanner.commands(from: "Open Calculator and find 12 times three.") == [
        "open Calculator",
        "click 1",
        "click 2",
        "click Multiply",
        "click 3",
        "click Equals",
    ])
    #expect(try ControlPlanner.commands(from: "open calculator and calculate twelve times 3") == [
        "open Calculator",
        "click 1",
        "click 2",
        "click Multiply",
        "click 3",
        "click Equals",
    ])
    #expect(try ControlPlanner.commands(from: "Open calculator and find 12×3") == [
        "open Calculator",
        "click 1",
        "click 2",
        "click Multiply",
        "click 3",
        "click Equals",
    ])
}

@Test func controlSubmissionRequiresExplicitSendVerb() {
    #expect(!ControlSubmissionPolicy.authorizesSubmission(in: "Open WhatsApp and type hello to Steve"))
    #expect(ControlSubmissionPolicy.authorizesSubmission(in: "Open WhatsApp and send hello to Steve"))
    #expect(ControlSubmissionPolicy.authorizesSubmission(in: "Please send this to Steve"))
    #expect(!ControlSubmissionPolicy.authorizesSubmission(in: "Open the Send folder"))
}

@Test func bitwardenFallbackSelectsOnlyNamedTypeSafeSecret() {
    let data = Data(#"[{"key":"OTHER_KEY","value":"ignore"},{"key":"TYPESAFE_API_KEY","value":"  expected-key  "}]"#.utf8)
    #expect(BitwardenSecretsManager.typeSafeKey(from: data) == "expected-key")
    #expect(BitwardenSecretsManager.typeSafeKey(from: Data(#"[{"key":"OTHER_KEY","value":"ignore"}]"#.utf8)) == nil)
}

@Test func bitwardenFallbackReadsTrimmedAccessTokenFromRequiredFileData() {
    #expect(BitwardenSecretsManager.accessToken(from: Data("  token-value\n".utf8)) == "token-value")
    #expect(BitwardenSecretsManager.accessToken(from: Data(" \n".utf8)) == nil)
    #expect(BitwardenSecretsManager.accessTokenURL.path.hasSuffix("/.secrets/bws-access-token"))
}

@Test func submissionActionsKeepExistingConfirmationPolicy() {
    let fingerprint = "screen"
    let returnStep = ControlPlanStep(
        action: .key(.return, expectedFingerprint: fingerprint),
        confidence: 0.95,
        reason: "Jev: Press Return",
        planningSource: .jev
    )
    let sendStep = ControlPlanStep(
        action: .press(elementID: "send", expectedFingerprint: fingerprint),
        confidence: 0.95,
        reason: "Jev: Click Send",
        planningSource: .jev,
        candidateTitle: "Send"
    )
    let deleteStep = ControlPlanStep(
        action: .press(elementID: "delete", expectedFingerprint: fingerprint),
        confidence: 0.95,
        reason: "Jev: Click Delete",
        planningSource: .jev,
        candidateTitle: "Delete"
    )

    #expect(ControlPolicy.requiresConfirmation(returnStep))
    #expect(ControlPolicy.requiresConfirmation(sendStep))
    #expect(ControlPolicy.requiresConfirmation(deleteStep))
}

@Test func cycleCompletionStopsAfterVerifiedDraftTyping() {
    let action = DesktopAction.typeInto(elementID: "message", text: "hello", expectedFingerprint: "screen")
    #expect(ControlCycleCompletion.shouldComplete(
        after: action,
        effect: .observed,
        goal: "Open WhatsApp and type hello in Compose message"
    ))
    #expect(!ControlCycleCompletion.shouldComplete(
        after: action,
        effect: .observed,
        goal: "Open WhatsApp and type hello then press Return"
    ))
    #expect(!ControlCycleCompletion.shouldComplete(
        after: action,
        effect: .notObserved,
        goal: "Open WhatsApp and type hello"
    ))
}

@Test func controlTargetHandoffFollowsOnlyExplicitNavigationActions() {
    #expect(DesktopAction.open(url: URL(string: "https://example.com")!).mayMoveControlTarget)
    #expect(DesktopAction.openFolder(url: URL(fileURLWithPath: "/tmp")).mayMoveControlTarget)
    #expect(DesktopAction.activate(bundleIdentifier: "com.apple.Safari").mayMoveControlTarget)
    #expect(!DesktopAction.press(elementID: "button", expectedFingerprint: "screen").mayMoveControlTarget)
    #expect(!DesktopAction.type(text: "hello", expectedFingerprint: "screen").mayMoveControlTarget)
}

@Test func successfulPressWithoutVisibleSnapshotChangeHasUnknownEffect() {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Calculator", windowTitle: "Calculator",
        focusedRole: "AXButton", focusedValue: "", isProtected: false,
        elements: [.init(id: "three", role: "AXButton", title: "3")]
    )
    let action = DesktopAction.press(elementID: "three", expectedFingerprint: snapshot.fingerprint)

    #expect(ControlOutcome.effect(for: action, before: snapshot, after: snapshot) == .unknown)
}

@Test func controlPlannerAllowsOnlyReviewedNavigationKeys() throws {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false
    )
    let enter = try ControlPlanner.plan(command: "press enter", snapshot: snapshot)
    #expect(enter.action == .key(.return, expectedFingerprint: snapshot.fingerprint))
    #expect(enter.reason == "Press return")
    #expect(ControlPolicy.requiresConfirmation(enter))
    #expect(try ControlPlanner.plan(command: "press left arrow", snapshot: snapshot).action == .key(.left, expectedFingerprint: snapshot.fingerprint))
    #expect(try ControlPlanner.plan(command: "press esc", snapshot: snapshot).action == .key(.escape, expectedFingerprint: snapshot.fingerprint))
    #expect(try ControlPlanner.plan(command: "press tab", snapshot: snapshot).action == .key(.tab, expectedFingerprint: snapshot.fingerprint))
    let goBack = try ControlPlanner.plan(command: "go back", snapshot: snapshot)
    #expect(goBack.action == .key(.goBack, expectedFingerprint: snapshot.fingerprint))
    #expect(goBack.reason == "Go back")
    #expect(ControlPolicy.requiresConfirmation(goBack))
    let nextTab = try ControlPlanner.plan(command: "next tab", snapshot: snapshot)
    #expect(nextTab.action == .key(.nextTab, expectedFingerprint: snapshot.fingerprint))
    #expect(nextTab.reason == "Next tab")
    #expect(ControlPolicy.requiresConfirmation(nextTab))
    let previousTab = try ControlPlanner.plan(command: "previous tab", snapshot: snapshot)
    #expect(previousTab.action == .key(.previousTab, expectedFingerprint: snapshot.fingerprint))
    #expect(previousTab.reason == "Previous tab")
    #expect(ControlPolicy.requiresConfirmation(previousTab))
    #expect(DesktopKey.previousTab.virtualKey == DesktopKey.tab.virtualKey)
    #expect(DesktopKey.previousTab.modifierFlags == [.maskControl, .maskShift])
    #expect(throws: SaysoError.self) { try ControlPlanner.plan(command: "press command q", snapshot: snapshot) }
    #expect(ControlOutcome.effect(for: enter.action, before: snapshot, after: snapshot) == .unknown)
}

@Test func destructivePressPolicyUsesCapturedTitleNotOpaqueLocator() throws {
    let snapshot = DesktopSnapshot(
        processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft",
        focusedRole: "AXTextField", focusedValue: "", isProtected: false,
        elements: [.init(id: "opaque-base64-locator", role: "AXButton", title: "Save")]
    )
    let safeStep = try ControlPlanner.plan(command: "click Save", snapshot: snapshot)
    let unlabelledStep = ControlPlanStep(
        action: .press(elementID: "opaque-base64-locator", expectedFingerprint: snapshot.fingerprint),
        confidence: 0.85,
        reason: "Opaque press"
    )

    #expect(!ControlPolicy.requiresConfirmation(safeStep))
    #expect(ControlPolicy.requiresConfirmation(unlabelledStep))
    #expect(unlabelledStep.action.isDestructive)
    #expect(ControlPolicy.isDestructiveControlTitle("DeleteAccount"))
    #expect(ControlPolicy.isDestructiveControlTitle("Resend"))
    #expect(ControlPolicy.isDestructiveControlTitle("Deleting account"))
    #expect(ControlPolicy.isDestructiveControlTitle("Payment"))
    #expect(ControlPolicy.isDestructiveControlTitle("Unsend"))
    #expect(ControlPolicy.isDestructiveControlTitle("Deletes"))
    #expect(ControlPolicy.isDestructiveControlTitle("Closing window"))
    #expect(ControlPolicy.isDestructiveControlTitle("Submitted"))
    #expect(ControlPolicy.isDestructiveControlTitle("Cancelled"))
    #expect(ControlPolicy.isDestructiveControlTitle("Sent"))
    #expect(!ControlPolicy.isDestructiveControlTitle("Sender"))
}

@Test func controlPlannerRequiresExactBundleIdentifier() throws {
    let snapshot = DesktopSnapshot(processIdentifier: 42, applicationName: "Editor", windowTitle: "Draft", focusedRole: "AXTextField", focusedValue: "", isProtected: false)
    #expect(try ControlPlanner.plan(command: "activate com.apple.Safari", snapshot: snapshot).action == .activate(bundleIdentifier: "com.apple.Safari"))
    #expect(throws: SaysoError.self) { try ControlPlanner.plan(command: "activate Safari", snapshot: snapshot) }
}
