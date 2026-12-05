import Foundation

/// Debut only manages windows of regular apps with a bundle identity, so an in-harness fixture
/// app runs as a copy of this executable wrapped in a bundle and is told its role by subcommand.
enum FixtureBundle {
    static func make(named name: String, bundleIdentifier: String) -> URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let bundle = URL(fileURLWithPath: "/tmp/debut-e2e-fixtures/\(name).app")
        let contents = bundle.appendingPathComponent("Contents")
        let macOS = contents.appendingPathComponent("MacOS")
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: bundle)
        do {
            try fileManager.createDirectory(at: macOS, withIntermediateDirectories: true)
            try fileManager.copyItem(at: executable, to: macOS.appendingPathComponent(name))
            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleIdentifier,
                "CFBundleExecutable": name,
                "CFBundleName": name,
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "NSHighResolutionCapable": true,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        } catch {
            return nil
        }
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundle.path]
        try? sign.run()
        sign.waitUntilExit()
        return bundle
    }
}
