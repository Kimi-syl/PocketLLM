import Foundation
import JavaScriptCore
import UIKit

/// Complete on-device AI Agent Tool Suite for PocketLLM.
///
/// Combines:
/// - **12 Rust workspace & memory built-ins** in `KimiHarnessCore`
///   (`read_file`, `write_file`, `edit_file`, `delete_file`, `move_file`,
///   `make_dir`, `list_dir`, `search_files`, `glob_files`, `update_state`,
///   `history_search`, `history_read`)
/// - **10 iOS host tools** executed here and registered into `KimiHarnessCore`
///   via `kimi_agent_register_host_tools`:
///   `run_shell` (Kernarium Linux 6.18 VM -> POSIX Mini-Shell fallback),
///   `run_code` (JavaScriptCore + Kernarium Python/Shell),
///   `web_search`, `read_url`, `http_request`, `calculate`, `datetime`,
///   `memory_kv`, `clipboard`, `speak_text`.
final class AgentToolExecutor {

    static let shared = AgentToolExecutor()

    struct Outcome {
        let content: String
        let isError: Bool
    }

    struct ToolCatalogItem: Identifiable, Hashable {
        let id: String
        let category: String
        let summary: String
        let isHostTool: Bool
        let sideEffecting: Bool
    }

    /// Full catalog of all 22 agent tools exposed in the Agent tab.
    static let catalog: [ToolCatalogItem] = [
        // Linux & Code Execution
        .init(id: "run_shell", category: "Linux & Code", summary: "Run Linux/POSIX shell commands (Kernarium Linux 6.18 VM or POSIX Mini-Shell)", isHostTool: true, sideEffecting: true),
        .init(id: "run_code", category: "Linux & Code", summary: "Execute JavaScript (sandboxed JSC) or Python/Shell in Kernarium Linux", isHostTool: true, sideEffecting: true),
        // Web & Network
        .init(id: "web_search", category: "Web & Network", summary: "Live web search via DuckDuckGo returning ranked titles, URLs, and snippets", isHostTool: true, sideEffecting: false),
        .init(id: "read_url", category: "Web & Network", summary: "Fetch and extract clean text/markdown from any http/https web page", isHostTool: true, sideEffecting: false),
        .init(id: "http_request", category: "Web & Network", summary: "Send HTTP GET/POST/PUT/PATCH/DELETE requests with custom headers and body", isHostTool: true, sideEffecting: true),
        // Compute & Device
        .init(id: "calculate", category: "Compute & Device", summary: "High-precision math, statistics, and hex/binary expression evaluator", isHostTool: true, sideEffecting: false),
        .init(id: "datetime", category: "Compute & Device", summary: "Current local/UTC timestamps, IANA timezone conversion, and date arithmetic", isHostTool: true, sideEffecting: false),
        .init(id: "memory_kv", category: "Compute & Device", summary: "Persistent cross-session agent memory store (get/set/delete/list)", isHostTool: true, sideEffecting: true),
        .init(id: "clipboard", category: "Compute & Device", summary: "Read from or write text to the iPadOS clipboard", isHostTool: true, sideEffecting: true),
        .init(id: "speak_text", category: "Compute & Device", summary: "Speak text aloud via prebundled Phonon 31M/40M TTS or Apple Voices", isHostTool: true, sideEffecting: true),
        // Workspace Filesystem (Rust built-ins)
        .init(id: "read_file", category: "Workspace Files", summary: "Read line-numbered excerpts of UTF-8 files in AgentWorkspace", isHostTool: false, sideEffecting: false),
        .init(id: "write_file", category: "Workspace Files", summary: "Create or overwrite files in AgentWorkspace with unified diff", isHostTool: false, sideEffecting: true),
        .init(id: "edit_file", category: "Workspace Files", summary: "Exact text replacement edits with unified diff", isHostTool: false, sideEffecting: true),
        .init(id: "delete_file", category: "Workspace Files", summary: "Delete files or directories inside AgentWorkspace", isHostTool: false, sideEffecting: true),
        .init(id: "move_file", category: "Workspace Files", summary: "Move or rename files and directories inside AgentWorkspace", isHostTool: false, sideEffecting: true),
        .init(id: "make_dir", category: "Workspace Files", summary: "Create directories inside AgentWorkspace", isHostTool: false, sideEffecting: true),
        .init(id: "list_dir", category: "Workspace Files", summary: "List directory tree inside AgentWorkspace", isHostTool: false, sideEffecting: false),
        .init(id: "search_files", category: "Workspace Files", summary: "Substring search across workspace text files", isHostTool: false, sideEffecting: false),
        .init(id: "glob_files", category: "Workspace Files", summary: "Glob-match files (**/*.swift, *.json) inside AgentWorkspace", isHostTool: false, sideEffecting: false),
        // Durable Memory & History (Rust built-ins)
        .init(id: "update_state", category: "Session Memory", summary: "Update the compact state capsule (always enabled)", isHostTool: false, sideEffecting: false),
        .init(id: "history_search", category: "Session Memory", summary: "SQLite FTS5 search over archived turns & tool outputs", isHostTool: false, sideEffecting: false),
        .init(id: "history_read", category: "Session Memory", summary: "Read full archived history record by sequence number", isHostTool: false, sideEffecting: false),
    ]

