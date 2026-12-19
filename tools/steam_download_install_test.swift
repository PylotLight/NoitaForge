import Foundation

@main struct SteamDownloadInstallTest {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_DIR"]!, isDirectory: true)
        let dest = root.appendingPathComponent("save")
        let temp = root.appendingPathComponent("download")
        defer { try? fm.removeItem(at: temp); try? fm.removeItem(at: dest) }
        try Data("old".utf8).write(to: dest)
        try Data("new".utf8).write(to: temp)
        try installSteamDownload(temp.path, at: dest.path)
        let installed = try Data(contentsOf: dest)
        precondition(installed == Data("new".utf8))
        precondition(!fm.fileExists(atPath: temp.path))

        // A failed install must never remove the previous destination.
        do {
            try installSteamDownload(temp.path, at: dest.path)
            fatalError("missing source unexpectedly installed")
        } catch {}
        let retained = try Data(contentsOf: dest)
        precondition(retained == Data("new".utf8))
        print("steam download install: replacement and failed-rename preservation passed")
    }
}
