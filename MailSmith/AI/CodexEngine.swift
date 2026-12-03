import Foundation

/// The AI engine backed by the user's ChatGPT subscription, through the locally
/// installed OpenAI Codex CLI (`codex exec`).
///
/// Codex is a coding agent; mail is attacker-controlled text. Every request is
/// therefore run with the agent taken apart (see `CodexInvocation.execArguments`):
/// read-only sandbox, approvals impossible, no shell, no web search, the user's
/// config (MCP servers, plugins, hooks, memories) not loaded, nothing persisted,
/// its coding-agent prompt replaced, and an empty temporary directory as the
/// working directory. The model's answer is then treated as untrusted text and
/// only ever parsed into a category, a summary, or a draft body.
final class CodexEngine: AIEngine {
    /// UserDefaults key: explicit path to the `codex` binary.
    static let pathDefaultsKey = "codexPath"
    /// UserDefaults key: model to use instead of the CLI's configured default.
    static let modelDefaultsKey = "codexModel"

    static let readyLabel = "ChatGPT via Codex"
    static let notInstalledMessage =
        "The Codex CLI is not installed. Install OpenAI Codex, or set the path to `codex` in Settings."
    static let notSignedInMessage =
        "Codex is not signed in. Use Sign in with ChatGPT in Settings."

    private let launcher: ProcessLaunching
    private let locator: CodexLocator
    private let modelOverride: @Sendable () -> String?
    private let configuredModel: @Sendable () -> String?
    private let baseEnvironment: [String: String]
    private let home: String
    private let temporaryDirectory: URL
    private let makeNonce: @Sendable () -> String

    convenience init() {
        let environment = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let launcher = SystemProcessLauncher()
        self.init(
            launcher: launcher,
            locator: .standard(launcher: launcher, home: home, environment: environment),
            modelOverride: { UserDefaults.standard.string(forKey: CodexEngine.modelDefaultsKey) },
            configuredModel: {
                let path = CodexEnvironment.codexHome(environment: environment, home: home) + "/config.toml"
                guard let toml = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
                return CodexConfig.topLevelModel(toml: toml)
            },
            environment: environment,
            home: home
        )
    }

    init(launcher: ProcessLaunching,
         locator: CodexLocator,
         modelOverride: @escaping @Sendable () -> String? = { nil },
         configuredModel: @escaping @Sendable () -> String? = { nil },
         environment: [String: String] = [:],
         home: String = NSHomeDirectory(),
         temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         makeNonce: @escaping @Sendable () -> String = { MailPrompts.makeNonce() }) {
        self.launcher = launcher
        self.locator = locator
        self.modelOverride = modelOverride
        self.configuredModel = configuredModel
        self.baseEnvironment = environment
        self.home = home
        self.temporaryDirectory = temporaryDirectory
        self.makeNonce = makeNonce
    }

    // MARK: AIEngine

    func status() async -> AIStatus {
        guard let binary = await locator.locate() else { return .unavailable(Self.notInstalledMessage) }
        let request = ProcessRequest(executable: binary, arguments: CodexInvocation.loginStatusArguments,
                                     environment: CodexEnvironment.make(base: baseEnvironment, binary: binary, home: home))
        do {
            let result = try await launcher.run(request)
            return CodexInvocation.status(exitCode: result.exitCode, output: result.stdoutText + "\n" + result.stderrText)
        } catch {
            return .unavailable("Codex could not be started: \(error.localizedDescription)")
        }
    }

    func triage(_ inputs: [TriageInput]) async throws -> [MessageRef: Triage] {
        guard !inputs.isEmpty else { return [:] }
        let prompt = MailPrompts.triagePrompt(inputs, nonce: makeNonce())
        // Classification is shallow work and runs 25 messages at a time: favour speed.
        let answer = try await exec(prompt: prompt, schema: MailPrompts.triageSchema, reasoningEffort: "low")
        let results = MailPrompts.parseTriage(answer, inputs: inputs)
        if results.isEmpty {
            throw AIError.failed("Codex returned no usable classifications.")
        }
        return results
    }

    func draftReply(thread: [ThreadMessageText], sender: EmailAddress, instruction: String?) async throws -> String {
        guard !thread.isEmpty else { throw AIError.failed("There is no message to reply to.") }
        let prompt = MailPrompts.draftPrompt(thread: thread, sender: sender, instruction: instruction, nonce: makeNonce())
        let answer = try await exec(prompt: prompt, schema: MailPrompts.draftSchema, reasoningEffort: nil)
        let draft = MailPrompts.cleanDraft(answer, sender: sender)
        if draft.isEmpty { throw AIError.failed("Codex returned an empty draft.") }
        return draft
    }