    private let miniShell: POSIXMiniShell
    private let workspaceURL: URL
    private let memoryFileURL: URL
    private let memoryLock = NSLock()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        workspaceURL = docs.appendingPathComponent("AgentWorkspace", isDirectory: true)
        let dataDir = docs.appendingPathComponent("KimiHarnessData", isDirectory: true)
        memoryFileURL = dataDir.appendingPathComponent("agent_memory.json")
        try? FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        miniShell = POSIXMiniShell(workspaceURL: workspaceURL)
    }

    // MARK: - Registration JSON for KimiHarnessCore

    func hostToolSpecsJSON(disabledTools: Set<String>) -> String {
        let linuxReady = KernariumLinuxEngine.shared.isRunning
        let shellDesc = linuxReady
            ? "Run a Linux shell command inside the active Kernarium Linux 6.18 ARM64 VM (or set backend='posix' for the zero-RAM workspace mini-shell). Returns exit code and captured stdout/stderr."
            : "Run a shell command in the on-device POSIX Mini-Shell inside /workspace (Documents/AgentWorkspace) supporting pipes, redirections, ls, cat, grep, find, sed, jq, curl, base64, sha256sum, and js. Automatically upgrades to real Linux 6.18 when Kernarium VM is booted."

        let allSpecs: [[String: Any]] = [
            [
                "name": "run_shell",
                "description": shellDesc,
                "side_effecting": true,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "Shell command line to execute."],
                        "timeout_secs": ["type": "integer", "minimum": 1, "maximum": 120, "default": 30, "description": "Maximum execution time in seconds."],
                        "backend": ["type": "string", "enum": ["auto", "linux", "posix"], "default": "auto", "description": "Execution backend: 'auto' uses Kernarium Linux 6.18 when running else POSIX Mini-Shell."],
                    ],
                    "required": ["command"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "run_code",
                "description": "Execute code and return stdout/return value. Supports 'javascript' everywhere via sandboxed JavaScriptCore (with console.log and workspace fs.readFile/writeFile/listDir/exists helpers), and 'python' or 'sh' when the Kernarium Linux 6.18 VM is running.",
                "side_effecting": true,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "language": ["type": "string", "enum": ["javascript", "python", "sh"], "default": "javascript", "description": "Language to execute."],
                        "code": ["type": "string", "description": "Source code to execute."],
                        "timeout_secs": ["type": "integer", "minimum": 1, "maximum": 60, "default": 15, "description": "Execution timeout in seconds."],
                    ],
                    "required": ["code"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "web_search",
                "description": "Search the live web and return ranked results with titles, URLs, and snippets. Use read_url afterwards to inspect a specific page.",
                "side_effecting": false,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Search query string."],
                        "max_results": ["type": "integer", "minimum": 1, "maximum": 10, "default": 5, "description": "Maximum number of results to return (default 5)."],
                    ],
                    "required": ["query"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "read_url",
                "description": "Fetch an http/https URL and extract clean readable text (stripping HTML scripts, styles, and boilerplate). Supports offset and max_chars for reading long pages.",
                "side_effecting": false,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "HTTP or HTTPS URL to fetch."],
                        "max_chars": ["type": "integer", "minimum": 200, "maximum": 20000, "default": 6000, "description": "Maximum characters to return."],
                        "offset": ["type": "integer", "minimum": 0, "default": 0, "description": "Character offset to start from."],
                    ],
                    "required": ["url"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "http_request",
                "description": "Send an HTTP request (GET, POST, PUT, PATCH, DELETE) to an API or web endpoint with optional headers and request body. Returns status code, response headers, and bounded response body.",
                "side_effecting": true,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "Target HTTP/HTTPS URL."],
                        "method": ["type": "string", "enum": ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"], "default": "GET"],
                        "headers": ["type": "object", "additionalProperties": ["type": "string"], "description": "Optional HTTP headers."],
                        "body": ["type": "string", "description": "Optional UTF-8 request body (e.g. JSON)."],
                        "timeout_secs": ["type": "integer", "minimum": 1, "maximum": 60, "default": 20],
                    ],
                    "required": ["url"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "calculate",
                "description": "Evaluate mathematical, statistical, or bitwise expressions accurately (supports Math.* functions, sum(arr), mean(arr), median(arr), std(arr), factorial(n), hex/binary).",
                "side_effecting": false,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "expression": ["type": "string", "description": "Mathematical expression to evaluate, e.g. '(23 * 7 + 4) / Math.sqrt(9)' or 'mean([12, 18, 25])'."],
                    ],
                    "required": ["expression"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "datetime",
                "description": "Get the current local and UTC date/time, convert across IANA timezones (e.g. 'Asia/Tokyo', 'America/New_York'), or add seconds/days to a timestamp.",
                "side_effecting": false,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "timezone": ["type": "string", "description": "Optional IANA timezone identifier (default device local timezone)."],
                        "iso_input": ["type": "string", "description": "Optional ISO-8601 timestamp to convert or offset (defaults to now)."],
                        "add_days": ["type": "number", "description": "Optional number of days to add (may be negative)."],
                        "add_seconds": ["type": "number", "description": "Optional number of seconds to add."],
                    ],
                    "required": [],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "memory_kv",
                "description": "Persistent cross-session key-value memory for saving durable user preferences, facts, or project notes across agent sessions.",
                "side_effecting": true,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["get", "set", "delete", "list"], "description": "Operation to perform."],
                        "key": ["type": "string", "description": "Key name (required for get, set, delete)."],
                        "value": ["type": "string", "description": "Value to store (required for set)."],
                    ],
                    "required": ["action"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "clipboard",
                "description": "Read text from or write text to the iPadOS system clipboard.",
                "side_effecting": true,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["read", "write"], "description": "Whether to read or write clipboard text."],
                        "text": ["type": "string", "description": "Text to copy when action is 'write'."],
                    ],
                    "required": ["action"],
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "speak_text",
                "description": "Speak short text aloud on the iPad using PocketLLM's prebundled Phonon 31M/40M neural TTS or Apple System Voices.",
                "side_effecting": true,
                "parameters": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Text to read aloud (keep concise)."],
                    ],
                    "required": ["text"],
                    "additionalProperties": false,
                ],
            ],
        ]

        let active = allSpecs.filter { spec in
            guard let name = spec["name"] as? String else { return false }
            return !disabledTools.contains(name)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: active, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }

    func disabledBuiltinsJSON(disabledTools: Set<String>) -> String {
        let disabledBuiltins = Self.catalog
            .filter { !$0.isHostTool && $0.id != "update_state" && disabledTools.contains($0.id) }
            .map(\.id)
        guard let data = try? JSONSerialization.data(withJSONObject: disabledBuiltins),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }

    // MARK: - Dispatch

    func execute(name: String, argsJSON: String) -> Outcome {
        guard let data = argsJSON.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return Outcome(content: "\(name): invalid JSON arguments", isError: true)
        }
        switch name {
        case "run_shell": return toolRunShell(args)
        case "run_code": return toolRunCode(args)
        case "web_search": return toolWebSearch(args)
        case "read_url": return toolReadURL(args)
        case "http_request": return toolHTTPRequest(args)
        case "calculate": return toolCalculate(args)
        case "datetime": return toolDatetime(args)
        case "memory_kv": return toolMemoryKV(args)
        case "clipboard": return toolClipboard(args)
        case "speak_text": return toolSpeakText(args)
        default:
            return Outcome(content: "Unknown host tool '\(name)'", isError: true)
        }
    }

    /// Direct entry point for the interactive Mini Terminal in the Agent UI.
    func runInteractiveShell(_ command: String, preferLinux: Bool = true) -> (output: String, exitCode: Int, backend: String) {
        if preferLinux && KernariumLinuxEngine.shared.isRunning {
            let res = KernariumLinuxEngine.shared.executeCommand(command, timeoutSeconds: 30)
            return (res.output, res.exitCode, res.backend)
        }
        let res = miniShell.execute(command)
        return (res.combinedOutput, res.exitCode, "posix-minishell")
    }

    // MARK: - Individual Tool Implementations

    private func toolRunShell(_ args: [String: Any]) -> Outcome {
        guard let command = args["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Outcome(content: "run_shell: missing non-empty `command`", isError: true)
        }
        let timeout = TimeInterval(min(120, max(1, (args["timeout_secs"] as? Int) ?? 30)))
        let backend = (args["backend"] as? String) ?? "auto"

        if backend == "linux" || (backend == "auto" && KernariumLinuxEngine.shared.isRunning) {
            if !KernariumLinuxEngine.shared.isRunning {
                return Outcome(
                    content: "Kernarium Linux 6.18 VM is not running. Boot it in the Agent tab -> Linux Environment, or call run_shell with backend='posix'.",
                    isError: true
                )
            }
            let res = KernariumLinuxEngine.shared.executeCommand(command, timeoutSeconds: timeout)
            let body = res.output.isEmpty ? "(no output)" : res.output
            return Outcome(
                content: "backend: \(res.backend)\nexit_code: \(res.exitCode)\n\(body)",
                isError: res.exitCode != 0 || res.timedOut
            )
        }

        let deadline = Date().addingTimeInterval(timeout)
        let res = miniShell.execute(command, deadline: deadline)
        let combined = res.combinedOutput
        let body = combined.isEmpty ? "(no output)" : combined
        return Outcome(
            content: "backend: posix-minishell\nexit_code: \(res.exitCode)\n\(body)",
            isError: res.exitCode != 0
        )
    }

    private func toolRunCode(_ args: [String: Any]) -> Outcome {
        guard let code = args["code"] as? String, !code.isEmpty else {
            return Outcome(content: "run_code: missing `code`", isError: true)
        }
        let lang = ((args["language"] as? String) ?? "javascript").lowercased()
        let timeout = TimeInterval(min(60, max(1, (args["timeout_secs"] as? Int) ?? 15)))

        if lang == "javascript" || lang == "js" {
            return runJavaScript(code: code, workspaceURL: workspaceURL, timeoutSeconds: timeout)
        }

        if KernariumLinuxEngine.shared.isRunning {
            let b64 = Data(code.utf8).base64EncodedString()
            let cmd: String
            switch lang {
            case "python", "py":
                cmd = "printf '%s' '\(b64)' | base64 -d | python3 -"
            case "sh", "bash", "shell":
                cmd = "printf '%s' '\(b64)' | base64 -d | sh"
            default:
                return Outcome(content: "run_code: unsupported language '\(lang)'", isError: true)
            }
            let res = KernariumLinuxEngine.shared.executeCommand(cmd, timeoutSeconds: timeout)
            return Outcome(
                content: "backend: kernarium-linux-6.18 (\(lang))\nexit_code: \(res.exitCode)\n\(res.output)",
                isError: res.exitCode != 0 || res.timedOut
            )
        }

        return Outcome(
            content: "run_code: language '\(lang)' requires the Kernarium Linux 6.18 VM to be running. Use language='javascript' for built-in on-device JavaScriptCore execution.",
            isError: true
        )
    }

    func runJavaScript(code: String, workspaceURL: URL, timeoutSeconds: TimeInterval = 15) -> Outcome {
        let boxLock = NSLock()
        var finishedOutcome: Outcome?
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.runJavaScriptSync(code: code, workspaceURL: workspaceURL)
            boxLock.lock()
            finishedOutcome = outcome
            boxLock.unlock()
            sem.signal()
        }
        if sem.wait(timeout: .now() + max(1, timeoutSeconds)) == .timedOut {
            return Outcome(
                content: "JavaScript execution timed out after \(Int(timeoutSeconds))s",
                isError: true
            )
        }
        boxLock.lock()
        let res = finishedOutcome ?? Outcome(content: "JavaScript execution failed", isError: true)
        boxLock.unlock()
        return res
    }

    private func runJavaScriptSync(code: String, workspaceURL: URL) -> Outcome {
        guard let ctx = JSContext() else {
            return Outcome(content: "Failed to initialize JavaScriptCore context", isError: true)
        }
        let wsCanon = workspaceURL.standardizedFileURL.resolvingSymlinksInPath()
        var logs: [String] = []
        var jsError: String?

        ctx.exceptionHandler = { _, exc in
            jsError = exc?.toString() ?? "Unknown JavaScript exception"
        }

        let logFn: @convention(block) (String) -> Void = { msg in
            if logs.count < 500 { logs.append(msg) }
        }
        ctx.setObject(logFn, forKeyedSubscript: "__pocketLog" as NSString)

        func safeURL(_ rel: String) -> URL? {
            let u = wsCanon.appendingPathComponent(rel).standardizedFileURL.resolvingSymlinksInPath()
            guard u.path == wsCanon.path || u.path.hasPrefix(wsCanon.path + "/") else { return nil }
            return u
        }

        let readFn: @convention(block) (String) -> Any = { rel in
            guard let u = safeURL(rel), let s = try? String(contentsOf: u, encoding: .utf8) else {
                return NSNull()
            }
            return s
        }
        let writeFn: @convention(block) (String, String) -> Bool = { rel, text in
            guard let u = safeURL(rel) else { return false }
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? text.write(to: u, atomically: true, encoding: .utf8)) != nil
        }
        let listFn: @convention(block) (String) -> [String] = { rel in
            guard let u = safeURL(rel.isEmpty ? "." : rel),
                  let items = try? FileManager.default.contentsOfDirectory(atPath: u.path) else {
                return []
            }
            return items.sorted()
        }
        let existsFn: @convention(block) (String) -> Bool = { rel in
            guard let u = safeURL(rel) else { return false }
            return FileManager.default.fileExists(atPath: u.path)
        }

        ctx.setObject(readFn, forKeyedSubscript: "__fsRead" as NSString)
        ctx.setObject(writeFn, forKeyedSubscript: "__fsWrite" as NSString)
        ctx.setObject(listFn, forKeyedSubscript: "__fsList" as NSString)
        ctx.setObject(existsFn, forKeyedSubscript: "__fsExists" as NSString)

        let preamble = """
        const console = {
          log: (...a) => __pocketLog(a.map(x => typeof x === 'object' ? JSON.stringify(x) : String(x)).join(' ')),
          warn: (...a) => __pocketLog('[warn] ' + a.map(String).join(' ')),
          error: (...a) => __pocketLog('[error] ' + a.map(String).join(' '))
        };
        const fs = {
          readFile: (p) => __fsRead(String(p)),
          writeFile: (p, c) => __fsWrite(String(p), String(c)),
          listDir: (p = '.') => __fsList(String(p)),
          exists: (p) => __fsExists(String(p))
        };
        """
        ctx.evaluateScript(preamble)
        let value = ctx.evaluateScript(code)

        if let jsError {
            var out = "JavaScript error: \(jsError)"
            if !logs.isEmpty { out = logs.joined(separator: "\n") + "\n" + out }
            return Outcome(content: out, isError: true)
        }

        var parts = logs
        if let value, !value.isUndefined {
            if let str = value.toString(), !str.isEmpty, str != "undefined" {
                parts.append(str)
            }
        }
        let result = parts.isEmpty ? "(completed with no output)" : parts.joined(separator: "\n")
        return Outcome(content: String(result.prefix(16_000)), isError: false)
    }

    private func toolCalculate(_ args: [String: Any]) -> Outcome {
        guard let expr = args["expression"] as? String, !expr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Outcome(content: "calculate: missing `expression`", isError: true)
        }
        // Strict allowlist validation: only numeric literals, operators,
        // grouping brackets, and whitelisted math identifiers are permitted.
        let allowedChars = CharacterSet(charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_.,+-*/%^()[] &|~<>?:")
        guard expr.unicodeScalars.allSatisfy({ allowedChars.contains($0) }) else {
            return Outcome(
                content: "calculate: expression contains disallowed characters; use run_code for general JavaScript",
                isError: true
            )
        }
        let allowedIdentifiers: Set<String> = [
            "Math", "PI", "E", "LN2", "LN10", "LOG2E", "LOG10E", "SQRT2", "SQRT1_2",
            "pi", "e", "sqrt", "cbrt", "pow", "abs", "sin", "cos", "tan",
            "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh",
            "log", "log10", "log2", "log1p", "exp", "expm1",
            "floor", "ceil", "round", "trunc", "sign", "hypot", "min", "max",
            "sum", "mean", "median", "std", "factorial", "Infinity", "NaN", "true", "false",
        ]
        // Strip valid numeric literals (hex 0x..., bin 0b..., oct 0o..., scientific 1e-5)
        // before inspecting remaining identifiers against the strict whitelist.
        var stripped = expr
        for numPat in ["\\b0[xX][0-9a-fA-F]+\\b", "\\b0[bB][01]+\\b", "\\b0[oO][0-7]+\\b", "\\b[0-9]+(?:\\.[0-9]+)?[eE][+-]?[0-9]+\\b"] {
            if let rx = try? NSRegularExpression(pattern: numPat) {
                stripped = rx.stringByReplacingMatches(in: stripped, range: NSRange(location: 0, length: (stripped as NSString).length), withTemplate: "0")
            }
        }
        if let idRx = try? NSRegularExpression(pattern: "[A-Za-z_][A-Za-z0-9_]*") {
            let sns = stripped as NSString
            for m in idRx.matches(in: stripped, range: NSRange(location: 0, length: sns.length)) {
                let ident = sns.substring(with: m.range)
                if !allowedIdentifiers.contains(ident) {
                    return Outcome(
                        content: "calculate: disallowed identifier '\(ident)'; use run_code for general JavaScript",
                        isError: true
                    )
                }
            }
        }
        guard let ctx = JSContext() else {
            return Outcome(content: "calculate: JSContext unavailable", isError: true)
        }
        var errMsg: String?
        ctx.exceptionHandler = { _, e in errMsg = e?.toString() ?? "math error" }
        let helpers = """
        const pi = Math.PI, e = Math.E, sqrt = Math.sqrt, pow = Math.pow, abs = Math.abs,
              sin = Math.sin, cos = Math.cos, tan = Math.tan, log = Math.log, log10 = Math.log10,
              log2 = Math.log2, exp = Math.exp, floor = Math.floor, ceil = Math.ceil, round = Math.round,
              min = Math.min, max = Math.max;
        const sum = (a) => a.reduce((x, y) => x + y, 0);
        const mean = (a) => sum(a) / a.length;
        const median = (a) => { const s = [...a].sort((x, y) => x - y); const m = Math.floor(s.length / 2); return s.length % 2 ? s[m] : (s[m-1] + s[m]) / 2; };
        const std = (a) => { const m = mean(a); return Math.sqrt(mean(a.map(x => (x - m) ** 2))); };
        const factorial = (n) => { let r = 1; for (let i = 2; i <= n; i++) r *= i; return r; };
        """
        ctx.evaluateScript(helpers)
        let val = ctx.evaluateScript("(\(expr))")
        if let errMsg {
            return Outcome(content: "calculate error: \(errMsg)", isError: true)
        }
        guard let val, !val.isUndefined else {
            return Outcome(content: "calculate: expression evaluated to undefined", isError: true)
        }
        return Outcome(content: "\(expr) = \(val.toString() ?? "NaN")", isError: false)
    }

    private func toolDatetime(_ args: [String: Any]) -> Outcome {
        let isoParser = ISO8601DateFormatter()
        isoParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()

        var date = Date()
        if let isoInput = args["iso_input"] as? String, !isoInput.isEmpty {
            if let d = isoParser.date(from: isoInput) ?? isoFallback.date(from: isoInput) {
                date = d
            } else {
                return Outcome(content: "datetime: could not parse iso_input '\(isoInput)'", isError: true)
            }
        }
        if let days = args["add_days"] as? Double {
            date = date.addingTimeInterval(days * 86400)
        }
        if let secs = args["add_seconds"] as? Double {
            date = date.addingTimeInterval(secs)
        }

        let tz: TimeZone
        if let tzName = args["timezone"] as? String, !tzName.isEmpty {
            guard let found = TimeZone(identifier: tzName) else {
                return Outcome(content: "datetime: unknown IANA timezone '\(tzName)'", isError: true)
            }
            tz = found
        } else {
            tz = .current
        }

        let localFmt = DateFormatter()
        localFmt.timeZone = tz
        localFmt.dateFormat = "yyyy-MM-dd HH:mm:ss zzz (EEEE)"

        let utcFmt = ISO8601DateFormatter()
        utcFmt.timeZone = TimeZone(secondsFromGMT: 0)

        let out = """
        timezone: \(tz.identifier)
        formatted: \(localFmt.string(from: date))
        utc_iso8601: \(utcFmt.string(from: date))
        unix_seconds: \(Int64(date.timeIntervalSince1970))
        """
        return Outcome(content: out, isError: false)
    }

    private func toolWebSearch(_ args: [String: Any]) -> Outcome {
        guard let query = args["query"] as? String, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Outcome(content: "web_search: missing `query`", isError: true)
        }
        let limit = min(10, max(1, (args["max_results"] as? Int) ?? 5))
        var comps = URLComponents(string: "https://html.duckduckgo.com/html/")!
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps.url else {
            return Outcome(content: "web_search: invalid query", isError: true)
        }

        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")

        let (data, _, error) = syncHTTP(req)
        if let error {
            return Outcome(content: "web_search failed: \(error.localizedDescription)", isError: true)
        }
        guard let data, let html = String(data: data, encoding: .utf8) else {
            return Outcome(content: "web_search: empty response", isError: true)
        }

        let results = parseDuckDuckGoHTML(html, limit: limit)
        if results.isEmpty {
            return Outcome(content: "No search results parsed for \"\(query)\". Try read_url on a specific URL or rephrase the query.", isError: false)
        }
        let rendered = results.enumerated().map { idx, r in
            "\(idx + 1). \(r.title)\n   URL: \(r.url)\n   \(r.snippet)"
        }.joined(separator: "\n\n")
        return Outcome(content: rendered, isError: false)
    }

    private func isBlockedMetadataHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return true }
        return host == "169.254.169.254" || host == "metadata.google.internal" || host == "metadata.goog"
    }

    private func toolReadURL(_ args: [String: Any]) -> Outcome {
        guard let urlStr = args["url"] as? String, let url = URL(string: urlStr),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return Outcome(content: "read_url: invalid http/https URL", isError: true)
        }
        if isBlockedMetadataHost(url) {
            return Outcome(content: "read_url: cloud metadata hosts are blocked", isError: true)
        }
        let maxChars = min(20_000, max(200, (args["max_chars"] as? Int) ?? 6_000))
        let offset = max(0, (args["offset"] as? Int) ?? 0)

        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15 PocketLLM-Agent/1.0", forHTTPHeaderField: "User-Agent")

        let (data, resp, error) = syncHTTP(req)
        if let error {
            return Outcome(content: "read_url failed: \(error.localizedDescription)", isError: true)
        }
        let status = resp?.statusCode ?? 0
        guard let data else {
            return Outcome(content: "read_url: HTTP \(status), empty body", isError: status >= 400)
        }
        let raw = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        let contentType = (resp?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let text = contentType.contains("html") || raw.lowercased().contains("<html")
            ? Self.htmlToReadableText(raw)
            : raw

        let chars = Array(text)
        let total = chars.count
        if offset >= total {
            return Outcome(content: "URL: \(urlStr) (HTTP \(status), \(total) chars)\n[offset \(offset) is beyond end of content]", isError: false)
        }
        let end = min(total, offset + maxChars)
        let slice = String(chars[offset..<end])
        var out = "URL: \(urlStr) (HTTP \(status), \(total) chars total)\n\n\(slice)"
        if end < total {
            out += "\n\n[truncated: \(total - end) chars remaining; pass offset=\(end) to continue]"
        }
        return Outcome(content: out, isError: status >= 400)
    }

    private func toolHTTPRequest(_ args: [String: Any]) -> Outcome {
        guard let urlStr = args["url"] as? String, let url = URL(string: urlStr),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return Outcome(content: "http_request: invalid http/https URL", isError: true)
        }
        if isBlockedMetadataHost(url) {
            return Outcome(content: "http_request: cloud metadata hosts are blocked", isError: true)
        }
        let method = ((args["method"] as? String) ?? "GET").uppercased()
        let timeout = TimeInterval(min(60, max(1, (args["timeout_secs"] as? Int) ?? 20)))

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if let headers = args["headers"] as? [String: String] {
            for (k, v) in headers {
                guard !k.isEmpty,
                      !k.contains("\r"), !k.contains("\n"),
                      !v.contains("\r"), !v.contains("\n") else {
                    return Outcome(content: "http_request: invalid control character in header '\(k)'", isError: true)
                }
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        if let body = args["body"] as? String {
            req.httpBody = Data(body.utf8)
        }

        let (data, resp, error) = syncHTTP(req)
        if let error {
            return Outcome(content: "http_request failed: \(error.localizedDescription)", isError: true)
        }
        let status = resp?.statusCode ?? 0
        var headerLines: [String] = []
        if let all = resp?.allHeaderFields {
            for key in ["Content-Type", "Content-Length", "Location", "ETag"] {
                if let val = all[key] { headerLines.append("\(key): \(val)") }
            }
        }
        let bodyText = String(decoding: (data ?? Data()).prefix(16_000), as: UTF8.self)
        let out = """
        HTTP \(status) \(method) \(urlStr)
        \(headerLines.joined(separator: "\n"))

        \(bodyText)
        """
        return Outcome(content: out.trimmingCharacters(in: .whitespacesAndNewlines), isError: status >= 400 || status == 0)
    }

    private func toolMemoryKV(_ args: [String: Any]) -> Outcome {
        guard let action = args["action"] as? String else {
            return Outcome(content: "memory_kv: missing `action`", isError: true)
        }
        memoryLock.lock()
        defer { memoryLock.unlock() }

        var store: [String: String] = [:]
        if FileManager.default.fileExists(atPath: memoryFileURL.path) {
            do {
                let data = try Data(contentsOf: memoryFileURL)
                store = try JSONDecoder().decode([String: String].self, from: data)
            } catch {
                return Outcome(
                    content: "memory_kv: failed to parse existing agent_memory.json (\(error.localizedDescription)); refusing to overwrite corrupt store",
                    isError: true
                )
            }
        }

        switch action {
        case "list":
            if store.isEmpty { return Outcome(content: "Memory store is empty.", isError: false) }
            let lines = store.keys.sorted().map { "\($0): \(store[$0] ?? "")" }.joined(separator: "\n")
            return Outcome(content: lines, isError: false)
        case "get":
            guard let key = args["key"] as? String, !key.isEmpty else {
                return Outcome(content: "memory_kv: missing `key`", isError: true)
            }
            if let val = store[key] {
                return Outcome(content: "\(key) = \(val)", isError: false)
            }
            return Outcome(content: "No memory entry found for key '\(key)'.", isError: false)
        case "set":
            guard let key = args["key"] as? String, !key.isEmpty,
                  let val = args["value"] as? String else {
                return Outcome(content: "memory_kv: `set` requires `key` and `value`", isError: true)
            }
            store[key] = val
            if let data = try? JSONEncoder().encode(store) {
                try? data.write(to: memoryFileURL, options: .atomic)
            }
            return Outcome(content: "Saved memory key '\(key)'.", isError: false)
        case "delete":
            guard let key = args["key"] as? String, !key.isEmpty else {
                return Outcome(content: "memory_kv: missing `key`", isError: true)
            }
            let existed = store.removeValue(forKey: key) != nil
            if let data = try? JSONEncoder().encode(store) {
                try? data.write(to: memoryFileURL, options: .atomic)
            }
            return Outcome(content: existed ? "Deleted memory key '\(key)'." : "Key '\(key)' did not exist.", isError: false)
        default:
            return Outcome(content: "memory_kv: unsupported action '\(action)'", isError: true)
        }
    }

    private func toolClipboard(_ args: [String: Any]) -> Outcome {
        guard let action = args["action"] as? String else {
            return Outcome(content: "clipboard: missing `action`", isError: true)
        }
        var result = Outcome(content: "", isError: false)
        let work = {
            switch action {
            case "read":
                let text = UIPasteboard.general.string ?? ""
                result = Outcome(
                    content: text.isEmpty ? "(clipboard is empty)" : String(text.prefix(8_000)),
                    isError: false
                )
            case "write":
                guard let text = args["text"] as? String else {
                    result = Outcome(content: "clipboard: `write` requires `text`", isError: true)
                    return
                }
                UIPasteboard.general.string = text
                result = Outcome(content: "Copied \(text.count) characters to clipboard.", isError: false)
            default:
                result = Outcome(content: "clipboard: unsupported action '\(action)'", isError: true)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
        return result
    }

    private func toolSpeakText(_ args: [String: Any]) -> Outcome {
        guard let text = args["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Outcome(content: "speak_text: missing `text`", isError: true)
        }
        let clipped = String(text.prefix(600))
        Task { @MainActor in
            PhononTTSEngine.shared.speak(clipped)
        }
        return Outcome(content: "Started speaking \(clipped.count) characters via on-device TTS.", isError: false)
    }

    // MARK: - HTTP & HTML Utilities

    private func syncHTTP(_ request: URLRequest) -> (Data?, HTTPURLResponse?, Error?) {
        final class Box {
            let lock = NSLock()
            var data: Data?
            var resp: HTTPURLResponse?
            var err: Error?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { d, r, e in
            box.lock.lock()
            box.data = d
            box.resp = r as? HTTPURLResponse
            box.err = e
            box.lock.unlock()
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + max(5, request.timeoutInterval + 2)) == .timedOut {
            task.cancel()
            return (nil, nil, URLError(.timedOut))
        }
        box.lock.lock()
        let result = (box.data, box.resp, box.err)
        box.lock.unlock()
        return result
    }

    private func parseDuckDuckGoHTML(_ html: String, limit: Int) -> [(title: String, url: String, snippet: String)] {
        let linkPattern = "<a[^>]*class=\"[^\"]*result__a[^\"]*\"[^>]*href=\"([^\"]+)\"[^>]*>([\\s\\S]*?)</a>"
        let snippetPattern = "<a[^>]*class=\"[^\"]*result__snippet[^\"]*\"[^>]*>([\\s\\S]*?)</a>|<div[^>]*class=\"[^\"]*result__snippet[^\"]*\"[^>]*>([\\s\\S]*?)</div>"
        guard let linkRegex = try? NSRegularExpression(pattern: linkPattern, options: [.caseInsensitive]),
              let snipRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = html as NSString
        let full = NSRange(location: 0, length: ns.length)
        let links = linkRegex.matches(in: html, range: full)
        let snips = snipRegex.matches(in: html, range: full)

        var out: [(String, String, String)] = []
        for (i, m) in links.prefix(limit).enumerated() {
            var href = Self.decodeEntities(ns.substring(with: m.range(at: 1)))
            if let comps = URLComponents(string: href.hasPrefix("//") ? "https:" + href : href),
               let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value {
                href = uddg
            } else if href.hasPrefix("//") {
                href = "https:" + href
            }
            let title = Self.stripTags(ns.substring(with: m.range(at: 2))).trimmingCharacters(in: .whitespacesAndNewlines)
            var snippet = ""
            if i < snips.count {
                let sm = snips[i]
                let r1 = sm.range(at: 1)
                let r2 = sm.range(at: 2)
                if r1.location != NSNotFound {
                    snippet = Self.stripTags(ns.substring(with: r1))
                } else if r2.location != NSNotFound {
                    snippet = Self.stripTags(ns.substring(with: r2))
                }
            }
            if !title.isEmpty && !href.isEmpty {
                out.append((title, href, snippet.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        return out
    }

    static func htmlToReadableText(_ html: String) -> String {
        var s = html
        for tag in ["script", "style", "noscript", "svg", "head"] {
            if let rx = try? NSRegularExpression(pattern: "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)>", options: [.caseInsensitive]) {
                s = rx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "\n")
            }
        }
        if let br = try? NSRegularExpression(pattern: "<(br|p|div|li|tr|h[1-6])\\b[^>]*>", options: [.caseInsensitive]) {
            s = br.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "\n")
        }
        s = stripTags(s)
        let lines = s.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private static func stripTags(_ s: String) -> String {
        guard let rx = try? NSRegularExpression(pattern: "<[^>]+>") else { return decodeEntities(s) }
        let clean = rx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        return decodeEntities(clean)
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}
