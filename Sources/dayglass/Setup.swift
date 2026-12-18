import DayglassCore
import Foundation

final class SetupCoordinator {
    enum Mode: String {
        case all
        case hooks
        case telemetry
    }

    private let dataRoot: URL
    private let home: URL
    private let fileManager = FileManager.default
    private var signedWith: String?

    init(dataRoot: URL, home: URL? = nil) {
        self.dataRoot = dataRoot
        let configuredHome = ProcessInfo.processInfo.environment["DAYGLASS_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        self.home = home ?? configuredHome ?? FileManager.default.homeDirectoryForCurrentUser
    }

    func run(mode: Mode) throws {
        if mode == .all || mode == .hooks { try installHooks() }
        if mode == .all || mode == .telemetry { try installTelemetry() }
        if mode == .all {
            try createBaseFiles()
            try installLaunchAgents()
            addTimeMachineExclusion()
            printGHStatus()
            printSigningInstructions()
        }
        print("dayglass setup \(mode.rawValue) complete")
    }

    private func installHooks() throws {
        let claudeURL = home.appendingPathComponent(".claude/settings.json")
        try updateJSON(at: claudeURL) { root in
            var hooks = try object(root["hooks"], key: "hooks", path: claudeURL)
            for event in hookEvents {
                var entries = try array(hooks[event], key: event, path: claudeURL)
                // additionalContext is dropped when SessionStart runs async.
                let asynchronous = event != "SessionStart"
                if !asynchronous {
                    entries = entries.map { setDayglassAsync($0, asynchronous: false) }
                }
                if !entries.contains(where: containsDayglassHook) {
                    entries.append(["hooks": [["type": "command", "command": "dayglass hook claude", "async": asynchronous]]])
                }
                hooks[event] = entries
            }
            root["hooks"] = hooks
        }

        let codexURL = home.appendingPathComponent(".codex/hooks.json")
        try updateJSON(at: codexURL) { root in
            var features = try object(root["features"], key: "features", path: codexURL)
            features["hooks"] = true
            root["features"] = features
            var hooks = try object(root["hooks"], key: "hooks", path: codexURL)
            for event in hookEvents {
                var entries = try array(hooks[event], key: event, path: codexURL)
                // Same synchronous SessionStart as Claude. Codex may ignore additionalContext.
                let asynchronous = event != "SessionStart"
                if !asynchronous {
                    entries = entries.map { setDayglassAsync($0, asynchronous: false) }
                }
                if !entries.contains(where: containsDayglassHook) {
                    entries.append(["command": "dayglass hook codex", "async": asynchronous])
                }
                hooks[event] = entries
            }
            root["hooks"] = hooks
        }
    }

    private func installTelemetry() throws {
        let claudeURL = home.appendingPathComponent(".claude/settings.json")
        try updateJSON(at: claudeURL) { root in
            var env = try object(root["env"], key: "env", path: claudeURL)
            env["CLAUDE_CODE_ENABLE_TELEMETRY"] = "1"
            env["OTEL_METRICS_EXPORTER"] = "otlp"
            env["OTEL_LOGS_EXPORTER"] = "otlp"
            env["OTEL_EXPORTER_OTLP_PROTOCOL"] = "http/json"
            env["OTEL_EXPORTER_OTLP_ENDPOINT"] = "http://127.0.0.1:4318"
            root["env"] = env
        }

        let codexURL = home.appendingPathComponent(".codex/config.toml")
        try fileManager.createDirectory(at: codexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = fileManager.fileExists(atPath: codexURL.path) ? try String(contentsOf: codexURL, encoding: .utf8) : ""
        guard !codexConfigHasOTel(existing) else { return }
        let block = """

        [otel]
        exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/logs", protocol = "json" } }
        metrics_exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/metrics", protocol = "json" } }
        """
        try (existing + block).write(to: codexURL, atomically: true, encoding: .utf8)
    }

    private func createBaseFiles() throws {
        try fileManager.createDirectory(at: dataRoot.appendingPathComponent("otlp", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: dataRoot.appendingPathComponent("state", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: dataRoot.appendingPathComponent("run", isDirectory: true), withIntermediateDirectories: true)

        let sourceURL = dataRoot.appendingPathComponent("source.json")
        if !fileManager.fileExists(atPath: sourceURL.path) {
            let source: [String: Any] = [
                "schemaVersion": 1,
                "sourceId": UUID().uuidString.lowercased(),
                "platform": "macOS",
                "createdAt": ISO8601DateFormatter().string(from: Date()),
            ]
            try writeJSON(source, to: sourceURL)
        }

        let projectsURL = home.appendingPathComponent(".config/dayglass/projects.toml")
        if !fileManager.fileExists(atPath: projectsURL.path) {
            try fileManager.createDirectory(at: projectsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try """
            # Add one [[project]] block per repository.
            # [[project]]
            # code = "EXAMPLE"
            # name = "Example project"
            # git = ["*github.com/Gigooo-organization/example*"]
            """.write(to: projectsURL, atomically: true, encoding: .utf8)
        }
        try installSkill()
    }

    private func installSkill() throws {
        let skills = [
            (name: "dayglass-report", contents: dayglassReportSkill),
            (name: "dayglass-search", contents: dayglassSearchSkill),
        ]
        for skill in skills {
            for root in [home.appendingPathComponent(".claude/skills"), home.appendingPathComponent(".codex/skills")] {
                let location = root.appendingPathComponent("\(skill.name)/SKILL.md")
                try fileManager.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fileManager.fileExists(atPath: location.path) {
                    try (skill.contents + "\n").write(to: location, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    private func installLaunchAgents() throws {
        let binary = home.appendingPathComponent(".local/libexec/dayglass")
        // CommandLine.arguments[0] is whatever the shell typed: a PATH lookup
        // leaves it as the bare word `dayglass`, which resolves against the
        // working directory and copies a file that is not there.
        let current = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
        try fileManager.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        let logRoot = dataRoot.appendingPathComponent("state", isDirectory: true).path
        let plists: [(label: String, contents: String)] = [
            ("com.gigooo.dayglass.daemon", launchdPlist(label: "com.gigooo.dayglass.daemon", arguments: ["daemon"], binary: binary.path, logRoot: logRoot)),
            ("com.gigooo.dayglass.serve", launchdPlist(label: "com.gigooo.dayglass.serve", arguments: ["serve"], binary: binary.path, logRoot: logRoot)),
            ("com.gigooo.dayglass.sync", periodicLaunchdPlist(label: "com.gigooo.dayglass.sync", arguments: ["sync", "github"], binary: binary.path, logRoot: logRoot)),
            ("com.gigooo.dayglass.reap", periodicLaunchdPlist(label: "com.gigooo.dayglass.reap", arguments: ["reap"], binary: binary.path, logRoot: logRoot)),
        ]

        // Stop the agents before replacing the binary they run, so the fresh
        // copy is what comes back up.
        for plist in plists { bootout(label: plist.label) }
        try fileManager.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        if current.path != binary.path {
            if fileManager.fileExists(atPath: binary.path) { try fileManager.removeItem(at: binary) }
            try fileManager.copyItem(at: current, to: binary)
        }
        signedWith = signInstalledBinary(binary)
        for plist in plists {
            let url = launchAgents.appendingPathComponent("\(plist.label).plist")
            try plist.contents.write(to: url, atomically: true, encoding: .utf8)
            bootstrap(plist: url, label: plist.label)
        }
    }

    private var launchdDomain: String { "gui/\(getuid())" }

    /// Keychain identity used to sign the installed binary. `DAYGLASS_SIGN_IDENTITY=""` keeps ad hoc signing.
    private var signingIdentity: String {
        ProcessInfo.processInfo.environment["DAYGLASS_SIGN_IDENTITY"] ?? "dayglass-selfsigned"
    }

    /// Accessibility approval is tied to the signature's designated requirement. Ad hoc signing
    /// makes that the binary's hash, so every update drops the approval. Signing with the same
    /// certificate makes it "identifier dayglass + this certificate", which survives updates.
    /// The certificate does not need to be trusted for that, so setup creates one locally.
    /// Any failure falls back to the ad hoc copy instead of aborting setup.
    private func signInstalledBinary(_ binary: URL) -> String? {
        let identity = signingIdentity
        guard !identity.isEmpty else { return nil }
        do {
            if !(try hasSigningIdentity(identity)) {
                try createSigningIdentity(identity)
                print("Created code signing certificate \(identity) in your login keychain.")
            }
            print("Signing ~/.local/libexec/dayglass with \(identity). If Keychain asks to let codesign use it, choose Always Allow.")
            _ = try CommandRunner.data(["codesign", "--force", "--sign", identity, "--identifier", "dayglass", binary.path])
            return identity
        } catch {
            print("Signing skipped (\(error)); the binary stays ad hoc signed.")
            return nil
        }
    }

    private func hasSigningIdentity(_ identity: String) throws -> Bool {
        // Without -v: the self-signed certificate is untrusted, which codesign and TCC accept.
        let output = try CommandRunner.data(["security", "find-identity", "-p", "codesigning"])
        return String(decoding: output, as: UTF8.self).contains("\"\(identity)\"")
    }

    private func createSigningIdentity(_ identity: String) throws {
        let directory = fileManager.temporaryDirectory.appendingPathComponent("dayglass-cert-\(UUID().uuidString)")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: directory) }
        let config = directory.appendingPathComponent("req.cnf")
        let key = directory.appendingPathComponent("key.pem")
        let certificate = directory.appendingPathComponent("cert.pem")
        let bundle = directory.appendingPathComponent("identity.p12")
        let password = UUID().uuidString
        try """
        [req]
        distinguished_name = dn
        x509_extensions = ext
        prompt = no
        [dn]
        CN = \(identity)
        [ext]
        keyUsage = critical, digitalSignature
        extendedKeyUsage = critical, codeSigning
        basicConstraints = critical, CA:false
        """.write(to: config, atomically: true, encoding: .utf8)
        // /usr/bin/openssl (LibreSSL) ships with macOS and writes a PKCS#12 that `security import` reads.
        _ = try CommandRunner.data(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
                                    "-config", config.path, "-keyout", key.path, "-out", certificate.path])
        _ = try CommandRunner.data(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", key.path, "-in", certificate.path,
                                    "-name", identity, "-out", bundle.path, "-passout", "pass:\(password)"])
        _ = try CommandRunner.data(["security", "import", bundle.path, "-P", password, "-T", "/usr/bin/codesign"])
    }

    private func bootout(label: String) {
        // Fails when the agent was never loaded; that is the normal first run.
        _ = try? CommandRunner.data(["launchctl", "bootout", "\(launchdDomain)/\(label)"])
    }

    private func bootstrap(plist: URL, label: String) {
        // bootout returns before launchd has finished tearing the job down, and
        // a KeepAlive agent may be respawning meanwhile; bootstrapping into a
        // domain that still holds the label fails with EIO. Retry until it goes.
        var lastError: Error?
        for attempt in 0..<10 {
            do {
                _ = try CommandRunner.data(["launchctl", "bootstrap", launchdDomain, plist.path])
                print("launchd: \(label) started")
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.2 * Double(attempt + 1))
            }
        }
        print("launchd: \(label) could not start (\(lastError.map(String.init(describing:)) ?? "unknown")); run launchctl bootstrap \(launchdDomain) \(plist.path)")
    }

    private func addTimeMachineExclusion() {
        guard fileManager.isExecutableFile(atPath: "/usr/bin/tmutil") else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = ["addexclusion", dataRoot.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    private func printGHStatus() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["gh", "auth", "status"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        guard (try? process.run()) != nil else {
            print("gh auth status could not be checked; install GitHub CLI and run gh auth login.")
            return
        }
        process.waitUntilExit()
        if process.terminationStatus != 0 { print("gh is not authenticated; run gh auth login before sync github.") }
    }

    private func printSigningInstructions() {
        if let signedWith {
            print("Accessibility: grant access to ~/.local/libexec/dayglass in System Settings once (drag it in from Finder: open -R ~/.local/libexec/dayglass).")
            print("Signed with \(signedWith); the approval survives updates as long as this certificate stays in your keychain.")
            return
        }
        print("Accessibility: grant access to ~/.local/libexec/dayglass in System Settings.")
        print("Updates replace that fixed path; re-approve Accessibility after a binary update unless you self-sign consistently.")
        print("Optional: create a Keychain Code Signing identity named dayglass-selfsigned and codesign --force --sign it ~/.local/libexec/dayglass.")
    }

    private func updateJSON(at url: URL, mutate: (inout [String: Any]) throws -> Void) throws {
        var root: [String: Any] = [:]
        if fileManager.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url), let value = try? JSONSerialization.jsonObject(with: data), let object = value as? [String: Any] else {
                throw SetupError.invalidJSON(url.path)
            }
            root = object
        }
        try mutate(&root)
        try writeJSON(root, to: url)
    }

    private func writeJSON(_ value: [String: Any], to url: URL) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func object(_ value: Any?, key: String, path: URL) throws -> [String: Any] {
        guard value == nil || value is [String: Any] else { throw SetupError.invalidShape("\(path.path): \(key) must be an object") }
        return value as? [String: Any] ?? [:]
    }

    private func array(_ value: Any?, key: String, path: URL) throws -> [[String: Any]] {
        guard value == nil || value is [[String: Any]] else { throw SetupError.invalidShape("\(path.path): \(key) must be an array") }
        return value as? [[String: Any]] ?? []
    }

    private func containsDayglassHook(_ value: [String: Any]) -> Bool {
        if let command = value["command"] as? String { return command.contains("dayglass hook") }
        if let hooks = value["hooks"] as? [[String: Any]] { return hooks.contains { ($0["command"] as? String)?.contains("dayglass hook") == true } }
        return false
    }

    /// Re-running setup flips an existing SessionStart entry to synchronous
    /// instead of appending a second hook.
    private func setDayglassAsync(_ entry: [String: Any], asynchronous: Bool) -> [String: Any] {
        var entry = entry
        if let command = entry["command"] as? String, command.contains("dayglass hook") {
            entry["async"] = asynchronous
        }
        if var hooks = entry["hooks"] as? [[String: Any]] {
            hooks = hooks.map { hook in
                var hook = hook
                if let command = hook["command"] as? String, command.contains("dayglass hook") {
                    hook["async"] = asynchronous
                }
                return hook
            }
            entry["hooks"] = hooks
        }
        return entry
    }

    /// launchd hands an agent a bare `/usr/bin:/bin:/usr/sbin:/sbin`, so `gh`
    /// and `git` from Homebrew, Nix, or mise are simply missing. Copy the PATH
    /// that setup itself was run with, which is the one that found dayglass.
    ///
    /// ponytail: snapshot, not a live lookup. Re-run `dayglass setup` if a
    /// package manager moves gh to a new store path.
    private var pathEnvironment: String {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return """
            <key>EnvironmentVariables</key>
            <dict><key>PATH</key><string>\(xmlEscape(path))</string></dict>
        """
    }

    private func launchdPlist(label: String, arguments: [String], binary: String, logRoot: String) -> String {
        let values = ([binary] + arguments).map { "        <string>\(xmlEscape($0))</string>" }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
        \(values)
            </array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><true/>
        \(pathEnvironment)
            <key>StandardOutPath</key><string>\(xmlEscape(logRoot))/\(label).out.log</string>
            <key>StandardErrorPath</key><string>\(xmlEscape(logRoot))/\(label).err.log</string>
        </dict>
        </plist>
        """
    }

    private func periodicLaunchdPlist(label: String, arguments: [String], binary: String, logRoot: String) -> String {
        let values = ([binary] + arguments).map { "        <string>\(xmlEscape($0))</string>" }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
        \(values)
            </array>
            <key>RunAtLoad</key><true/>
            <key>StartInterval</key><integer>86400</integer>
        \(pathEnvironment)
            <key>StandardOutPath</key><string>\(xmlEscape(logRoot))/\(label).out.log</string>
            <key>StandardErrorPath</key><string>\(xmlEscape(logRoot))/\(label).err.log</string>
        </dict>
        </plist>
        """
    }
}

private enum SetupError: Error, CustomStringConvertible {
    case invalidJSON(String)
    case invalidShape(String)
    var description: String {
        switch self {
        case .invalidJSON(let path): return "invalid JSON: \(path)"
        case .invalidShape(let message): return message
        }
    }
}

private let hookEvents = ["SessionStart", "UserPromptSubmit", "Stop", "SessionEnd"]

private let dayglassReportSkill = """
---
name: dayglass-report
description: Review and freeze a dayglass work report.
---

# dayglass-report

1. Run `dayglass report --month YYYY-MM --questions`.
2. Present questions in date order, one at a time, without adding candidates.
3. Record each answer immediately with `dayglass note --question`.
4. Ask once about meetings outside Zoom, Meet, or Teams and record explicit times. Do not ask about intervals already covered by an `audio` span.
5. Re-run the report and show the remaining unassigned seconds.
6. Run `dayglass report --suggest-rules --month YYYY-MM` and present its JSON Lines output.
   Each line proposes a `projects.toml` rule. Ask whether to add it.
   Rules apply retroactively, so offer this before freezing. Let the user edit the file.
7. Run `dayglass evidence --day YYYY-MM-DD` for bounded, redacted request/outcome material.
8. Draft one to three lines per project; keep repository names and PR numbers unchanged. Cite on each line the minutes from that day's `time` table that the line is based on. Per-project minute totals must equal that day's `time` table total. Do not write outcomes that are not in `evidence`. If a request exists but no result is confirmed, say started or in progress, and do not claim completion. If the totals do not match, delete lines or fix the minutes. Never change the `time` table to make the draft match.
9. Let the user review and correct the draft, then save it with `dayglass note --day --summary`.
10. Run `dayglass report --freeze --format csv` and ask the user to inspect and submit it manually.

Never invent candidates, treat a gap as a meeting, or send raw logs. Only the user's explicit answer may add a project or category, and only the user edits `projects.toml`.

## Weekly report

For a weekly report (週報) the user pastes into a team channel:

1. Run `dayglass report --days 7 --format md --table summary`.
2. If stderr has `warning: no foreground records` or the output starts with ⚠️, stop and do not draft. Tell the user the listed days were not recorded and how to fix it: System Settings › Privacy & Security › Accessibility, remove every old `dayglass` entry, drag `~/.local/libexec/dayglass` in from Finder (`open -R ~/.local/libexec/dayglass` shows it), and turn it on. The missing days cannot be recovered.
3. If 未割当 is a large share, offer the Recent days questions below and `dayglass report --suggest-rules --days 7` first, then re-run step 1.
4. Under the tables, draft one to three lines per project from `dayglass evidence --day YYYY-MM-DD` for the days in range. Follow the drafting rules in step 8 above; never change the hours in the tables.
5. Give the user the tables unchanged plus the lines as one Markdown block to paste. Do not freeze.

## Recent days

A session can cover just the trailing days and then stop:

- Run `dayglass report --days N --questions` to list unresolved ranges from the last N local days, including today. The SessionStart reminder uses N = 7.
- Ask only 1 to 3 of those questions, in date order, then stop.
- Record every answer with `dayglass note --question` (or `--skip`). Do not invent another place to store answers.
"""

private let dayglassSearchSkill = """
---
name: dayglass-search
description: Search local dayglass work logs, AI usage, and GitHub output from natural-language questions without exposing raw logs or window titles.
---

# dayglass-search

Translate the user's question into the smallest relevant local dayglass query.

1. Resolve relative dates in the user's local timezone and state the searched date range. If no period is given, use the current month.
2. Run `dayglass report --month YYYY-MM --format json --no-titles` once for each calendar month in the range.
3. Use `time` for work duration, `ai` for sessions, turns, edits, and tokens, `output` for commits and pull requests, and `blocks` for time-of-day searches. Filter all results to the requested dates and projects.
4. When the user asks what happened in an AI conversation, run `dayglass evidence --day YYYY-MM-DD` only for the relevant day. Treat it as a bounded, redacted excerpt, not a complete transcript.
5. Answer with the matched period, totals, and whether each value is confirmed, inferred, or unassigned. Keep unknowns unknown and distinguish observed activity from human-confirmed work.

Never read files under `~/Library/Application Support/dayglass/otlp/` or raw Claude Code/Codex transcripts directly. Never expose window titles, question evidence, raw prompts or responses, tool arguments, or tool results. Do not run `note`, `freeze`, `reap`, `setup`, or other explicit mutation commands; the normal GitHub synchronization attempted by `report` is allowed. If the safe report and redacted evidence cannot answer the question, say what is unavailable instead of guessing.
"""

private func xmlEscape(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}