    // MARK: Sign in / out

    /// Runs `codex login`, which opens the browser for "Sign in with ChatGPT", and
    /// returns when it exits successfully. Cancelling the task stops the login.
    static func signIn() async throws {
        try await runAuthCommand(CodexInvocation.loginArguments)
    }

    /// Runs `codex logout`.
    static func signOut() async throws {
        try await runAuthCommand(CodexInvocation.logoutArguments)
    }

    static func runAuthCommand(_ arguments: [String],
                               launcher: ProcessLaunching = SystemProcessLauncher(),
                               locator: CodexLocator? = nil,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               home: String = NSHomeDirectory()) async throws {
        let locator = locator ?? .standard(launcher: launcher, home: home, environment: environment)
        guard let binary = await locator.locate() else { throw AIError.unavailable(notInstalledMessage) }
        let request = ProcessRequest(executable: binary, arguments: arguments,
                                     environment: CodexEnvironment.make(base: environment, binary: binary, home: home))
        let result = try await run(request, with: launcher)
        guard result.exitCode == 0 else {
            throw AIError.failed(CodexInvocation.failureDescription(exitCode: result.exitCode, stderr: result.stderrText))
        }
    }

    // MARK: Running codex exec

    /// Runs one locked-down `codex exec` with `prompt` on stdin and returns the final answer.
    private func exec(prompt: String, schema: String?, reasoningEffort: String?) async throws -> String {
        guard let binary = await locator.locate() else { throw AIError.unavailable(Self.notInstalledMessage) }

        // scratch/            our files, removed afterwards
        //   instructions.md   base instructions
        //   schema.json       answer shape
        //   answer.txt        written by codex
        //   work/             the model's working directory: always empty
        let fileManager = FileManager.default
        let scratch = temporaryDirectory.appendingPathComponent("MailSmith-codex-\(UUID().uuidString)", isDirectory: true)
        let work = scratch.appendingPathComponent("work", isDirectory: true)
        let instructionsFile = scratch.appendingPathComponent("instructions.md")
        let schemaFile = scratch.appendingPathComponent("schema.json")
        let answerFile = scratch.appendingPathComponent("answer.txt")
        do {
            try fileManager.createDirectory(at: work, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            try MailPrompts.systemInstructions.write(to: instructionsFile, atomically: true, encoding: .utf8)
            if let schema { try schema.write(to: schemaFile, atomically: true, encoding: .utf8) }
        } catch {
            try? fileManager.removeItem(at: scratch)
            throw AIError.failed("Could not prepare a temporary directory: \(error.localizedDescription)")
        }
        defer { try? fileManager.removeItem(at: scratch) }

        let model = Self.nonEmpty(modelOverride()) ?? Self.nonEmpty(configuredModel())
        let arguments = CodexInvocation.execArguments(
            workingDirectory: work.path,
            instructionsFile: instructionsFile.path,
            outputFile: answerFile.path,
            schemaFile: schema == nil ? nil : schemaFile.path,
            model: model,
            reasoningEffort: reasoningEffort)
        let request = ProcessRequest(
            executable: binary,
            arguments: arguments,
            environment: CodexEnvironment.make(base: baseEnvironment, binary: binary, home: home),
            workingDirectory: work,
            stdin: Data(prompt.utf8))

        let result = try await Self.run(request, with: launcher)
        guard result.exitCode == 0 else {
            if CodexInvocation.looksSignedOut(result.stderrText) { throw AIError.unavailable(Self.notSignedInMessage) }
            throw AIError.failed(CodexInvocation.failureDescription(exitCode: result.exitCode, stderr: result.stderrText))
        }

        // `--output-last-message` holds only the final answer. Without `--json`, stdout
        // carries the same text, so it is a safe fallback if the file is missing.
        let fromFile = (try? String(contentsOf: answerFile, encoding: .utf8)) ?? ""
        let answer = fromFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? result.stdoutText : fromFile
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIError.failed("Codex finished without an answer. " + CodexInvocation.tail(result.stderrText))
        }
        return answer
    }

