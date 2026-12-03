import XCTest
@testable import MailSmith

/// Stands in for the CLI: records requests and answers from a closure.
private final class FakeLauncher: ProcessLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [ProcessRequest] = []
    private let handler: @Sendable (ProcessRequest) async throws -> ProcessResult

    init(_ handler: @escaping @Sendable (ProcessRequest) async throws -> ProcessResult) {
        self.handler = handler
    }

    var requests: [ProcessRequest] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func run(_ request: ProcessRequest) async throws -> ProcessResult {
        lock.lock(); recorded.append(request); lock.unlock()
        return try await handler(request)
    }

    /// Behaves like `codex exec`: writes `answer` to the `--output-last-message` file.
    static func answering(_ answer: String, stdout: String = "") -> FakeLauncher {
        FakeLauncher { request in
            if let flag = request.arguments.firstIndex(of: "--output-last-message") {
                try answer.write(toFile: request.arguments[flag + 1], atomically: true, encoding: .utf8)
            }
            return ProcessResult(exitCode: 0, stdout: Data(stdout.utf8), stderr: Data("OpenAI Codex\n".utf8))
        }
    }

    static func exiting(_ code: Int32, stdout: String = "", stderr: String = "") -> FakeLauncher {
        FakeLauncher { _ in ProcessResult(exitCode: code, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8)) }
    }
}

private func locator(existing: Set<String>, override: String? = nil, shell: String? = nil,
                     home: String = "/Users/t") -> CodexLocator {
    CodexLocator(overridePath: { override }, home: home,
                 isExecutable: { existing.contains($0) }, shellLookup: { shell })
}

final class AICodexEngineTests: XCTestCase {
    private let binary = "/Users/t/.local/bin/codex"
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("AICodexEngineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func engine(_ launcher: FakeLauncher, installed: Bool = true, model: String? = nil,
                        configuredModel: String? = nil) -> CodexEngine {
        CodexEngine(launcher: launcher,
                    locator: locator(existing: installed ? [binary] : []),
                    modelOverride: { model },
                    configuredModel: { configuredModel },
                    environment: ["PATH": "/usr/bin:/bin"],
                    home: "/Users/t",
                    temporaryDirectory: scratch,
                    makeNonce: { "n0nce" })
    }

    private func inputs(_ count: Int) -> [TriageInput] {
        (0..<count).map {
            TriageInput(ref: MessageRef(accountID: "a", id: "m\($0)"), from: EmailAddress(email: "s\($0)@example.com"),
                        subject: "Subject \($0)", snippet: "Snippet \($0)", date: Date(timeIntervalSince1970: 1_780_000_000),
                        accountEmail: "me@example.com")
        }
    }

    private let thread = [ThreadMessageText(from: EmailAddress(name: "Ann", email: "ann@example.com"),
                                            date: Date(timeIntervalSince1970: 1_780_000_000), subject: "Lunch?", text: "Thursday?")]
    private let sender = EmailAddress(name: "Scott", email: "me@example.com")

    // MARK: Binary lookup

    func testLookupPrefersOverrideThenCandidatesInOrderThenShell() async {
        let candidates = CodexLocator.candidatePaths(home: "/Users/t")
        XCTAssertEqual(Array(candidates.prefix(6)), [
            "/Users/t/.local/shims/codex", "/Users/t/.local/bin/codex", "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex", "/Users/t/.npm-global/bin/codex", "/Users/t/.bun/bin/codex",
        ])

        let everything = Set(candidates + ["/custom/codex", "/shell/codex"])
        var found = await locator(existing: everything, override: "/custom/codex", shell: "/shell/codex").locate()
        XCTAssertEqual(found?.path, "/custom/codex")

        found = await locator(existing: everything, shell: "/shell/codex").locate()
        XCTAssertEqual(found?.path, "/Users/t/.local/shims/codex")

        found = await locator(existing: ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "/shell/codex"], shell: "/shell/codex").locate()
        XCTAssertEqual(found?.path, "/opt/homebrew/bin/codex")

        found = await locator(existing: ["/shell/codex"], shell: "/shell/codex").locate()
        XCTAssertEqual(found?.path, "/shell/codex")

