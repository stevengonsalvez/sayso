import Foundation
import Testing
@testable import SaysoCore

private let namedApplicationSnapshot = DesktopSnapshot(
    processIdentifier: 42,
    applicationName: "Editor",
    windowTitle: "Draft",
    focusedRole: "AXTextField",
    focusedValue: "",
    isProtected: false
)

private func installedApplication(
    _ name: String,
    bundleIdentifier: String,
    path: String
) -> InstalledDesktopApplication {
    .init(name: name, bundleIdentifier: bundleIdentifier, applicationURL: URL(fileURLWithPath: path))
}

@Test func namedApplicationCommandsResolveExactlyAndRequireReview() throws {
    let safari = installedApplication(
        "Safari",
        bundleIdentifier: "com.apple.Safari",
        path: "/Applications/Safari.app"
    )

    let open = try ControlPlanner.plan(
        command: "open SÁFARI",
        snapshot: namedApplicationSnapshot,
        installedApplications: [safari]
    )
    let switchTo = try ControlPlanner.plan(
        command: "switch to Safari",
        snapshot: namedApplicationSnapshot,
        installedApplications: [safari]
    )
    let spokenPunctuation = try ControlPlanner.plan(
        command: "open Safari!",
        snapshot: namedApplicationSnapshot,
        installedApplications: [safari]
    )
    let appFilename = try ControlPlanner.plan(
        command: "switch to Safari.app,",
        snapshot: namedApplicationSnapshot,
        installedApplications: [safari]
    )
    let quit = try ControlPlanner.plan(
        command: "quit Safari",
        snapshot: namedApplicationSnapshot,
        installedApplications: [safari]
    )
    let spokenColon = try ControlPlanner.plan(
        command: "open Safari:",
        snapshot: namedApplicationSnapshot,
        installedApplications: [safari]
    )
    let expected = DesktopAction.activateApplication(
        bundleIdentifier: "com.apple.Safari",
        applicationURL: URL(fileURLWithPath: "/Applications/Safari.app")
    )

    #expect(open.action == expected)
    #expect(switchTo.action == expected)
    #expect(spokenPunctuation.action == expected)
    #expect(appFilename.action == expected)
    #expect(spokenColon.action == expected)
    #expect(quit.action == .quit(bundleIdentifier: "com.apple.Safari"))
    #expect(open.reason == "Launch Safari at /Applications/Safari.app")
    #expect(ControlPolicy.requiresConfirmation(open))
    #expect(!ControlPolicy.canAutoRun(open))
    #expect(ControlPolicy.requiresConfirmation(quit))
}

@Test func namedApplicationResolverChoosesDuplicateBundleDeterministically() {
    let primary = installedApplication(
        "Safari",
        bundleIdentifier: "com.apple.Safari",
        path: "/Applications/Safari.app"
    )
    let duplicate = installedApplication(
        "Safari",
        bundleIdentifier: "com.apple.Safari",
        path: "/Applications/Utilities/Safari.app"
    )

    #expect(DesktopApplicationResolver.resolve("Safari", in: [duplicate, primary]) == .resolved(primary))
}

@Test func controlTryNowAcceptsOnlyItsExactCommandAndJevCalculatorPlan() {
    #expect(ControlTryNowPolicy.acceptsTranscript("Open Calculator."))
    #expect(!ControlTryNowPolicy.acceptsTranscript("Open Safari"))

    let calculator = ControlPlanStep(
        action: .activateApplication(
            bundleIdentifier: "com.apple.calculator",
            applicationURL: URL(fileURLWithPath: "/System/Applications/Calculator.app")
        ),
        confidence: 0.99,
        reason: "Jev: Open Calculator",
        planningSource: .jev,
        requiresConfirmation: true
    )
    #expect(ControlTryNowPolicy.canApprove(calculator))

    let deterministic = ControlPlanStep(
        action: calculator.action,
        confidence: 0.99,
        reason: "Open Calculator",
        requiresConfirmation: true
    )
    #expect(!ControlTryNowPolicy.canApprove(deterministic))
    let model = ControlPlanStep(action: calculator.action, confidence: 0.99, reason: "Open Calculator",
                                planningSource: .model, requiresConfirmation: true)
    #expect(ControlTryNowPolicy.canApprove(model))

    let safari = ControlPlanStep(
        action: .activate(bundleIdentifier: "com.apple.Safari"),
        confidence: 0.99,
        reason: "Jev: Open Safari",
        planningSource: .jev,
        requiresConfirmation: true
    )
    #expect(!ControlTryNowPolicy.canApprove(safari))

    let applications = ControlTryNowPolicy.candidateApplications(from: [
        installedApplication("Safari", bundleIdentifier: "com.apple.Safari", path: "/Applications/Safari.app"),
        installedApplication("Calculator", bundleIdentifier: "com.apple.calculator", path: "/System/Applications/Calculator.app")
    ])
    #expect(applications.map(\.bundleIdentifier) == ["com.apple.calculator"])
}

