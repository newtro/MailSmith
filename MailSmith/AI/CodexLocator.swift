import Foundation

/// Finds the `codex` binary. A GUI app does not inherit the shell's PATH, so this
/// checks a user override, then the usual install locations, then asks a login shell.
struct CodexLocator: Sendable {
    /// The user's explicit path (UserDefaults `codexPath`), if any.
    var overridePath: @Sendable () -> String?
    var home: String
    var isExecutable: @Sendable (String) -> Bool
    /// Last resort: the path a login shell resolves `codex` to.
    var shellLookup: @Sendable () async -> String?

    /// Install locations in the order they are tried.
    static func candidatePaths(home: String) -> [String] {
        [
            "\(home)/.local/shims",
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin",
            "\(home)/.volta/bin",
            "\(home)/.cargo/bin",
            "\(home)/bin",
            "/opt/local/bin",
            "\(home)/.codex/packages/standalone/current/bin",
        ].map { "\($0)/codex" }
    }

    static func expand(_ path: String, home: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") { return home + trimmed.dropFirst(1) }
        return trimmed
    }

    /// Picks the path out of `command -v codex` output. A login shell can print
    /// banners first, so the last line that is an absolute path wins.
    static func parseShellLookup(_ output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") }
    }

    func locate() async -> URL? {
        if let raw = overridePath() {
            let path = Self.expand(raw, home: home)
            if !path.isEmpty, isExecutable(path) { return URL(fileURLWithPath: path) }
        }
        for path in Self.candidatePaths(home: home) where isExecutable(path) {
            return URL(fileURLWithPath: path)
        }
        if let path = await shellLookup(), isExecutable(path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// The locator the app uses.
    static func standard(launcher: ProcessLaunching = SystemProcessLauncher(),
                         home: String = NSHomeDirectory(),
                         environment: [String: String] = ProcessInfo.processInfo.environment) -> CodexLocator {
        CodexLocator(
            overridePath: { UserDefaults.standard.string(forKey: CodexEngine.pathDefaultsKey) },
            home: home,
            isExecutable: { path in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue
                    && FileManager.default.isExecutableFile(atPath: path)
            },
            shellLookup: {
                // `-l` reads .zprofile; `-i` adds .zshrc, where many people set PATH.
                for flags in ["-lc", "-ilc"] {
                    let request = ProcessRequest(executable: URL(fileURLWithPath: "/bin/zsh"),
                                                 arguments: [flags, "command -v codex"],
                                                 environment: environment)
                    if let result = try? await launcher.run(request), result.exitCode == 0,
                       let path = parseShellLookup(result.stdoutText) {
                        return path
                    }
                }
                return nil
            }
        )
    }
}

enum CodexEnvironment {
    /// The child's environment: the app's own, with a PATH that works when the app
    /// was started from Finder (launchd gives GUI apps only /usr/bin:/bin:/usr/sbin:/sbin).
    /// The binary's own directory goes first so a shim finds its sibling tools.
    static func make(base: [String: String], binary: URL, home: String) -> [String: String] {
        var environment = base
        var path: [String] = [
            binary.deletingLastPathComponent().path,
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        path += (base["PATH"] ?? "").split(separator: ":").map(String.init)
        path += ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        environment["PATH"] = path.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        if (environment["HOME"] ?? "").isEmpty { environment["HOME"] = home }
        return environment
    }

    /// Where Codex keeps its config and credentials.
    static func codexHome(environment: [String: String], home: String) -> String {
        if let custom = environment["CODEX_HOME"], !custom.isEmpty { return custom }
        return "\(home)/.codex"
    }
}

enum CodexConfig {
    /// The `model` the user set at the top level of `config.toml`, or nil.
    ///
    /// The engine runs the CLI with `--ignore-user-config` (that file also holds the
    /// user's MCP servers, plugins and sandbox defaults, none of which may apply to
    /// mail). Reading just this one key keeps "use the model I configured" working.
    /// Returns nil when a custom `model_provider` is set, since the provider table
    /// is ignored too and the model name would not mean anything to the default one.
    static func topLevelModel(toml: String) -> String? {
        var model: String?
        for rawLine in toml.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }          // first table: top level is over
            if line.hasPrefix("#") || line.isEmpty { continue }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if key == "model_provider" { return nil }
            if key == "model", let parsed = quotedString(value) { model = parsed }
        }
        return model
    }

    private static func quotedString(_ value: String) -> String? {
        guard let quote = value.first, quote == "\"" || quote == "'" else { return nil }
        let rest = value.dropFirst()
        guard let end = rest.firstIndex(of: quote) else { return nil }
        let inner = String(rest[..<end])
        // A model id is a plain token; anything exotic is not worth guessing at.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:/"))
        guard !inner.isEmpty, inner.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return inner
    }
}
