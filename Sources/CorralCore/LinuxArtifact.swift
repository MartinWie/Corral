#if os(macOS)
import CryptoKit
import Foundation

extension HostInstaller {
    /// Verify the release asset against the digest inside the signed app before giving SSH any bytes.
    public func installLinux(platform: String, bundle: Bundle = .main) async -> Result<Void, Failure> {
        await installLinux(platform: platform, bundle: bundle, fetch: LinuxArtifact.download)
    }

    func installLinux(platform: String, bundle: Bundle, fetch: (String, URL) async -> Bool) async -> Result<Void, Failure> {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("corral-linux-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            let file = try await LinuxArtifact.verified(platform, bundle: bundle, in: temp, fetch: fetch)
            return await installArchive(file, timeout: 300)
        } catch { return .failure(error as? Failure ?? .failed("Couldn't prepare the server for \(platform): \(error.localizedDescription)")) }
    }
}

/// Corral's servers for Linux as this app has them, for the image of sandboxes.
public enum LinuxServers {
    /// The pinned digests, by processor.
    public static func digests(_ bundle: Bundle = .main) -> [String: String] {
        ["aarch64", "x86_64"].reduce(into: [:]) { $0[$1] = LinuxArtifact.pin("linux-\($1)", bundle: bundle)?.digest }
    }

    /// The archive, checked against its pin, in the new folder `dir`.
    public static func archive(_ processor: String, in dir: URL) async throws -> URL {
        try await LinuxArtifact.verified("linux-\(processor)", bundle: .main, in: dir, fetch: LinuxArtifact.download)
    }
}

enum LinuxArtifact {
    static let limit = 64 * 1024 * 1024

    /// The version and the digest inside the signed app; nil: this build has no server for `platform`.
    static func pin(_ platform: String, bundle: Bundle) -> (version: String, digest: String)? {
        let root = bundle.bundleURL
        guard ["linux-aarch64", "linux-x86_64"].contains(platform),
              let version = InstallManifest.near(binary: root.appendingPathComponent("Contents/MacOS/corral-server"))?.version,
              !version.isEmpty, version.range(of: #"^[0-9]+(?:\.[0-9]+)+$"#, options: .regularExpression) != nil,
              let pin = try? String(contentsOf: root.appendingPathComponent("Contents/Resources/\(platform).sha256"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), pin.utf8.count == 64,
              pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return (version, pin)
    }

    /// The server's archive, checked, in the new folder `temp` (private, the caller's to delete).
    static func verified(_ platform: String, bundle: Bundle, in temp: URL, fetch: (String, URL) async -> Bool) async throws -> URL {
        guard let (version, pin) = pin(platform, bundle: bundle) else {
            throw HostInstaller.Failure.failed("This Corral build has no verified server for \(platform).")
        }
        let root = bundle.bundleURL, fm = FileManager.default, asset = "Corral-\(platform).tar.gz"
        let url = "https://github.com/MartinWie/Corral/releases/download/v\(version)/\(asset)"
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = temp.appendingPathComponent(asset)
        // A test build carries its own (no release has it); else a copy beside the app, only when it is
        // this build's. Verified once copied: the same immutable, private copy is used.
        for local in [root.appendingPathComponent("Contents/Resources/linux-servers/\(asset)"),
                      root.deletingLastPathComponent().appendingPathComponent(asset)] where fm.fileExists(atPath: local.path) {
            if (try? copyLocal(local, to: file)) != nil, (try? digest(file)) == pin { return file }
            try? fm.removeItem(at: file)
        }
        guard await fetch(url, file) else { throw HostInstaller.Failure.failed("Couldn't fetch \(asset) for Corral \(version). Check the release and network connection.") }
        guard try digest(file) == pin else { throw HostInstaller.Failure.failed("Checksum mismatch for \(asset); nothing was sent to the host.") }
        return file
    }

    static func download(_ url: String, to file: URL) async -> Bool {
        let r = await Subprocess.run(["/usr/bin/curl", "-q", "--fail", "--silent", "--show-error", "--location",
            "--proto", "=https", "--proto-redir", "=https", "--max-redirs", "5", "--max-filesize", String(limit),
            "--output", file.path, url], environment: [:], timeout: 180)
        return r.status == 0 && !r.timedOut
    }

    static func copyLocal(_ src: URL, to dst: URL) throws {
        let input = try RemoteIO.source(src.path)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: dst.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: dst)
        defer { try? output.close() }
        try chunks(input) { try output.write(contentsOf: $0) }
    }

    static func digest(_ file: URL) throws -> String {
        let input = try RemoteIO.source(file.path)
        defer { try? input.close() }
        var hash = SHA256()
        try chunks(input) { hash.update(data: $0) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func chunks(_ file: FileHandle, _ visit: (Data) throws -> Void) throws {
        // Reject oversized regular files before copying any bytes. Keep counting in case the file grows.
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        var total = 0
        while let data = try file.read(upToCount: 256 * 1024), !data.isEmpty {
            total += data.count
            guard total <= limit else { throw CocoaError(.fileReadTooLarge) }
            try Task.checkCancellation()
            try visit(data)
        }
    }
}
#endif