@Test func controlTryNowReadinessBlocksWrongModeAndMissingPermissions() {
    #expect(ControlTryNowPolicy.readinessIssue(
        mode: .dictation,
        desktopControlEnabled: true,
        accessibilityGranted: true
    ) == .chooseControl)
    #expect(ControlTryNowPolicy.readinessIssue(
        mode: .control,
        desktopControlEnabled: false,
        accessibilityGranted: true
    ) == .enableDesktopControl)
    #expect(ControlTryNowPolicy.readinessIssue(
        mode: .control,
        desktopControlEnabled: true,
        accessibilityGranted: false
    ) == .accessibilityPermission)
    #expect(ControlTryNowPolicy.readinessIssue(
        mode: .control,
        desktopControlEnabled: true,
        accessibilityGranted: true
    ) == nil)
}

@Test func namedApplicationCommandsRejectAmbiguousAndNonExactNames() {
    let safari = installedApplication(
        "Safari",
        bundleIdentifier: "com.apple.Safari",
        path: "/Applications/Safari.app"
    )
    let workSafari = installedApplication(
        "Safari",
        bundleIdentifier: "com.example.WorkSafari",
        path: "/Applications/WorkSafari.app"
    )

    #expect(DesktopApplicationResolver.resolve("Safari", in: [workSafari, safari]) == .ambiguous([safari, workSafari]))
    #expect(DesktopApplicationResolver.resolve("Safari.app", in: [workSafari, safari]) == .resolved(safari))
    #expect(throws: SaysoError.invalidAction("More than one installed application is named 'Safari'. Say an exact unique .app filename: Safari.app or WorkSafari.app, or remove a duplicate.")) {
        try ControlPlanner.plan(
            command: "open Safari",
            snapshot: namedApplicationSnapshot,
            installedApplications: [safari, workSafari]
        )
    }
    #expect(throws: SaysoError.self) {
        try ControlPlanner.plan(
            command: "switch to Saf",
            snapshot: namedApplicationSnapshot,
            installedApplications: [safari]
        )
    }
}

@Test func namedApplicationCatalogIsOnlyNeededForNamedTargets() {
    #expect(!ControlPlanner.requiresInstalledApplicationCatalog(for: "open https://example.com/docs"))
    #expect(!ControlPlanner.requiresInstalledApplicationCatalog(for: "open http://localhost:8080"))
    #expect(ControlPlanner.requiresInstalledApplicationCatalog(for: "open example.com"))
    #expect(!ControlPlanner.requiresInstalledApplicationCatalog(for: "open file:///tmp/example"))
    #expect(ControlPlanner.requiresInstalledApplicationCatalog(for: "open Safari:"))
    #expect(ControlPlanner.requiresInstalledApplicationCatalog(for: "open Safari"))
    #expect(ControlPlanner.requiresInstalledApplicationCatalog(for: "switch to Safari"))
    #expect(ControlPlanner.requiresInstalledApplicationCatalog(for: "quit Safari"))
    #expect(!ControlPlanner.requiresInstalledApplicationCatalog(for: "activate com.apple.Safari"))
    #expect(!ControlPlanner.requiresInstalledApplicationCatalog(for: "quit com.apple.Safari"))
    #expect(!ControlPlanner.requiresInstalledApplicationCatalog(for: "open"))
}