    /// Runs the child and maps cancellation (ours or the launcher's) to `AIError.cancelled`.
    private static func run(_ request: ProcessRequest, with launcher: ProcessLaunching) async throws -> ProcessResult {
        do {
            let result = try await launcher.run(request)
            if Task.isCancelled { throw AIError.cancelled }
            return result
        } catch is CancellationError {
            throw AIError.cancelled
        } catch let error as AIError {
            throw error
        } catch {
            if Task.isCancelled { throw AIError.cancelled }
            throw AIError.failed("Codex could not be started: \(error.localizedDescription)")
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// The exact command lines, as pure functions.
enum CodexInvocation {
    static let loginStatusArguments = ["login", "status"]
    static let loginArguments = ["login"]
    static let logoutArguments = ["logout"]

    /// Agent features switched off for every request. Unknown names make the CLI
    /// exit with an error, so a future version that renames one fails closed.
    static let disabledFeatures = [
        "shell_tool", "unified_exec",          // no command execution of any kind
        "plugins", "apps",                     // no connectors or plugin tools
        "memories", "chronicle", "goals",      // nothing remembered between requests
        "hooks",                               // no user hook scripts
        "view_image", "image_generation",
        "multi_agent",                         // no sub-agents
        "computer_use", "browser_use", "in_app_browser",
        "skill_search", "tool_suggest", "sleep_tool", "workspace_dependencies",
    ]

    /// `codex exec` arguments for one request. The prompt is read from stdin (`-`).
    static func execArguments(workingDirectory: String, instructionsFile: String, outputFile: String,
                              schemaFile: String?, model: String?, reasoningEffort: String?) -> [String] {
        var arguments = [
            "exec",
            "--strict-config",          // an override this CLI does not know is an error, not a no-op
            "--ignore-user-config",     // the user's config.toml: MCP servers, plugins, sandbox/approval defaults, notify
            "--ignore-rules",           // user/project execpolicy rules
            "--ephemeral",              // no session files
            "--skip-git-repo-check",    // the working directory is a bare temp directory
            "--color", "never",
            "--sandbox", "read-only",
            "--cd", workingDirectory,
            "-c", "approval_policy=\"never\"",          // nothing can be approved, so nothing escalates
            "-c", "web_search=\"disabled\"",
            "-c", "project_doc_max_bytes=0",            // no project AGENTS.md
            "-c", "allow_login_shell=false",
            "-c", "skills.include_instructions=false",  // no skill catalogue in context
            "-c", "features.multi_agent_v2.disable_native_tools=true",
            "-c", "include_permissions_instructions=false",
            "-c", "include_apps_instructions=false",
            "-c", "include_collaboration_mode_instructions=false",
            "-c", "include_environment_context=false",  // do not tell the model about cwd/shell
            "-c", "model_instructions_file=\(tomlString(instructionsFile))",  // replaces the coding-agent prompt
        ]
        for feature in disabledFeatures { arguments += ["--disable", feature] }
        if let reasoningEffort { arguments += ["-c", "model_reasoning_effort=\(tomlString(reasoningEffort))"] }
        if let model { arguments += ["--model", model] }
        if let schemaFile { arguments += ["--output-schema", schemaFile] }
        arguments += ["--output-last-message", outputFile, "-"]
        return arguments
    }

    /// A TOML basic string literal.
    static func tomlString(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    escaped += String(format: "\\u%04X", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"\(escaped)\""
    }

    /// Interprets `codex login status` (it prints to stderr; exit 0 means signed in).
    static func status(exitCode: Int32, output: String) -> AIStatus {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if exitCode != 0 || lower.contains("not logged in") {
            return .unavailable(CodexEngine.notSignedInMessage)
        }
        guard let range = lower.range(of: "logged in using ") else {
            return .unavailable("Codex did not report its sign-in state" + (text.isEmpty ? "." : ": \(tail(text, limit: 200))"))
        }
        let method = text[range.upperBound...].split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if method.lowercased().hasPrefix("chatgpt") { return .ready(CodexEngine.readyLabel) }
        // Signed in some other way (an API key, say): usable, but say so, since it is billed differently.
        let shown = method.split(separator: " - ").first.map(String.init) ?? method
        return .ready("Codex (\(shown.isEmpty ? "signed in" : shown))")
    }

    static func looksSignedOut(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("not logged in") || lower.contains("please run `codex login`")
            || lower.contains("401 unauthorized")
    }

    static func failureDescription(exitCode: Int32, stderr: String) -> String {
        let detail = tail(stderr)
        return detail.isEmpty ? "codex exited with status \(exitCode)." : "codex exited with status \(exitCode): \(detail)"
    }

    /// The end of the CLI's stderr, where the actual error is (the start echoes the prompt).
    static func tail(_ text: String, limit: Int = 600) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return "…" + String(trimmed.suffix(limit))
    }
}
