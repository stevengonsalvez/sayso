import Foundation
import IOKit.hid
import Testing
@testable import SaysoCore

// MARK: Input Monitoring row (#182)

@Test func inputMonitoringReadsGrantedFromEitherSignal() {
    #expect(PermissionCenter.inputMonitoringState(preflight: true, hid: kIOHIDAccessTypeDenied) == .granted)
    #expect(PermissionCenter.inputMonitoringState(preflight: false, hid: kIOHIDAccessTypeGranted) == .granted)
    #expect(PermissionCenter.inputMonitoringState(preflight: false, hid: kIOHIDAccessTypeDenied) == .denied)
    #expect(PermissionCenter.inputMonitoringState(preflight: false, hid: kIOHIDAccessTypeUnknown) == .undetermined)
}

@Test func relaunchIsOfferedOnlyAfterSettingsOpenedAndInputMonitoringStillNotGranted() {
    #expect(PermissionCenter.suggestsRelaunch(.inputMonitoring, state: .denied, settingsOpened: true))
    #expect(PermissionCenter.suggestsRelaunch(.inputMonitoring, state: .undetermined, settingsOpened: true))
    #expect(!PermissionCenter.suggestsRelaunch(.inputMonitoring, state: .denied, settingsOpened: false))
    #expect(!PermissionCenter.suggestsRelaunch(.inputMonitoring, state: .granted, settingsOpened: true))
    #expect(!PermissionCenter.suggestsRelaunch(.accessibility, state: .denied, settingsOpened: true))
    #expect(!PermissionCenter.suggestsRelaunch(.microphone, state: .denied, settingsOpened: true))
}

// MARK: Relaunch lands back on step 4 (#182)

@Test func relaunchCommandWaitsForTheOldProcessThenOpensTheBundle() throws {
    let command = try #require(AppRelaunch.command(bundlePath: "/Applications/Sayso Notch.app", processIdentifier: 4242))
    #expect(command.executable == "/bin/sh")
    #expect(command.arguments.suffix(3) == ["sh", "4242", "/Applications/Sayso Notch.app"])
    #expect(command.arguments[0] == "-c")
    #expect(command.arguments[1].contains("kill -0"))
    #expect(command.arguments[1].contains("/usr/bin/open"))
}

@Test func relaunchRefusesABareBinary() {
    #expect(AppRelaunch.command(bundlePath: "/tmp/.build/release", processIdentifier: 1) == nil)
}

@Test func theResumeStepSurvivesOnceAndIsThenForgotten() throws {
    let suite = "sayso.test.onboarding-resume.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let resume = OnboardingResume(defaults: defaults)
    #expect(resume.consume() == nil)
    resume.request(step: 3)
    #expect(OnboardingResume(defaults: defaults).consume() == 3)
    #expect(resume.consume() == nil)
}