        found = await locator(existing: [], shell: "/shell/codex").locate()
        XCTAssertNil(found, "a shell answer that is not executable is not a binary")
    }

    func testLookupExpandsTildeAndSkipsDeadOverride() async {
        var found = await locator(existing: ["/Users/t/tools/codex"], override: "~/tools/codex").locate()
        XCTAssertEqual(found?.path, "/Users/t/tools/codex")

        found = await locator(existing: ["/usr/local/bin/codex"], override: "/gone/codex").locate()
        XCTAssertEqual(found?.path, "/usr/local/bin/codex")
    }

    func testShellLookupIsOnlyAskedWhenNothingElseMatches() async {
        let asked = Counter()
        let withCandidate = CodexLocator(overridePath: { nil }, home: "/Users/t",
                                         isExecutable: { $0 == "/usr/local/bin/codex" },
                                         shellLookup: { asked.increment(); return nil })
        _ = await withCandidate.locate()
        XCTAssertEqual(asked.value, 0)

        let without = CodexLocator(overridePath: { nil }, home: "/Users/t", isExecutable: { _ in false },
                                   shellLookup: { asked.increment(); return nil })
        _ = await without.locate()
        XCTAssertEqual(asked.value, 1)
    }

    func testParseShellLookupTakesLastAbsolutePath() {
        XCTAssertEqual(CodexLocator.parseShellLookup("Welcome back!\n/Users/t/.local/shims/codex\n"), "/Users/t/.local/shims/codex")
        XCTAssertNil(CodexLocator.parseShellLookup("codex not found\n"))
        XCTAssertNil(CodexLocator.parseShellLookup(""))
    }

    func testChildEnvironmentGetsAUsablePath() {
        let environment = CodexEnvironment.make(base: ["PATH": "/usr/bin:/bin", "KEEP": "1"],
                                                binary: URL(fileURLWithPath: "/Users/t/.local/shims/codex"), home: "/Users/t")
        let path = environment["PATH"]!.split(separator: ":").map(String.init)
        XCTAssertEqual(path.first, "/Users/t/.local/shims")
        XCTAssertTrue(path.contains("/opt/homebrew/bin"))
        XCTAssertTrue(path.contains("/usr/bin") && path.contains("/bin"))
        XCTAssertEqual(Set(path).count, path.count, "no duplicate PATH entries")
        XCTAssertEqual(environment["HOME"], "/Users/t")
        XCTAssertEqual(environment["KEEP"], "1")

        let empty = CodexEnvironment.make(base: [:], binary: URL(fileURLWithPath: "/x/codex"), home: "/Users/t")
        XCTAssertTrue(empty["PATH"]!.contains("/usr/bin"))
    }

    func testConfiguredModelComesFromTopLevelOnly() {
        XCTAssertEqual(CodexConfig.topLevelModel(toml: "# c\nmodel = \"gpt-x.1\"\nmodel_reasoning_effort = \"high\"\n[profiles.a]\nmodel = \"other\"\n"), "gpt-x.1")
        XCTAssertEqual(CodexConfig.topLevelModel(toml: "model = 'm-1' # mine\n"), "m-1")
        XCTAssertNil(CodexConfig.topLevelModel(toml: "[profiles.a]\nmodel = \"other\"\n"))
        XCTAssertNil(CodexConfig.topLevelModel(toml: "model = \"local\"\nmodel_provider = \"ollama\"\n"))
        XCTAssertNil(CodexConfig.topLevelModel(toml: "model = \"a b; rm\"\n"))
        XCTAssertNil(CodexConfig.topLevelModel(toml: ""))
    }

    // MARK: Invocation

    func testExecArgumentsLockTheAgentDown() {
        let arguments = CodexInvocation.execArguments(workingDirectory: "/tmp/w", instructionsFile: "/tmp/i \"q\".md",
                                                      outputFile: "/tmp/o.txt", schemaFile: "/tmp/s.json",
                                                      model: nil, reasoningEffort: "low")
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).map { arguments[$0 + 1] }
        }
        let overrides = arguments.indices.filter { arguments[$0] == "-c" }.map { arguments[$0 + 1] }
        let disabled = arguments.indices.filter { arguments[$0] == "--disable" }.map { arguments[$0 + 1] }

        XCTAssertEqual(arguments.first, "exec")
        XCTAssertEqual(arguments.last, "-", "the prompt is read from stdin")
        for flag in ["--strict-config", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--skip-git-repo-check"] {
            XCTAssertTrue(arguments.contains(flag), "\(flag) missing")
        }
        XCTAssertEqual(value(after: "--sandbox"), "read-only")
        XCTAssertEqual(value(after: "--cd"), "/tmp/w")
        XCTAssertEqual(value(after: "--output-schema"), "/tmp/s.json")
        XCTAssertEqual(value(after: "--output-last-message"), "/tmp/o.txt")
        XCTAssertTrue(overrides.contains("approval_policy=\"never\""))
        XCTAssertTrue(overrides.contains("web_search=\"disabled\""))
        XCTAssertTrue(overrides.contains("project_doc_max_bytes=0"))
        XCTAssertTrue(overrides.contains("model_reasoning_effort=\"low\""))
        XCTAssertTrue(overrides.contains("model_instructions_file=\"/tmp/i \\\"q\\\".md\""))
        for feature in ["shell_tool", "unified_exec", "plugins", "apps", "memories", "hooks", "multi_agent", "computer_use", "browser_use"] {
            XCTAssertTrue(disabled.contains(feature), "\(feature) is not disabled")
        }
        XCTAssertFalse(arguments.contains("--model"), "no model is named unless one is configured")
        XCTAssertFalse(arguments.contains { $0.contains("danger") || $0 == "--search" || $0 == "--json" })
    }

    func testModelAndEffortAreOptional() {
        var arguments = CodexInvocation.execArguments(workingDirectory: "/w", instructionsFile: "/i", outputFile: "/o",
                                                      schemaFile: nil, model: "gpt-x", reasoningEffort: nil)
        XCTAssertEqual(arguments.firstIndex(of: "--model").map { arguments[$0 + 1] }, "gpt-x")
        XCTAssertFalse(arguments.contains("--output-schema"))
        XCTAssertFalse(arguments.contains { $0.hasPrefix("model_reasoning_effort") })
        arguments = CodexInvocation.execArguments(workingDirectory: "/w", instructionsFile: "/i", outputFile: "/o",
                                                  schemaFile: nil, model: nil, reasoningEffort: nil)
        XCTAssertEqual(Array(arguments.suffix(3)), ["--output-last-message", "/o", "-"])
    }

    // MARK: Status

    func testStatusReadyWhenSignedInWithChatGPT() async {
        let launcher = FakeLauncher.exiting(0, stderr: "Logged in using ChatGPT\n")
        let status = await engine(launcher).status()
        XCTAssertEqual(status, .ready("ChatGPT via Codex"))
        XCTAssertEqual(launcher.requests.first?.arguments, ["login", "status"])
        XCTAssertEqual(launcher.requests.first?.executable.path, binary)
        XCTAssertNil(launcher.requests.first?.stdin)
    }

    func testStatusUnavailableWhenNotInstalledOrSignedOut() async {
        let neverRun = FakeLauncher.exiting(0)
        var status = await engine(neverRun, installed: false).status()
        XCTAssertEqual(status, .unavailable(CodexEngine.notInstalledMessage))
        XCTAssertTrue(neverRun.requests.isEmpty)

        status = await engine(.exiting(1, stderr: "Not logged in\n")).status()
        XCTAssertEqual(status, .unavailable(CodexEngine.notSignedInMessage))

        status = await engine(FakeLauncher { _ in throw CocoaError(.fileNoSuchFile) }).status()
        guard case .unavailable(let why) = status else { return XCTFail("expected unavailable") }
        XCTAssertTrue(why.contains("could not be started"))
    }

    func testStatusNamesOtherSignInMethodsWithoutLeakingKeys() {
        XCTAssertEqual(CodexInvocation.status(exitCode: 0, output: "Logged in using an API key - sk-proj-***ABCD"),
                       .ready("Codex (an API key)"))
        guard case .unavailable = CodexInvocation.status(exitCode: 0, output: "") else { return XCTFail() }
    }

    // MARK: Triage and drafts through the fake CLI

    func testTriageSendsPromptOnStdinFromAnEmptyDirectoryAndMapsResults() async throws {
        let scratch = self.scratch!
        let observed = Box<(workExists: Bool, workEntries: [String], instructions: String, schema: String)?>(nil)
        let launcher = FakeLauncher { request in
            let arguments = request.arguments
            let work = request.workingDirectory!.path
            func value(_ flag: String) -> String { arguments[arguments.firstIndex(of: flag)! + 1] }
            let instructionsOverride = arguments.first { $0.hasPrefix("model_instructions_file=") }!
            let instructionsPath = String(instructionsOverride.dropFirst("model_instructions_file=\"".count).dropLast())
            var isDirectory: ObjCBool = false
            observed.value = (
                FileManager.default.fileExists(atPath: work, isDirectory: &isDirectory) && isDirectory.boolValue,
                (try? FileManager.default.contentsOfDirectory(atPath: work)) ?? ["<unreadable>"],
                (try? String(contentsOfFile: instructionsPath, encoding: .utf8)) ?? "",
                (try? String(contentsOfFile: value("--output-schema"), encoding: .utf8)) ?? "")
            try #"{"results":[{"index":1,"category":"promotion","summary":"A sale."},{"index":0,"category":"needsReply","summary":"Asks a question."},{"index":7,"category":"fyi","summary":"ghost"}]}"#
                .write(toFile: value("--output-last-message"), atomically: true, encoding: .utf8)
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let messages = inputs(3)
        let results = try await engine(launcher).triage(messages)

        XCTAssertEqual(results, [messages[0].ref: Triage(category: .needsReply, summary: "Asks a question."),
                                 messages[1].ref: Triage(category: .promotion, summary: "A sale.")])

        let request = try XCTUnwrap(launcher.requests.first)
        XCTAssertEqual(launcher.requests.count, 1)
        XCTAssertEqual(request.executable.path, binary)
        XCTAssertEqual(String(decoding: request.stdin ?? Data(), as: UTF8.self), MailPrompts.triagePrompt(messages, nonce: "n0nce"))
        XCTAssertEqual(request.arguments.firstIndex(of: "--cd").map { request.arguments[$0 + 1] }, request.workingDirectory?.path)
        XCTAssertTrue(request.arguments.contains("model_reasoning_effort=\"low\""))
        XCTAssertTrue(request.workingDirectory!.path.hasPrefix(scratch.path))
        XCTAssertEqual(request.environment["PATH"]?.split(separator: ":").first.map(String.init), "/Users/t/.local/bin")

        let seen = try XCTUnwrap(observed.value)
        XCTAssertTrue(seen.workExists)
        XCTAssertEqual(seen.workEntries, [], "the model's working directory must be empty")
        XCTAssertEqual(seen.instructions, MailPrompts.systemInstructions)
        XCTAssertEqual(seen.schema, MailPrompts.triageSchema)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [], "temp files are removed afterwards")
    }

    func testTriageOfNothingDoesNotRunTheCLI() async throws {
        let launcher = FakeLauncher.answering("[]")
        let results = try await engine(launcher).triage([])
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(launcher.requests.isEmpty)
    }

    func testModelPrecedenceIsUserDefaultThenCodexConfigThenCLIDefault() async throws {
        let answer = #"[{"index":0,"category":"fyi","summary":"s"}]"#
        func modelArgument(_ launcher: FakeLauncher) -> String? {
            let arguments = launcher.requests[0].arguments
            return arguments.firstIndex(of: "--model").map { arguments[$0 + 1] }
        }
        var launcher = FakeLauncher.answering(answer)
        _ = try await engine(launcher, model: " mine ", configuredModel: "theirs").triage(inputs(1))
        XCTAssertEqual(modelArgument(launcher), "mine")

        launcher = FakeLauncher.answering(answer)
        _ = try await engine(launcher, model: "", configuredModel: "theirs").triage(inputs(1))
        XCTAssertEqual(modelArgument(launcher), "theirs")

        launcher = FakeLauncher.answering(answer)
        _ = try await engine(launcher).triage(inputs(1))
        XCTAssertNil(modelArgument(launcher))
    }

    func testAnswerFallsBackToStdoutWhenNoFileWasWritten() async throws {
        let launcher = FakeLauncher.exiting(0, stdout: "```json\n[{\"index\":0,\"category\":\"receipt\",\"summary\":\"Invoice.\"}]\n```\n")
        let messages = inputs(1)
        let results = try await engine(launcher).triage(messages)
        XCTAssertEqual(results, [messages[0].ref: Triage(category: .receipt, summary: "Invoice.")])
    }

    func testDraftReplyReturnsCleanBodyAndUsesNoEffortOverride() async throws {
        let launcher = FakeLauncher.answering(#"{"body":"Subject: Re: Lunch?\n\nHi Ann,\n\nThursday works.\n\n[Your Name]"}"#)
        let draft = try await engine(launcher).draftReply(thread: thread, sender: sender, instruction: "accept")
        XCTAssertEqual(draft, "Hi Ann,\n\nThursday works.\n\nScott")

        let request = try XCTUnwrap(launcher.requests.first)
        XCTAssertEqual(String(decoding: request.stdin ?? Data(), as: UTF8.self),
                       MailPrompts.draftPrompt(thread: thread, sender: sender, instruction: "accept", nonce: "n0nce"))
        XCTAssertFalse(request.arguments.contains { $0.hasPrefix("model_reasoning_effort") })
        XCTAssertTrue(request.arguments.contains("--output-schema"))
    }

    // MARK: Failure and cancellation mapping

    func testNonZeroExitBecomesFailedWithStderrTail() async {
        let noise = String(repeating: "prompt echo line\n", count: 200)
        let launcher = FakeLauncher.exiting(1, stderr: noise + "ERROR: stream disconnected: usage limit reached\n")
        do {
            _ = try await engine(launcher).triage(inputs(2))
            XCTFail("expected a failure")
        } catch AIError.failed(let why) {
            XCTAssertTrue(why.contains("status 1"))
            XCTAssertTrue(why.hasSuffix("usage limit reached"))
            XCTAssertLessThan(why.count, 700, "only the tail of stderr is reported")
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
    }

    func testSignedOutExitBecomesUnavailable() async {
        do {
            _ = try await engine(.exiting(1, stderr: "Error: Not logged in. Please run `codex login`.")).draftReply(thread: thread, sender: sender, instruction: nil)
            XCTFail("expected a failure")
        } catch AIError.unavailable(let why) {
            XCTAssertEqual(why, CodexEngine.notSignedInMessage)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testMissingBinaryBecomesUnavailable() async {
        do {
            _ = try await engine(.answering("[]"), installed: false).triage(inputs(1))
            XCTFail("expected a failure")
        } catch AIError.unavailable(let why) {
            XCTAssertEqual(why, CodexEngine.notInstalledMessage)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testUnusableAnswersBecomeFailed() async {
        for launcher in [FakeLauncher.answering("I'm sorry, I can't."), .exiting(0), .answering(#"{"results":[]}"#)] {
            do {
                _ = try await engine(launcher).triage(inputs(1))
                XCTFail("expected a failure")
            } catch AIError.failed {
            } catch {
                XCTFail("wrong error: \(error)")
            }
        }
        do {
            _ = try await engine(.answering(#"{"body":"  "}"#)).draftReply(thread: thread, sender: sender, instruction: nil)
            XCTFail("expected a failure")
        } catch AIError.failed {
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testLaunchErrorBecomesFailed() async {
        do {
            _ = try await engine(FakeLauncher { _ in throw CocoaError(.fileNoSuchFile) }).triage(inputs(1))
            XCTFail("expected a failure")
        } catch AIError.failed(let why) {
            XCTAssertTrue(why.contains("could not be started"))
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testLauncherCancellationBecomesCancelled() async {
        do {
            _ = try await engine(FakeLauncher { _ in throw CancellationError() }).triage(inputs(1))
            XCTFail("expected cancellation")
        } catch AIError.cancelled {
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testCancellingTheTaskCancelsTheRequest() async {
        let started = expectation(description: "child started")
        let launcher = FakeLauncher { _ in
            started.fulfill()
            try await Task.sleep(nanoseconds: 60_000_000_000)   // a child that would run for a minute
            return ProcessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        let subject = engine(launcher)
        let messages = inputs(1)
        let task = Task { try await subject.triage(messages) }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch AIError.cancelled {
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
    }

    // MARK: Sign in / out

    func testAuthCommandsRunLoginAndLogout() async throws {
        let launcher = FakeLauncher.exiting(0)
        let found = locator(existing: [binary])
        try await CodexEngine.runAuthCommand(CodexInvocation.loginArguments, launcher: launcher, locator: found,
                                             environment: [:], home: "/Users/t")
        try await CodexEngine.runAuthCommand(CodexInvocation.logoutArguments, launcher: launcher, locator: found,
                                             environment: [:], home: "/Users/t")
        XCTAssertEqual(launcher.requests.map(\.arguments), [["login"], ["logout"]])
        XCTAssertEqual(launcher.requests.map(\.executable.path), [binary, binary])
    }

    func testAuthCommandFailureAndCancellationMapping() async {
        let found = locator(existing: [binary])
        do {
            try await CodexEngine.runAuthCommand(["login"], launcher: FakeLauncher.exiting(1, stderr: "Login cancelled"),
                                                 locator: found, environment: [:], home: "/Users/t")
            XCTFail("expected a failure")
        } catch AIError.failed(let why) {
            XCTAssertTrue(why.contains("Login cancelled"))
        } catch { XCTFail("wrong error: \(error)") }

        do {
            try await CodexEngine.runAuthCommand(["login"], launcher: FakeLauncher { _ in throw CancellationError() },
                                                 locator: found, environment: [:], home: "/Users/t")
            XCTFail("expected cancellation")
        } catch AIError.cancelled {
        } catch { XCTFail("wrong error: \(error)") }

        do {
            try await CodexEngine.runAuthCommand(["login"], launcher: FakeLauncher.exiting(0),
                                                 locator: locator(existing: []), environment: [:], home: "/Users/t")
            XCTFail("expected unavailable")
        } catch AIError.unavailable {
        } catch { XCTFail("wrong error: \(error)") }
    }
}

/// The real launcher against `/bin/sh`: pipes, stdin, exit codes, cancellation.
final class AIProcessLauncherTests: XCTestCase {
    private func shell(_ script: String, stdin: Data? = nil) -> ProcessRequest {
        ProcessRequest(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                       environment: ["PATH": "/usr/bin:/bin"], stdin: stdin)
    }

    func testCapturesBothStreamsExitCodeAndStdin() async throws {
        let result = try await SystemProcessLauncher().run(shell("cat; echo err >&2; exit 7", stdin: Data("hello".utf8)))
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.stdoutText, "hello")
        XCTAssertEqual(result.stderrText, "err\n")
    }

    func testLargeOutputOnBothPipesDoesNotDeadlock() async throws {
        // Far more than a pipe buffer (64 KB) on each stream, with 1 MB arriving on stdin.
        let input = Data(repeating: 0x61, count: 1_000_000)
        let script = "cat >/dev/null; head -c 600000 /dev/zero | tr '\\0' 'e' >&2; head -c 600000 /dev/zero | tr '\\0' 'o'"
        let result = try await SystemProcessLauncher().run(shell(script, stdin: input))
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.count, 600_000)
        XCTAssertEqual(result.stderr.count, 600_000)
    }

    func testChildThatIgnoresStdinDoesNotKillUs() async throws {
        let result = try await SystemProcessLauncher().run(shell("echo done", stdin: Data(repeating: 0x61, count: 2_000_000)))
        XCTAssertEqual(result.stdoutText, "done\n")
    }

    func testWorkingDirectoryAndEnvironmentAreApplied() async throws {
        var request = shell("pwd -P; echo $MARK")
        request.workingDirectory = URL(fileURLWithPath: "/private/tmp")
        request.environment["MARK"] = "m1"
        let result = try await SystemProcessLauncher().run(request)
        XCTAssertEqual(result.stdoutText, "/private/tmp\nm1\n")
    }

    func testReturnsWhenABackgroundHelperKeepsThePipesOpen() async throws {
        let began = Date()
        let result = try await SystemProcessLauncher(drainGrace: 0.5).run(shell("sleep 30 & echo started"))
        XCTAssertEqual(result.stdoutText, "started\n")
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
    }

    func testMissingExecutableThrows() async {
        let request = ProcessRequest(executable: URL(fileURLWithPath: "/nonexistent/codex"), arguments: [], environment: [:])
        do {
            _ = try await SystemProcessLauncher().run(request)
            XCTFail("expected an error")
        } catch is CancellationError {
            XCTFail("not a cancellation")
        } catch {}
    }

    func testCancellationTerminatesTheChild() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("launcher-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: marker) }
        let request = shell("echo $$ > '\(marker.path)'; exec sleep 300")
        let task = Task { try await SystemProcessLauncher().run(request) }

        var pid: pid_t?
        for _ in 0..<200 where pid == nil {
            try await Task.sleep(nanoseconds: 25_000_000)
            pid = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let child = try XCTUnwrap(pid, "the child never started")
        XCTAssertEqual(kill(child, 0), 0, "child should be running")

        let began = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        XCTAssertEqual(kill(child, 0), -1, "child should be gone")
    }

    func testAlreadyCancelledTaskNeverStartsTheChild() async {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("launcher-\(UUID().uuidString).ran")
        let request = shell("touch '\(marker.path)'")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SystemProcessLauncher().run(request)
        }
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
