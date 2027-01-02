#if canImport(Darwin)
// App only.
import CryptoKit
import Foundation

/// Reads a `SkillSource` over https: what version is there now, and its skills (each a folder with a
/// SKILL.md). Archives unpack with bsdtar into a folder of ours; links in them are never followed.
public enum SkillSourceFetch {
    public enum Kind: Equatable, Sendable {
        /// `github.com/owner/repo[/tree/ref[/path]]`.
        case github(owner: String, repo: String, ref: String?, path: String?)
        /// A .zip or .tar.gz.
        case archive(URL)
        /// One SKILL.md.
        case file(URL)
    }

    public struct Failure: LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// A skill found in a source: its folder in the cache.
    public struct Found: Equatable, Sendable {
        public var name: String
        public var description: String
        public var scripts: Bool
        public var folder: URL
    }

    /// Downloads past this are refused.
    public static let maxDownload = 50 << 20
    /// What an archive may unpack to.
    public static let maxUnpacked: Int64 = 200 << 20
    public static let maxEntries = 20000

    public typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// Stops reading past `maxDownload` instead of holding a body of any size.
    public static let network: Load = { request in
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard response.expectedContentLength <= Int64(maxDownload) else { throw Failure("The download is larger than \(maxDownload >> 20) MB.") }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxDownload { throw Failure("The download is larger than \(maxDownload >> 20) MB.") }
        }
        return (data, response)
    }

    public static func parse(_ text: String) -> Kind? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("github.com/") { t = "https://" + t }
        guard let url = URL(string: t), url.scheme == "https", let host = url.host?.lowercased() else { return nil }
        if host == "github.com" || host == "www.github.com" {
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return nil }
            let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
            guard parts.count >= 4, parts[2] == "tree" || parts[2] == "blob" else {
                return parts.count == 2 ? .github(owner: parts[0], repo: repo, ref: nil, path: nil) : nil
            }
            let rest = parts[4...].joined(separator: "/")
            // A link to one SKILL.md in a repo: its folder.
            let path = rest.hasSuffix("SKILL.md") ? (rest as NSString).deletingLastPathComponent : rest
            return .github(owner: parts[0], repo: repo, ref: parts[3], path: path.isEmpty ? nil : path)
        }
        let lower = url.path.lowercased()
        if lower.hasSuffix(".zip") || lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") { return .archive(url) }
        if lower.hasSuffix(".md") { return .file(url) }
        return nil
    }

    /// Short and plain, for a row: "github.com/owner/repo".
    public static func title(_ kind: Kind) -> String {
        switch kind {
        case .github(let owner, let repo, _, let path):
            return "github.com/\(owner)/\(repo)" + (path.map { "/" + $0 } ?? "")
        case .archive(let url), .file(let url):
            return (url.host ?? "") + url.path
        }
    }

    static func request(_ url: URL, accept: String? = nil) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.setValue("Corral", forHTTPHeaderField: "User-Agent")
        if let accept { r.setValue(accept, forHTTPHeaderField: "Accept") }
        return r
    }

    static func get(_ url: URL, accept: String? = nil, load: Load) async throws -> Data {
        let (data, response) = try await load(request(url, accept: accept))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard status == 200 else {
            throw Failure(status == 404 ? "Nothing at \(url.host ?? "")\(url.path) (is it public?)." : "\(url.host ?? "") answered \(status).")
        }
        guard data.count <= maxDownload else { throw Failure("\(url.lastPathComponent) is larger than \(maxDownload >> 20) MB.") }
        return data
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    static func commit(_ owner: String, _ repo: String, _ ref: String?, load: Load) async throws -> String {
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/commits/\(ref ?? "HEAD")") else {
            throw Failure("Not a GitHub repository Corral can read.")
        }
        let sha = String(decoding: try await get(url, accept: "application/vnd.github.sha", load: load), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard sha.count >= 7, sha.allSatisfy(\.isHexDigit) else { throw Failure("GitHub didn't say which version \(owner)/\(repo) is at.") }
        return sha
    }

    /// The version there now (a commit for GitHub; else the content's hash).
    public static func latest(_ kind: Kind, load: Load = network) async throws -> String {
        switch kind {
        case .github(let owner, let repo, let ref, _): return try await commit(owner, repo, ref, load: load)
        case .archive(let url), .file(let url): return hash(try await get(url, load: load))
        }
    }

    /// Downloads the source into `dest` (replaced): one folder per skill. Its version and skills.
    public static func fetch(_ kind: Kind, into dest: URL, load: Load = network) async throws -> (version: String, skills: [Found]) {
        let fm = FileManager.default
        let work = dest.deletingLastPathComponent().appendingPathComponent(".fetch-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let unpacked = work.appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let version: String
        var sub: String?
        switch kind {
        case .github(let owner, let repo, let ref, let path):
            version = try await commit(owner, repo, ref, load: load)
            guard let tarball = URL(string: "https://codeload.github.com/\(owner)/\(repo)/tar.gz/\(version)") else {
                throw Failure("Not a GitHub repository Corral can read.")
            }
            let data = try await get(tarball, load: load)
            try await unpack(data, name: "source.tar.gz", in: work, to: unpacked)
            // GitHub puts everything in one top folder.
            let top = (try fm.contentsOfDirectory(atPath: unpacked.path)).filter { !$0.hasPrefix(".") }
            sub = ([top.count == 1 ? top[0] : nil, path].compactMap { $0 }).joined(separator: "/")
        case .archive(let url):
            let data = try await get(url, load: load)
            version = hash(data)
            try await unpack(data, name: url.lastPathComponent, in: work, to: unpacked)
        case .file(let url):
            let data = try await get(url, load: load)
            version = hash(data)
            let text = String(decoding: data, as: UTF8.self)
            let name = SkillFolders.frontmatter(text)["name"].flatMap { SkillFolders.isName($0) ? $0 : nil }
                ?? url.deletingLastPathComponent().lastPathComponent
            guard SkillFolders.isName(name) else { throw Failure("Couldn't tell the skill's name.") }
            let folder = unpacked.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent("SKILL.md"))
        }
        var root = unpacked
        if let sub, !sub.isEmpty {
            guard SkillFolders.isInside(sub) else { throw Failure("Not a folder: \(sub)") }
            root = unpacked.appendingPathComponent(sub)
            // A link on the way would lead out of what was downloaded.
            let base = unpacked.resolvingSymlinksInPath().path
            guard root.resolvingSymlinksInPath().path.hasPrefix(base + "/") else { throw Failure("Not a folder: \(sub)") }
        }
        let found = skills(in: root)
        guard !found.isEmpty else { throw Failure("No skills there: no folder with a SKILL.md.") }
        // Only the skills are kept.
        let next = work.appendingPathComponent("skills")
        try fm.createDirectory(at: next, withIntermediateDirectories: true)
        var kept: [Found] = []
        var skipped: [String] = []
        for f in found where !kept.contains(where: { $0.name == f.name }) {
            // One that's too big is left out, not the whole source.
            guard let files = try? SkillFolders.read(folder: f.folder.path) else {
                skipped.append(f.name)
                continue
            }
            let to = next.appendingPathComponent(f.name)
            try fm.createDirectory(at: to, withIntermediateDirectories: true)
            for file in files {
                let path = to.appendingPathComponent(file.path)
                try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: path.path, contents: file.data, attributes: [.posixPermissions: file.executable ? 0o755 : 0o644])
            }
            kept.append(Found(name: f.name, description: f.description, scripts: f.scripts, folder: dest.appendingPathComponent(f.name)))
        }
        guard !kept.isEmpty else { throw Failure("No skill there Corral can take: \(skipped.joined(separator: ", ")) too large.") }
        try? fm.removeItem(at: dest)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: next, to: dest)
        return (version, kept)
    }

    static func unpack(_ data: Data, name: String, in work: URL, to dest: URL) async throws {
        let file = work.appendingPathComponent(name)
        try data.write(to: file)
        // What it would unpack to, before anything is written (an archive can expand a thousandfold).
        let listed = await Subprocess.run(["/usr/bin/tar", "-tvf", file.path], environment: ["PATH": "/usr/bin:/bin"],
                                          timeout: 60, limit: 16 << 20)
        guard listed.status == 0, !listed.timedOut else { throw Failure("Couldn't unpack \(name).") }
        let (count, size) = listing(String(decoding: listed.out, as: UTF8.self))
        guard count <= maxEntries, size <= maxUnpacked else { throw Failure("\(name) unpacks to more than \(maxUnpacked >> 20) MB.") }
        // bsdtar: no absolute paths or `..` (its default), no owners; each file capped as well.
        let r = await Subprocess.run(["/bin/sh", "-c", "ulimit -f \(maxUnpacked / 512); exec /usr/bin/tar -x --no-same-owner -f \"$1\" -C \"$2\"",
                                      "sh", file.path, dest.path],
                                     environment: ["PATH": "/usr/bin:/bin"], timeout: 60)
        guard r.status == 0, !r.timedOut else { throw Failure("Couldn't unpack \(name).") }
        guard fits(dest) else { throw Failure("\(name) unpacks to more than \(maxUnpacked >> 20) MB.") }
    }

    private static func fits(_ folder: URL) -> Bool {
        var total: Int64 = 0
        for case let url as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) ?? .init() {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if total > maxUnpacked { return false }
        }
        return true
    }

    /// Entries and bytes in `tar -tv` output (size is the fifth column).
    static func listing(_ out: String) -> (count: Int, size: Int64) {
        let lines = out.split(separator: "\n")
        return (lines.count, lines.reduce(Int64(0)) { $0 + (Int64($1.split(separator: " ").dropFirst(4).first ?? "") ?? 0) })
    }

    /// Folders under `root` holding a SKILL.md (not inside another skill; links not followed).
    public static func skills(in root: URL, depth: Int = 6) -> [Found] {
        let fm = FileManager.default
        var out: [Found] = []
        func visit(_ dir: URL, _ level: Int) {
            let skill = dir.appendingPathComponent("SKILL.md")
            if let attrs = try? fm.attributesOfItem(atPath: skill.path), attrs[.type] as? FileAttributeType == .typeRegular,
               let text = try? String(contentsOf: skill, encoding: .utf8) {
                let meta = SkillFolders.frontmatter(text)
                let name = meta["name"].flatMap { SkillFolders.isName($0) ? $0 : nil } ?? dir.lastPathComponent
                guard SkillFolders.isName(name) else { return }
                let files = (fm.enumerator(atPath: dir.path)?.allObjects as? [String]) ?? []
                // Frontmatter granting tools or running hooks counts too: it widens what the agent does unasked.
                let scripts = files.contains { !$0.hasSuffix(".md") && !SkillFolders.isDirectory(dir.path + "/" + $0) }
                    || SkillFolders.grants(text)
                out.append(Found(name: name, description: meta["description"] ?? "", scripts: scripts, folder: dir))
                return
            }
            guard level < depth else { return }
            for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where !name.hasPrefix(".") {
                let child = dir.appendingPathComponent(name)
                let attrs = try? fm.attributesOfItem(atPath: child.path)
                if attrs?[.type] as? FileAttributeType == .typeDirectory { visit(child, level + 1) }
            }
        }
        visit(root, 0)
        return out
    }
}
#endif
