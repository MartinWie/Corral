#if os(macOS)
import CryptoKit
import Foundation

/// The image sandboxes run: Debian, Corral's Linux server and the chosen agents, each from its maker and pinned. Built on
/// this Mac; sandboxes with the same agents share one. Moving the pins on: docs/internals.md › Sandboxes.
public struct SandboxImage: Equatable, Sendable {
    public let agents: [AgentKind]
    /// The digests of Corral's servers for Linux, by processor.
    let servers: [String: String]
    /// Which Corral it is for (`Docker.owner`).
    let owner: String

    /// The user in there, without any rights.
    static let uid = 10001
    static let home = "/home/agent"
    static let archive = "corral.tar.gz"

    static let debian = "debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979"
    static let packages = "bash ca-certificates curl git jq less libstdc++6 make patch procps python3 ripgrep unzip xz-utils zip"

    /// A file to fetch: its address and digest for ARM and Intel.
    struct Pin { var arm: (url: String, sha: String), intel: (url: String, sha: String) }

    static let claude = "2.1.358", codex = "0.180.0", opencode = "2.7.0", pi = "1.12.0", node = "24.24.0"
    static let pins: [String: Pin] = [
        "claude": Pin(arm: ("https://downloads.claude.ai/claude-code-releases/\(claude)/linux-arm64/claude", "8e28298e689f84b8fbe66f09ecf9acade601a50383a2bf4631bb33dd1c21c401"),
                      intel: ("https://downloads.claude.ai/claude-code-releases/\(claude)/linux-x64/claude", "b4867406bbf4053e627d466a46dde08b509962e4f0cd240deefc08ed440617d5")),
        "codex": Pin(arm: ("https://github.com/openai/codex/releases/download/rust-v\(codex)/codex-aarch64-unknown-linux-musl.tar.gz", "4ed8e88d543f90fb5d695303f739f3ec50a515cf1d8cf04f6c24e3d5c9b7409c"),
                     intel: ("https://github.com/openai/codex/releases/download/rust-v\(codex)/codex-x86_64-unknown-linux-musl.tar.gz", "5e71d014a798f154f0bf569f7b3b580b6506ddc3981fadbe8c7947c9bb8ea008")),
        "opencode": Pin(arm: ("https://github.com/anomalyco/opencode/releases/download/v\(opencode)/opencode-linux-arm64.tar.gz", "15ed34ebf68256a86b808ccbd99d32e9ab654186487c06d8199acb662edb498a"),
                        intel: ("https://github.com/anomalyco/opencode/releases/download/v\(opencode)/opencode-linux-x64.tar.gz", "da3079ad0a80fa2c4c751ac5a14e1d6f7877f2529cbc417a039fe563e7171c60")),
        "node": Pin(arm: ("https://nodejs.org/dist/v\(node)/node-v\(node)-linux-arm64.tar.xz", "1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31"),
                    intel: ("https://nodejs.org/dist/v\(node)/node-v\(node)-linux-x64.tar.xz", "e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17")),
    ]

    public init(agents: [AgentKind], servers: [String: String], owner: String) {
        self.agents = SandboxSettings.ordered(agents)
        self.servers = servers
        self.owner = owner
    }

    /// Fetched to /tmp/f and checked, then `then` puts it in place.
    private static func fetch(_ what: String, _ then: String) -> String {
        guard let p = pins[what] else { return "" }
        return "RUN case \"$(uname -m)\" in aarch64) u=\(p.arm.url) s=\(p.arm.sha);; x86_64) u=\(p.intel.url) s=\(p.intel.sha);; *) exit 1;; esac"
            + " && curl -fsSL --proto =https --retry 3 -o /tmp/f \"$u\" && echo \"$s  /tmp/f\" | sha256sum -c --quiet - && \(then)"
    }

    private static func install(_ agent: AgentKind) -> [String] {
        switch agent {
        case .shell: []
        case .claude: [fetch("claude", "install -m 755 /tmp/f /usr/local/bin/claude && rm /tmp/f")]
        case .codex: [fetch("codex", "tar -xzf /tmp/f -C /tmp && install -m 755 /tmp/codex-*-musl /usr/local/bin/codex && rm /tmp/f /tmp/codex-*")]
        case .opencode: [fetch("opencode", "tar -xzf /tmp/f -C /tmp opencode && install -m 755 /tmp/opencode /usr/local/bin/opencode && rm /tmp/f /tmp/opencode")]
        // npm checks what it fetches against its registry; what PI itself needs isn't pinned.
        case .pi: [fetch("node", "tar -xJf /tmp/f -C /usr/local --strip-components=1 --no-same-owner && rm /tmp/f"),
                   "RUN npm install -g --ignore-scripts --no-audit --no-fund --loglevel=error @earendil-works/pi-coding-agent@\(pi) && rm -rf /root/.npm"]
        }
    }

    /// What changes most comes last: a new Corral only adds its server.
    public var dockerfile: String {
        ([
            "FROM \(Self.debian)",
            "RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \(Self.packages) >/dev/null && rm -rf /var/lib/apt/lists/*",
            "RUN useradd -m -u \(Self.uid) -s /bin/bash agent",
        ] + agents.flatMap(Self.install) + [
            // No program there starts with other rights than its caller's.
            "RUN find / -xdev -type f -perm /6000 -exec chmod a-s {} +",
            "ADD \(Self.archive) /opt/corral/",
            // `hooks`: each connection keeps the agents' hooks up, where their folders are.
            "RUN touch /opt/corral/hooks && /opt/corral/bin/corral-server check",
            "USER \(Self.uid):\(Self.uid)",
            "WORKDIR \(Self.home)",
            "ENV HOME=\(Self.home) USER=agent SHELL=/bin/bash LANG=C.UTF-8",
            "CMD [\"sh\", \"-c\", \"\(start)\"]",
        ]).joined(separator: "\n") + "\n"
    }

    /// The agents' folders (their hooks go there), and the way to the folders of the Mac.
    private var start: String {
        let folders = agents.compactMap { [.claude: ".claude", .codex: ".codex", .opencode: ".config/opencode", .pi: ".pi/agent"][$0] }
        return "cd && mkdir -p .local/bin \(folders.joined(separator: " ")); [ ! -d \(Docker.folders) ] || ln -sfn \(Docker.folders) Mac; exec sleep infinity"
    }

    /// The same for the same content.
    public var tag: String {
        let all = ([dockerfile, owner] + servers.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }).joined(separator: "\n")
        return "corral-sandbox:" + Docker.short(all)
    }

    /// The step of a build that a line of its output starts.
    static func step(_ line: Substring) -> (at: Int, of: Int)? {
        guard let m = line.firstMatch(of: #/^\#\d+ \[ *(?:[a-z0-9-]+ +)?(\d+)/(\d+)\]/#), let at = Int(m.1), let of = Int(m.2) else { return nil }
        return (at, of)
    }
}
#endif
