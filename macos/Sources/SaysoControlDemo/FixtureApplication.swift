import Foundation

public enum FixtureApplication {
    public static func create(executable: URL, in directory: URL) throws -> URL {
        let identifier = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let app = directory.appendingPathComponent("Fixture-\(identifier).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: executable, to: macOS.appendingPathComponent("SaysoControlFixture"))
        let info: [String: String] = [
            "CFBundleIdentifier": "ai.sayso.fixture.\(identifier)",
            "CFBundleExecutable": "SaysoControlFixture",
            "CFBundleName": "Control Fixture",
            "CFBundlePackageType": "APPL",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
        return app
    }

    public static func matches(pid: Int32, expectedPID: Int32, running: Bool,
                               bundle: URL?, executable: URL?, expectedBundle: URL) -> Bool {
        let expectedExecutable = expectedBundle.appendingPathComponent("Contents/MacOS/SaysoControlFixture")
        func resolved(_ url: URL?) -> URL? { url?.standardizedFileURL.resolvingSymlinksInPath() }
        return running && pid == expectedPID && resolved(bundle) == resolved(expectedBundle)
            && resolved(executable) == resolved(expectedExecutable)
    }
}
