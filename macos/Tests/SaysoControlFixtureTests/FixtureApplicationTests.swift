import Foundation
import SaysoControlDemo
import Testing

@Suite struct FixtureApplicationTests {
    @Test func createsDistinctApplicationBundlesWithoutLaunching() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = try FixtureApplication.create(executable: URL(fileURLWithPath: "/usr/bin/true"), in: directory)
        let second = try FixtureApplication.create(executable: URL(fileURLWithPath: "/usr/bin/true"), in: directory)
        let firstBundle = try #require(Bundle(url: first))
        let secondBundle = try #require(Bundle(url: second))
        #expect(first != second)
        #expect(firstBundle.bundleIdentifier != secondBundle.bundleIdentifier)
        #expect(firstBundle.executableURL?.lastPathComponent == "SaysoControlFixture")
    }

    @Test func bindsOnlyLiveExpectedPIDAndApplicationPaths() {
        let app = URL(fileURLWithPath: "/tmp/Fixture.app")
        let binary = app.appendingPathComponent("Contents/MacOS/SaysoControlFixture")
        func matches(_ pid: Int32, _ running: Bool, _ bundle: URL?, _ executable: URL?) -> Bool {
            FixtureApplication.matches(pid: pid, expectedPID: 42, running: running,
                                       bundle: bundle, executable: executable, expectedBundle: app)
        }
        #expect(matches(42, true, app, binary))
        #expect(!matches(43, true, app, binary))
        #expect(!matches(42, false, app, binary))
        #expect(!matches(42, true, binary, binary))
        #expect(!matches(42, true, app, nil))
    }
}