@Test func namedApplicationLaunchValidationChecksBundleAtPlannedPath() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let applicationURL = root.appending(path: "Test.app", directoryHint: .isDirectory)
    let contentsURL = applicationURL.appending(path: "Contents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "ai.sayso.test-app"]
    let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: contentsURL.appending(path: "Info.plist"))

    #expect(InstalledDesktopApplication.validatesLaunchTarget(
        bundleIdentifier: "ai.sayso.test-app",
        applicationURL: applicationURL
    ))
    #expect(!InstalledDesktopApplication.validatesLaunchTarget(
        bundleIdentifier: "ai.sayso.other-app",
        applicationURL: applicationURL
    ))
    #expect(InstalledDesktopApplication.activationBundleURL(
        bundleURL: applicationURL,
        bundleIdentifier: "ai.sayso.test-app"
    ) == applicationURL.standardizedFileURL.resolvingSymlinksInPath())
    #expect(InstalledDesktopApplication.activationBundleURL(
        bundleURL: applicationURL,
        bundleIdentifier: "ai.sayso.other-app"
    ) == nil)
    for fileName in ["TestExecutable", "File.app"] {
        let executableURL = root.appending(path: fileName)
        try Data().write(to: executableURL)
        #expect(InstalledDesktopApplication.activationBundleURL(
            bundleURL: executableURL,
            bundleIdentifier: "ai.sayso.test-app"
        ) == nil)
    }
    let replacement = ["CFBundleIdentifier": "ai.sayso.replaced-app"]
    let replacementData = try PropertyListSerialization.data(fromPropertyList: replacement, format: .xml, options: 0)
    try replacementData.write(to: contentsURL.appending(path: "Info.plist"))
    #expect(!InstalledDesktopApplication.validatesLaunchTarget(
        bundleIdentifier: "ai.sayso.test-app",
        applicationURL: applicationURL
    ))
    #expect(!InstalledDesktopApplication.validatesLaunchTarget(
        bundleIdentifier: "ai.sayso.test-app",
        applicationURL: contentsURL
    ))

    let wrappedApplicationURL = root.appending(path: "Wrapped.app", directoryHint: .isDirectory)
    let wrappedInfoURL = wrappedApplicationURL
        .appending(path: "Wrapper", directoryHint: .isDirectory)
        .appending(path: "Inner.app", directoryHint: .isDirectory)
        .appending(path: "Info.plist")
    try FileManager.default.createDirectory(at: wrappedInfoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: wrappedInfoURL)
    #expect(InstalledDesktopApplication.validatesLaunchTarget(
        bundleIdentifier: "ai.sayso.test-app",
        applicationURL: wrappedApplicationURL
    ))
    #expect(!InstalledDesktopApplication.validatesLaunchTarget(
        bundleIdentifier: "ai.sayso.other-app",
        applicationURL: wrappedApplicationURL
    ))
    #expect(InstalledDesktopApplication.matchesRunningApplication(
        bundleURL: wrappedInfoURL.deletingLastPathComponent(),
        plannedApplicationURL: wrappedApplicationURL
    ))
    #expect(!InstalledDesktopApplication.matchesRunningApplication(
        bundleURL: applicationURL,
        plannedApplicationURL: wrappedApplicationURL
    ))
}

@Test func namedApplicationPlannerPreservesExplicitHTTPSNavigation() throws {
    let plan = try ControlPlanner.plan(
        command: "open https://example.com/docs",
        snapshot: namedApplicationSnapshot,
        installedApplications: []
    )

    #expect(plan.action == .open(url: URL(string: "https://example.com/docs")!))
}

@Test func namedApplicationPlannerRejectsUnschemedWebAddresses() {
    #expect(throws: SaysoError.invalidAction("Open web addresses must include http:// or https://.")) {
        try ControlPlanner.plan(
            command: "open example.com",
            snapshot: namedApplicationSnapshot,
            installedApplications: []
        )
    }
    #expect(throws: SaysoError.invalidAction("Open web addresses must include http:// or https://.")) {
        try ControlPlanner.plan(
            command: "open file:///tmp/example",
            snapshot: namedApplicationSnapshot,
            installedApplications: []
        )
    }
}

@Test func namedApplicationPlannerResolvesDottedApplicationNames() throws {
    let application = installedApplication(
        "draw.io",
        bundleIdentifier: "com.drawio.desktop",
        path: "/Applications/draw.io.app"
    )

    let plan = try ControlPlanner.plan(
        command: "open draw.io",
        snapshot: namedApplicationSnapshot,
        installedApplications: [application]
    )

    #expect(plan.action == .activateApplication(
        bundleIdentifier: "com.drawio.desktop",
        applicationURL: URL(fileURLWithPath: "/Applications/draw.io.app")
    ))
}
