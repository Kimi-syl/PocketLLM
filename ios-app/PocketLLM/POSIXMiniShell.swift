import CryptoKit
import Foundation
import JavaScriptCore

/// Lightweight, zero-overhead on-device POSIX mini-shell strictly confined to
/// `Documents/AgentWorkspace`.
///
/// Serves as the instant fallback for `run_shell` whenever the full Kernarium
/// Linux 6.18 VM is stopped or not embedded (consuming 0 MB of extra RAM
/// alongside Qwen4-35B-A3B on an 8 GB iPad).
///
/// Supports quotes, backslash escapes, `$VAR`/`${VAR}`, pipelines (`|`),
/// chaining (`;`, `&&`, `||`), output redirection (`>`, `>>`, `2>&1`), globs,
/// and 35+ POSIX/Linux commands (`ls`, `pwd`, `cd`, `cat`, `head`, `tail`,
/// `grep`, `find`, `wc`, `sort`, `uniq`, `cut`, `tr`, `sed`, `diff`, `tree`,
/// `mkdir`, `rmdir`, `cp`, `mv`, `rm`, `touch`, `stat`, `du`, `echo`, `printf`,
/// `tee`, `date`, `uname`, `env`, `export`, `which`, `base64`, `sha256sum`,
/// `md5sum`, `xxd`, `jq`, `curl`, `js`/`node`, `sleep`, `true`, `false`).
final class POSIXMiniShell {

    struct Result {
        let exitCode: Int
        let stdout: String
        let stderr: String

        var combinedOutput: String {
            var parts: [String] = []
            if !stdout.isEmpty { parts.append(stdout) }
            if !stderr.isEmpty { parts.append(stderr) }
            return parts.joined(separator: parts.count == 2 && !stdout.hasSuffix("\n") ? "\n" : "")
        }
    }

    private let workspaceRoot: URL
    private let workspaceCanonPath: String
    private var cwd: URL
    private var env: [String: String]
    private var lastExitCode: Int = 0
    private let lock = NSLock()
    private let maxOutputChars = 64_000

    init(workspaceURL: URL) {
        try? FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
        let resolved = workspaceURL.standardizedFileURL.resolvingSymlinksInPath()
        self.workspaceRoot = resolved
        self.workspaceCanonPath = resolved.path
        self.cwd = resolved
        self.env = [
            "HOME": "/workspace",
            "PWD": "/workspace",
            "USER": "agent",
            "SHELL": "/bin/sh",
            "TERM": "xterm-256color",
            "PATH": "/usr/local/bin:/usr/bin:/bin",
        ]
    }

    private var currentDeadline: Date?

    private func isTimedOut() -> Bool {
        if let d = currentDeadline, Date() >= d { return true }
        return false
    }

    func execute(_ commandLine: String, deadline: Date? = nil) -> Result {
        lock.lock()
        currentDeadline = deadline
        defer {
            currentDeadline = nil
            lock.unlock()
        }

        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Result(exitCode: 0, stdout: "", stderr: "")
        }

        let segments = splitChain(trimmed)
        var allOut = ""
        var allErr = ""
        var code = 0

        for seg in segments {
            if isTimedOut() {
                allErr.append("[command timed out]\n")
                return Result(exitCode: 124, stdout: allOut, stderr: allErr)
            }
            switch seg.op {
            case .always: break
            case .andThen: if code != 0 { continue }
            case .orElse: if code == 0 { continue }
            }
            let res = runPipeline(seg.command)
            code = res.exitCode
            lastExitCode = code
            if !res.stdout.isEmpty { allOut.append(res.stdout) }
            if !res.stderr.isEmpty { allErr.append(res.stderr) }
            if allOut.count > maxOutputChars {
                allOut = String(allOut.prefix(maxOutputChars)) + "\n[output truncated]"
                break
            }
        }
        return Result(exitCode: code, stdout: allOut, stderr: allErr)
    }

    // MARK: - Parser (Chains, Pipelines, Quotes, Redirections)

    private enum ChainOp {
        case always, andThen, orElse
    }

    private struct ChainSegment {
        let op: ChainOp
        let command: String
    }

    private func splitChain(_ line: String) -> [ChainSegment] {
        var result: [ChainSegment] = []
        var cur = ""
        var nextOp: ChainOp = .always
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if escaped {
                cur.append(c)
                escaped = false
                i += 1
                continue
            }
            if c == "\\" && !inSingle {
                escaped = true
                cur.append(c)
                i += 1
                continue
            }
            if c == "'" && !inDouble {
                inSingle.toggle()
                cur.append(c)
                i += 1
                continue
            }
            if c == "\"" && !inSingle {
                inDouble.toggle()
                cur.append(c)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if c == ";" || c == "\n" {
                    let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { result.append(ChainSegment(op: nextOp, command: s)) }
                    cur = ""
                    nextOp = .always
                    i += 1
                    continue
                }
                if c == "&" && i + 1 < chars.count && chars[i + 1] == "&" {
                    let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { result.append(ChainSegment(op: nextOp, command: s)) }
                    cur = ""
                    nextOp = .andThen
                    i += 2
                    continue
                }
                if c == "|" && i + 1 < chars.count && chars[i + 1] == "|" {
                    let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { result.append(ChainSegment(op: nextOp, command: s)) }
                    cur = ""
                    nextOp = .orElse
                    i += 2
                    continue
                }
            }
            cur.append(c)
            i += 1
        }
        let tail = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            result.append(ChainSegment(op: nextOp, command: tail))
        }
        return result
    }

    private func splitPipes(_ line: String) -> [String] {
        var stages: [String] = []
        var cur = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        for c in line {
            if escaped { cur.append(c); escaped = false; continue }
            if c == "\\" && !inSingle { escaped = true; cur.append(c); continue }
            if c == "'" && !inDouble { inSingle.toggle(); cur.append(c); continue }
            if c == "\"" && !inSingle { inDouble.toggle(); cur.append(c); continue }
            if c == "|" && !inSingle && !inDouble {
                stages.append(cur.trimmingCharacters(in: .whitespacesAndNewlines))
                cur = ""
                continue
            }
            cur.append(c)
        }
        let tail = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { stages.append(tail) }
        return stages
    }

    private func tokenize(_ stage: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        var hasToken = false
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(stage)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if escaped {
                cur.append(c)
                escaped = false
                hasToken = true
                i += 1
                continue
            }
            if c == "\\" && !inSingle {
                escaped = true
                i += 1
                continue
            }
            if c == "'" && !inDouble {
                inSingle.toggle()
                hasToken = true
                i += 1
                continue
            }
            if c == "\"" && !inSingle {
                inDouble.toggle()
                hasToken = true
                i += 1
                continue
            }
            if !inSingle && c == "$" {
                if i + 1 < chars.count && chars[i + 1] == "?" {
                    cur.append("\(lastExitCode)")
                    hasToken = true
                    i += 2
                    continue
                }
                if i + 1 < chars.count && chars[i + 1] == "{" {
                    if let close = chars[(i + 2)...].firstIndex(of: "}") {
                        let key = String(chars[(i + 2)..<close])
                        cur.append(env[key] ?? "")
                        hasToken = true
                        i = close + 1
                        continue
                    }
                } else {
                    var j = i + 1
                    while j < chars.count && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
                        j += 1
                    }
                    if j > i + 1 {
                        let key = String(chars[(i + 1)..<j])
                        cur.append(env[key] ?? "")
                        hasToken = true
                        i = j
                        continue
                    }
                }
            }
            if !inSingle && !inDouble && c.isWhitespace {
                if hasToken {
                    tokens.append(cur)
                    cur = ""
                    hasToken = false
                }
                i += 1
                continue
            }
            cur.append(c)
            hasToken = true
            i += 1
        }
        if hasToken { tokens.append(cur) }
        return tokens
    }

    private func runPipeline(_ line: String) -> Result {
        let stages = splitPipes(line)
        var stdinData = ""
        var lastResult = Result(exitCode: 0, stdout: "", stderr: "")
        var errAccum = ""

        for stage in stages {
            if isTimedOut() {
                return Result(exitCode: 124, stdout: lastResult.stdout, stderr: errAccum + "[command timed out]\n")
            }
            let rawTokens = tokenize(stage)
            if rawTokens.isEmpty { continue }

            // Parse simple redirections: >, >>, 2>&1
            var args: [String] = []
            var redirectOut: (path: String, append: Bool)?
            var mergeErr = false
            var idx = 0
            while idx < rawTokens.count {
                let tok = rawTokens[idx]
                if tok == "2>&1" {
                    mergeErr = true
                    idx += 1
                } else if tok == ">" || tok == ">>" {
                    if idx + 1 < rawTokens.count {
                        redirectOut = (rawTokens[idx + 1], tok == ">>")
                        idx += 2
                    } else {
                        return Result(exitCode: 2, stdout: "", stderr: "syntax error: missing redirect target\n")
                    }
                } else if tok.hasPrefix(">>") && tok.count > 2 {
                    redirectOut = (String(tok.dropFirst(2)), true)
                    idx += 1
                } else if tok.hasPrefix(">") && tok.count > 1 && !tok.hasPrefix(">>") {
                    redirectOut = (String(tok.dropFirst(1)), false)
                    idx += 1
                } else {
                    args.append(tok)
                    idx += 1
                }
            }

            guard let cmd = args.first else { continue }
            var cmdArgs = Array(args.dropFirst())
            // Expand globs for file-taking commands when unquoted wildcards appear.
            if !["grep", "find", "sed", "echo", "printf", "jq", "js", "node", "export"].contains(cmd) {
                cmdArgs = cmdArgs.flatMap { expandGlob($0) }
            }

            var res = runSingleCommand(cmd, args: cmdArgs, stdin: stdinData)
            if mergeErr && !res.stderr.isEmpty {
                res = Result(exitCode: res.exitCode, stdout: res.stdout + res.stderr, stderr: "")
            }

            if let redir = redirectOut {
                guard let dest = resolvePath(redir.path) else {
                    return Result(exitCode: 1, stdout: "", stderr: "redirect denied: path escapes workspace\n")
                }
                do {
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let bytes = Data(res.stdout.utf8)
                    if redir.append && FileManager.default.fileExists(atPath: dest.path) {
                        let fh = try FileHandle(forWritingTo: dest)
                        defer { try? fh.close() }
                        try fh.seekToEnd()
                        try fh.write(contentsOf: bytes)
                    } else {
                        try bytes.write(to: dest)
                    }
                    res = Result(exitCode: res.exitCode, stdout: "", stderr: res.stderr)
                } catch {
                    res = Result(exitCode: 1, stdout: "", stderr: "redirect failed: \(error.localizedDescription)\n")
                }
            }

            stdinData = res.stdout
            if !res.stderr.isEmpty { errAccum.append(res.stderr) }
            lastResult = Result(exitCode: res.exitCode, stdout: res.stdout, stderr: errAccum)
        }
        return lastResult
    }

    // MARK: - Workspace Path Confinement

    private func resolvePath(_ raw: String) -> URL? {
        var path = raw
        if path == "~" || path.hasPrefix("~/") {
            path = path == "~" ? "." : String(path.dropFirst(2))
        }
        if path == "/workspace" {
            return workspaceRoot
        }
        if path.hasPrefix("/workspace/") {
            path = String(path.dropFirst("/workspace/".count))
        }
        let candidate: URL
        if path.hasPrefix("/") {
            // Virtual root maps to workspace root so /tmp or /etc stays safely inside workspace.
            candidate = workspaceRoot.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        } else {
            candidate = cwd.appendingPathComponent(path).standardizedFileURL
        }
        let resolved = candidate.resolvingSymlinksInPath()
        guard resolved.path == workspaceCanonPath || resolved.path.hasPrefix(workspaceCanonPath + "/") else {
            return nil
        }
        return resolved
    }

    private func virtualPath(for url: URL) -> String {
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        if p == workspaceCanonPath { return "/workspace" }
        if p.hasPrefix(workspaceCanonPath + "/") {
            return "/workspace/" + String(p.dropFirst(workspaceCanonPath.count + 1))
        }
        return p
    }

    private func expandGlob(_ token: String) -> [String] {
        guard (token.contains("*") || token.contains("?")) && !token.hasPrefix("-") else {
            return [token]
        }
        let dirPart = (token as NSString).deletingLastPathComponent
        let patPart = (token as NSString).lastPathComponent
        let searchDir = dirPart.isEmpty ? cwd : (resolvePath(dirPart) ?? cwd)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: searchDir.path) else {
            return [token]
        }
        let matches = names.filter { !$0.hasPrefix(".") && wildcardMatch(pattern: patPart, text: $0) }.sorted()
        guard !matches.isEmpty else { return [token] }
        return matches.map { dirPart.isEmpty ? $0 : "\(dirPart)/\($0)" }
    }

    private func wildcardMatch(pattern: String, text: String, caseInsensitive: Bool = false) -> Bool {
        let p = Array(caseInsensitive ? pattern.lowercased() : pattern)
        let t = Array(caseInsensitive ? text.lowercased() : text)
        var pi = 0, ti = 0
        var starP: Int? = nil
        var starT = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                pi += 1; ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starP = pi; starT = ti; pi += 1
            } else if let sp = starP {
                pi = sp + 1; starT += 1; ti = starT
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    // MARK: - Command Dispatch

    private func runSingleCommand(_ cmd: String, args: [String], stdin: String) -> Result {
        switch cmd {
        case "pwd":
            return Result(exitCode: 0, stdout: virtualPath(for: cwd) + "\n", stderr: "")
        case "cd":
            let target = args.first ?? "/workspace"
            guard let url = resolvePath(target) else {
                return Result(exitCode: 1, stdout: "", stderr: "cd: path escapes workspace: \(target)\n")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return Result(exitCode: 1, stdout: "", stderr: "cd: not a directory: \(target)\n")
            }
            cwd = url
            env["PWD"] = virtualPath(for: cwd)
            return Result(exitCode: 0, stdout: "", stderr: "")
        case "echo":
            var noNewline = false
            var rest = args
            if rest.first == "-n" { noNewline = true; rest.removeFirst() }
            let out = rest.joined(separator: " ") + (noNewline ? "" : "\n")
            return Result(exitCode: 0, stdout: out, stderr: "")
        case "printf":
            guard let fmt = args.first else { return Result(exitCode: 0, stdout: "", stderr: "") }
            var out = fmt
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\r", with: "\r")
            for arg in args.dropFirst() {
                if let r = out.range(of: "%s") {
                    out.replaceSubrange(r, with: arg)
                } else if let r = out.range(of: "%d") {
                    out.replaceSubrange(r, with: "\(Int(arg) ?? 0)")
                }
            }
            return Result(exitCode: 0, stdout: out, stderr: "")
        case "true": return Result(exitCode: 0, stdout: "", stderr: "")
        case "false": return Result(exitCode: 1, stdout: "", stderr: "")
        case "uname":
            let all = args.contains("-a")
            let s = all
                ? "Linux pocketllm-posix 6.18.0-posix-minishell aarch64 iPadOS PocketLLM\n"
                : "Linux\n"
            return Result(exitCode: 0, stdout: s, stderr: "")
        case "date":
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime]
            return Result(exitCode: 0, stdout: fmt.string(from: Date()) + "\n", stderr: "")
        case "env":
            let lines = env.keys.sorted().map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n")
            return Result(exitCode: 0, stdout: lines + "\n", stderr: "")
        case "export":
            for arg in args {
                let parts = arg.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { env[String(parts[0])] = String(parts[1]) }
            }
            return Result(exitCode: 0, stdout: "", stderr: "")
        case "which":
            let known = Set(["ls", "pwd", "cd", "cat", "head", "tail", "grep", "find", "wc", "sort", "uniq", "cut", "tr", "sed", "diff", "tree", "mkdir", "rmdir", "cp", "mv", "rm", "touch", "stat", "du", "echo", "printf", "tee", "date", "uname", "env", "export", "which", "base64", "sha256sum", "md5sum", "xxd", "jq", "curl", "js", "node", "sleep", "true", "false", "realpath", "basename", "dirname"])
            var out = ""
            var missing = false
            for name in args {
                if known.contains(name) { out += "/usr/bin/\(name)\n" }
                else { missing = true }
            }
            return Result(exitCode: missing ? 1 : 0, stdout: out, stderr: "")
        case "sleep":
            let secs = min(10.0, max(0.0, Double(args.first ?? "0") ?? 0))
            let end = Date().addingTimeInterval(secs)
            while Date() < end {
                if isTimedOut() {
                    return Result(exitCode: 124, stdout: "", stderr: "sleep: timed out\n")
                }
                Thread.sleep(forTimeInterval: min(0.05, max(0.005, end.timeIntervalSinceNow)))
            }
            return Result(exitCode: 0, stdout: "", stderr: "")
        case "basename":
            guard let p = args.first else { return Result(exitCode: 1, stdout: "", stderr: "basename: missing operand\n") }
            return Result(exitCode: 0, stdout: (p as NSString).lastPathComponent + "\n", stderr: "")
        case "dirname":
            guard let p = args.first else { return Result(exitCode: 1, stdout: "", stderr: "dirname: missing operand\n") }
            let d = (p as NSString).deletingLastPathComponent
            return Result(exitCode: 0, stdout: (d.isEmpty ? "." : d) + "\n", stderr: "")
        case "realpath":
            guard let p = args.first, let url = resolvePath(p) else {
                return Result(exitCode: 1, stdout: "", stderr: "realpath: invalid path\n")
            }
            return Result(exitCode: 0, stdout: virtualPath(for: url) + "\n", stderr: "")
        case "ls": return cmdLs(args)
        case "tree": return cmdTree(args)
        case "mkdir": return cmdMkdir(args)
        case "rmdir": return cmdRmdir(args)
        case "touch": return cmdTouch(args)
        case "cp": return cmdCp(args)
        case "mv": return cmdMv(args)
        case "rm": return cmdRm(args)
        case "stat": return cmdStat(args)
        case "du": return cmdDu(args)
        case "find": return cmdFind(args)
        case "cat": return cmdCat(args, stdin: stdin)
        case "head": return cmdHeadTail(args, stdin: stdin, isTail: false)
        case "tail": return cmdHeadTail(args, stdin: stdin, isTail: true)
        case "wc": return cmdWc(args, stdin: stdin)
        case "grep": return cmdGrep(args, stdin: stdin)
        case "sort": return cmdSort(args, stdin: stdin)
        case "uniq": return cmdUniq(args, stdin: stdin)
        case "cut": return cmdCut(args, stdin: stdin)
        case "tr": return cmdTr(args, stdin: stdin)
        case "sed": return cmdSed(args, stdin: stdin)
        case "diff": return cmdDiff(args)
        case "tee": return cmdTee(args, stdin: stdin)
        case "base64": return cmdBase64(args, stdin: stdin)
        case "sha256sum": return cmdHash(args, stdin: stdin, sha256: true)
        case "md5sum": return cmdHash(args, stdin: stdin, sha256: false)
        case "xxd": return cmdXxd(args, stdin: stdin)
        case "jq": return cmdJq(args, stdin: stdin)
        case "curl": return cmdCurl(args)
        case "js", "node": return cmdJs(args, stdin: stdin)
        case "python", "python3":
            return Result(
                exitCode: 127,
                stdout: "",
                stderr: "python3 is not installed in POSIX Mini-Shell. Use `js` / `run_code` (JavaScriptCore), or boot the Kernarium Linux 6.18 VM with the `python:3.12-alpine` image in the Agent tab.\n"
            )
        default:
            return Result(
                exitCode: 127,
                stdout: "",
                stderr: "\(cmd): command not found in POSIX Mini-Shell (boot Kernarium Linux 6.18 VM for full Linux packages/binaries)\n"
            )
        }
    }

    // MARK: - Filesystem Built-ins

    private func cmdLs(_ args: [String]) -> Result {
        var showAll = false, longFmt = false, recursive = false
        var targets: [String] = []
        for a in args {
            if a.hasPrefix("-") && a.count > 1 {
                if a.contains("a") { showAll = true }
                if a.contains("l") { longFmt = true }
                if a.contains("R") { recursive = true }
            } else {
                targets.append(a)
            }
        }
        if targets.isEmpty { targets = ["."] }
        var out = ""
        let df = DateFormatter()
        df.dateFormat = "MMM dd HH:mm"

        func listDir(_ url: URL, header: String?) -> String? {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
            if !isDir.boolValue {
                return url.lastPathComponent + "\n"
            }
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
            let sorted = items.filter { showAll || !$0.hasPrefix(".") }.sorted()
            var block = ""
            if let header { block += "\(header):\n" }
            var subdirs: [URL] = []
            for name in sorted {
                let child = url.appendingPathComponent(name)
                let attrs = try? FileManager.default.attributesOfItem(atPath: child.path)
                let type = attrs?[.type] as? FileAttributeType
                let dirFlag = type == .typeDirectory
                if dirFlag { subdirs.append(child) }
                if longFmt {
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let date = (attrs?[.modificationDate] as? Date) ?? Date()
                    let mode = dirFlag ? "drwxr-xr-x" : "-rw-r--r--"
                    let sizeCol = String(format: "%8lld", size)
                    block += "\(mode) \(sizeCol) \(df.string(from: date)) \(name)\(dirFlag ? "/" : "")\n"
                } else {
                    block += name + (dirFlag ? "/\n" : "\n")
                }
            }
            if recursive {
                for sub in subdirs {
                    if let subOut = listDir(sub, header: virtualPath(for: sub)) {
                        block += "\n" + subOut
                    }
                }
            }
            return block
        }

        for t in targets {
            guard let url = resolvePath(t), let txt = listDir(url, header: targets.count > 1 ? t : nil) else {
                return Result(exitCode: 1, stdout: out, stderr: "ls: cannot access '\(t)'\n")
            }
            out += txt
        }
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdTree(_ args: [String]) -> Result {
        let target = args.first(where: { !$0.hasPrefix("-") }) ?? "."
        guard let root = resolvePath(target) else {
            return Result(exitCode: 1, stdout: "", stderr: "tree: invalid path\n")
        }
        var lines: [String] = [virtualPath(for: root)]
        func walk(_ dir: URL, prefix: String, depth: Int) {
            if depth > 4 || lines.count > 400 { return }
            let items = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { !$0.hasPrefix(".") }.sorted()
            for (idx, name) in items.enumerated() {
                let isLast = idx == items.count - 1
                let child = dir.appendingPathComponent(name)
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: child.path, isDirectory: &isDir)
                lines.append("\(prefix)\(isLast ? "└── " : "├── ")\(name)\(isDir.boolValue ? "/" : "")")
                if isDir.boolValue {
                    walk(child, prefix: prefix + (isLast ? "    " : "│   "), depth: depth + 1)
                }
            }
        }
        walk(root, prefix: "", depth: 0)
        return Result(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "")
    }

    private func cmdMkdir(_ args: [String]) -> Result {
        let parents = args.contains("-p")
        let paths = args.filter { !$0.hasPrefix("-") }
        guard !paths.isEmpty else { return Result(exitCode: 1, stdout: "", stderr: "mkdir: missing operand\n") }
        for p in paths {
            guard let url = resolvePath(p) else {
                return Result(exitCode: 1, stdout: "", stderr: "mkdir: path escapes workspace: \(p)\n")
            }
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: parents)
            } catch {
                return Result(exitCode: 1, stdout: "", stderr: "mkdir: \(error.localizedDescription)\n")
            }
        }
        return Result(exitCode: 0, stdout: "", stderr: "")
    }

    private func cmdRmdir(_ args: [String]) -> Result {
        for p in args.filter({ !$0.hasPrefix("-") }) {
            guard let url = resolvePath(p), url.path != workspaceCanonPath else {
                return Result(exitCode: 1, stdout: "", stderr: "rmdir: invalid target: \(p)\n")
            }
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            if !contents.isEmpty {
                return Result(exitCode: 1, stdout: "", stderr: "rmdir: directory not empty: \(p)\n")
            }
            try? FileManager.default.removeItem(at: url)
        }
        return Result(exitCode: 0, stdout: "", stderr: "")
    }

    private func cmdTouch(_ args: [String]) -> Result {
        for p in args.filter({ !$0.hasPrefix("-") }) {
            guard let url = resolvePath(p) else {
                return Result(exitCode: 1, stdout: "", stderr: "touch: path escapes workspace: \(p)\n")
            }
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            } else {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: Data())
            }
        }
        return Result(exitCode: 0, stdout: "", stderr: "")
    }

    private func cmdCp(_ args: [String]) -> Result {
        let paths = args.filter { !$0.hasPrefix("-") }
        guard paths.count >= 2,
              let src = resolvePath(paths[0]),
              let dst = resolvePath(paths[1]) else {
            return Result(exitCode: 1, stdout: "", stderr: "cp: usage: cp [-r] <src> <dst>\n")
        }
        var dstIsDir: ObjCBool = false
        let finalDst = (FileManager.default.fileExists(atPath: dst.path, isDirectory: &dstIsDir) && dstIsDir.boolValue)
            ? dst.appendingPathComponent(src.lastPathComponent) : dst
        do {
            try? FileManager.default.removeItem(at: finalDst)
            try FileManager.default.copyItem(at: src, to: finalDst)
            return Result(exitCode: 0, stdout: "", stderr: "")
        } catch {
            return Result(exitCode: 1, stdout: "", stderr: "cp: \(error.localizedDescription)\n")
        }
    }

    private func cmdMv(_ args: [String]) -> Result {
        let paths = args.filter { !$0.hasPrefix("-") }
        guard paths.count >= 2,
              let src = resolvePath(paths[0]),
              let dst = resolvePath(paths[1]),
              src.path != workspaceCanonPath else {
            return Result(exitCode: 1, stdout: "", stderr: "mv: usage: mv <src> <dst>\n")
        }
        var dstIsDir: ObjCBool = false
        let finalDst = (FileManager.default.fileExists(atPath: dst.path, isDirectory: &dstIsDir) && dstIsDir.boolValue)
            ? dst.appendingPathComponent(src.lastPathComponent) : dst
        do {
            try? FileManager.default.removeItem(at: finalDst)
            try FileManager.default.moveItem(at: src, to: finalDst)
            return Result(exitCode: 0, stdout: "", stderr: "")
        } catch {
            return Result(exitCode: 1, stdout: "", stderr: "mv: \(error.localizedDescription)\n")
        }
    }

    private func cmdRm(_ args: [String]) -> Result {
        let recursive = args.contains(where: { $0.hasPrefix("-") && ($0.contains("r") || $0.contains("R")) })
        let force = args.contains(where: { $0.hasPrefix("-") && $0.contains("f") })
        for p in args.filter({ !$0.hasPrefix("-") }) {
            guard let url = resolvePath(p), url.path != workspaceCanonPath else {
                return Result(exitCode: 1, stdout: "", stderr: "rm: refusing to remove workspace root or escaped path: \(p)\n")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                if force { continue }
                return Result(exitCode: 1, stdout: "", stderr: "rm: cannot remove '\(p)': No such file\n")
            }
            if isDir.boolValue && !recursive {
                return Result(exitCode: 1, stdout: "", stderr: "rm: cannot remove '\(p)': Is a directory (use -r)\n")
            }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                if !force { return Result(exitCode: 1, stdout: "", stderr: "rm: \(error.localizedDescription)\n") }
            }
        }
        return Result(exitCode: 0, stdout: "", stderr: "")
    }

    private func cmdStat(_ args: [String]) -> Result {
        var out = ""
        for p in args.filter({ !$0.hasPrefix("-") }) {
            guard let url = resolvePath(p),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return Result(exitCode: 1, stdout: out, stderr: "stat: cannot stat '\(p)'\n")
            }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let type = (attrs[.type] as? FileAttributeType) == .typeDirectory ? "directory" : "regular file"
            let mtime = (attrs[.modificationDate] as? Date) ?? Date()
            out += "  File: \(virtualPath(for: url))\n  Type: \(type)\n  Size: \(size) bytes\nModify: \(mtime)\n"
        }
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdDu(_ args: [String]) -> Result {
        let target = args.first(where: { !$0.hasPrefix("-") }) ?? "."
        guard let root = resolvePath(target) else {
            return Result(exitCode: 1, stdout: "", stderr: "du: invalid path\n")
        }
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                total += Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        let kb = max(1, (total + 1023) / 1024)
        return Result(exitCode: 0, stdout: "\(kb)K\t\(target)\n", stderr: "")
    }

    private func cmdFind(_ args: [String]) -> Result {
        var startPath = "."
        var namePat: String?
        var ci = false
        var typeFilter: String?
        var i = 0
        if let first = args.first, !first.hasPrefix("-") {
            startPath = first; i = 1
        }
        while i < args.count {
            if args[i] == "-name", i + 1 < args.count { namePat = args[i + 1]; ci = false; i += 2 }
            else if args[i] == "-iname", i + 1 < args.count { namePat = args[i + 1]; ci = true; i += 2 }
            else if args[i] == "-type", i + 1 < args.count { typeFilter = args[i + 1]; i += 2 }
            else { i += 1 }
        }
        guard let root = resolvePath(startPath) else {
            return Result(exitCode: 1, stdout: "", stderr: "find: invalid path\n")
        }
        var hits: [String] = []
        if let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in en {
                if isTimedOut() {
                    return Result(exitCode: 124, stdout: hits.sorted().joined(separator: "\n"), stderr: "find: timed out\n")
                }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if typeFilter == "f" && isDir { continue }
                if typeFilter == "d" && !isDir { continue }
                if let pat = namePat, !wildcardMatch(pattern: pat, text: url.lastPathComponent, caseInsensitive: ci) {
                    continue
                }
                hits.append(virtualPath(for: url))
                if hits.count >= 500 { break }
            }
        }
        return Result(exitCode: 0, stdout: hits.sorted().joined(separator: "\n") + (hits.isEmpty ? "" : "\n"), stderr: "")
    }

    // MARK: - Text & Data Built-ins

    private func readInputs(_ files: [String], stdin: String) -> (String, String?) {
        if files.isEmpty { return (stdin, nil) }
        var combined = ""
        for f in files {
            guard let url = resolvePath(f),
                  let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else {
                return (combined, "cannot read '\(f)'\n")
            }
            combined.append(text)
        }
        return (combined, nil)
    }

    private func cmdCat(_ args: [String], stdin: String) -> Result {
        let numbered = args.contains("-n")
        let files = args.filter { !$0.hasPrefix("-") }
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "cat: \(err)") }
        if !numbered { return Result(exitCode: 0, stdout: text, stderr: "") }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let out = lines.enumerated().map { String(format: "%6d\t", $0.offset + 1) + String($0.element) }.joined(separator: "\n")
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdHeadTail(_ args: [String], stdin: String, isTail: Bool) -> Result {
        var count = 10
        var files: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "-n", i + 1 < args.count, let n = Int(args[i + 1]) {
                count = max(0, n); i += 2
            } else if args[i].hasPrefix("-n"), let n = Int(args[i].dropFirst(2)) {
                count = max(0, n); i += 1
            } else if args[i].hasPrefix("-"), let n = Int(args[i].dropFirst(1)) {
                count = max(0, n); i += 1
            } else {
                files.append(args[i]); i += 1
            }
        }
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "\(isTail ? "tail" : "head"): \(err)") }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let slice = isTail ? Array(lines.suffix(count)) : Array(lines.prefix(count))
        return Result(exitCode: 0, stdout: slice.joined(separator: "\n") + (slice.isEmpty ? "" : "\n"), stderr: "")
    }

    private func cmdWc(_ args: [String], stdin: String) -> Result {
        let flags = Set(args.filter { $0.hasPrefix("-") }.flatMap { $0.dropFirst() })
        let files = args.filter { !$0.hasPrefix("-") }
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "wc: \(err)") }
        let lineCount = text.filter { $0 == "\n" }.count
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        let byteCount = text.utf8.count
        if flags.isEmpty {
            return Result(exitCode: 0, stdout: "\(lineCount) \(wordCount) \(byteCount)\n", stderr: "")
        }
        var parts: [String] = []
        if flags.contains("l") { parts.append("\(lineCount)") }
        if flags.contains("w") { parts.append("\(wordCount)") }
        if flags.contains("c") || flags.contains("m") { parts.append("\(byteCount)") }
        return Result(exitCode: 0, stdout: parts.joined(separator: " ") + "\n", stderr: "")
    }

    private func cmdGrep(_ args: [String], stdin: String) -> Result {
        var ci = false, numbered = false, invert = false, countOnly = false, recursive = false
        var positional: [String] = []
        for a in args {
            if a.hasPrefix("-") && a.count > 1 {
                if a.contains("i") { ci = true }
                if a.contains("n") { numbered = true }
                if a.contains("v") { invert = true }
                if a.contains("c") { countOnly = true }
                if a.contains("r") || a.contains("R") { recursive = true }
            } else {
                positional.append(a)
            }
        }
        guard let pattern = positional.first else {
            return Result(exitCode: 2, stdout: "", stderr: "grep: missing pattern\n")
        }
        let regexOpts: NSRegularExpression.Options = ci ? [.caseInsensitive] : []
        let regex = try? NSRegularExpression(pattern: pattern, options: regexOpts)

        func matches(_ line: String) -> Bool {
            let hit: Bool
            if let regex {
                hit = regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
            } else {
                hit = ci ? line.lowercased().contains(pattern.lowercased()) : line.contains(pattern)
            }
            return invert ? !hit : hit
        }

        var targets: [(label: String?, content: String)] = []
        let files = Array(positional.dropFirst())
        if files.isEmpty {
            targets.append((nil, stdin))
        } else {
            for f in files {
                guard let url = resolvePath(f) else { continue }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    if recursive, let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) {
                        for case let child as URL in en {
                            if (try? child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                               let txt = try? String(contentsOf: child, encoding: .utf8) {
                                targets.append((virtualPath(for: child), txt))
                            }
                        }
                    }
                } else if let txt = try? String(contentsOf: url, encoding: .utf8) {
                    targets.append((files.count > 1 || recursive ? f : nil, txt))
                }
            }
        }

        var outLines: [String] = []
        var totalHits = 0
        for t in targets {
            let lines = t.content.components(separatedBy: "\n")
            var fileHits = 0
            for (idx, line) in lines.enumerated() {
                if idx == lines.count - 1 && line.isEmpty { continue }
                if matches(line) {
                    fileHits += 1
                    totalHits += 1
                    if !countOnly {
                        var prefix = ""
                        if let label = t.label { prefix += "\(label):" }
                        if numbered { prefix += "\(idx + 1):" }
                        outLines.append("\(prefix)\(line)")
                    }
                }
            }
            if countOnly {
                outLines.append(t.label != nil ? "\(t.label!):\(fileHits)" : "\(fileHits)")
            }
        }
        let out = outLines.isEmpty ? "" : outLines.joined(separator: "\n") + "\n"
        return Result(exitCode: totalHits > 0 ? 0 : 1, stdout: out, stderr: "")
    }

    private func cmdSort(_ args: [String], stdin: String) -> Result {
        let rev = args.contains("-r")
        let numeric = args.contains("-n")
        let unique = args.contains("-u")
        let files = args.filter { !$0.hasPrefix("-") }
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "sort: \(err)") }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        lines.sort { a, b in
            let ord: Bool
            if numeric {
                ord = (Double(a.trimmingCharacters(in: .whitespaces)) ?? 0) < (Double(b.trimmingCharacters(in: .whitespaces)) ?? 0)
            } else {
                ord = a < b
            }
            return rev ? !ord : ord
        }
        if unique {
            var dedup: [String] = []
            for l in lines where dedup.last != l { dedup.append(l) }
            lines = dedup
        }
        return Result(exitCode: 0, stdout: lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"), stderr: "")
    }

    private func cmdUniq(_ args: [String], stdin: String) -> Result {
        let count = args.contains("-c")
        let files = args.filter { !$0.hasPrefix("-") }
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "uniq: \(err)") }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var out: [String] = []
        var i = 0
        while i < lines.count {
            var j = i + 1
            while j < lines.count && lines[j] == lines[i] { j += 1 }
            out.append(count ? String(format: "%7d ", j - i) + lines[i] : lines[i])
            i = j
        }
        return Result(exitCode: 0, stdout: out.joined(separator: "\n") + (out.isEmpty ? "" : "\n"), stderr: "")
    }

    private func cmdCut(_ args: [String], stdin: String) -> Result {
        var delim = "\t"
        var fieldSpec = "1"
        var files: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "-d", i + 1 < args.count { delim = args[i + 1]; i += 2 }
            else if args[i].hasPrefix("-d") { delim = String(args[i].dropFirst(2)); i += 1 }
            else if args[i] == "-f", i + 1 < args.count { fieldSpec = args[i + 1]; i += 2 }
            else if args[i].hasPrefix("-f") { fieldSpec = String(args[i].dropFirst(2)); i += 1 }
            else { files.append(args[i]); i += 1 }
        }
        let indices = fieldSpec.split(separator: ",").compactMap { Int($0) }.map { max(1, $0) - 1 }
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "cut: \(err)") }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let out = lines.map { line -> String in
            let cols = line.components(separatedBy: delim)
            return indices.compactMap { $0 < cols.count ? cols[$0] : nil }.joined(separator: delim)
        }.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdTr(_ args: [String], stdin: String) -> Result {
        let delete = args.contains("-d")
        let sets = args.filter { !$0.hasPrefix("-") }
        guard let set1 = sets.first else { return Result(exitCode: 1, stdout: "", stderr: "tr: missing operand\n") }
        let s1 = set1.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\r", with: "\r")
        if delete {
            let removeSet = Set(s1)
            return Result(exitCode: 0, stdout: String(stdin.filter { !removeSet.contains($0) }), stderr: "")
        }
        guard sets.count >= 2 else { return Result(exitCode: 1, stdout: "", stderr: "tr: missing replacement set\n") }
        let s2 = sets[1].replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\r", with: "\r")
        let a1 = Array(s1), a2 = Array(s2)
        guard !a2.isEmpty else { return Result(exitCode: 0, stdout: stdin, stderr: "") }
        let mapped = stdin.map { ch -> Character in
            if let idx = a1.firstIndex(of: ch) { return a2[min(idx, a2.count - 1)] }
            return ch
        }
        return Result(exitCode: 0, stdout: String(mapped), stderr: "")
    }

    private func cmdSed(_ args: [String], stdin: String) -> Result {
        let pos = args.filter { !$0.hasPrefix("-") }
        guard let expr = pos.first, expr.hasPrefix("s"), expr.count >= 4 else {
            return Result(exitCode: 1, stdout: "", stderr: "sed: supports s/pattern/replacement/[g]\n")
        }
        let delim = expr[expr.index(after: expr.startIndex)]
        let parts = expr.dropFirst(2).split(separator: delim, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return Result(exitCode: 1, stdout: "", stderr: "sed: malformed expression\n") }
        let pat = String(parts[0])
        let rep = String(parts[1])
        let global = parts.count >= 3 && parts[2].contains("g")
        let files = Array(pos.dropFirst())
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "sed: \(err)") }
        guard let regex = try? NSRegularExpression(pattern: pat) else {
            return Result(exitCode: 1, stdout: "", stderr: "sed: invalid regex\n")
        }
        let lines = text.components(separatedBy: "\n")
        let out = lines.map { line -> String in
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            if global {
                return regex.stringByReplacingMatches(in: line, range: range, withTemplate: rep)
            } else if let m = regex.firstMatch(in: line, range: range) {
                return regex.stringByReplacingMatches(in: line, range: m.range, withTemplate: rep)
            }
            return line
        }.joined(separator: "\n")
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdDiff(_ args: [String]) -> Result {
        let files = args.filter { !$0.hasPrefix("-") }
        guard files.count == 2,
              let u1 = resolvePath(files[0]), let u2 = resolvePath(files[1]),
              let s1 = try? String(contentsOf: u1, encoding: .utf8),
              let s2 = try? String(contentsOf: u2, encoding: .utf8) else {
            return Result(exitCode: 2, stdout: "", stderr: "diff: usage: diff <file1> <file2>\n")
        }
        if s1 == s2 { return Result(exitCode: 0, stdout: "", stderr: "") }
        let l1 = s1.components(separatedBy: "\n")
        let l2 = s2.components(separatedBy: "\n")
        var out = "--- \(files[0])\n+++ \(files[1])\n"
        let diff = l2.difference(from: l1)
        for change in diff {
            switch change {
            case .remove(let off, let elem, _): out += "-\(off + 1): \(elem)\n"
            case .insert(let off, let elem, _): out += "+\(off + 1): \(elem)\n"
            }
        }
        return Result(exitCode: 1, stdout: out, stderr: "")
    }

    private func cmdTee(_ args: [String], stdin: String) -> Result {
        let append = args.contains("-a")
        for f in args.filter({ !$0.hasPrefix("-") }) {
            guard let url = resolvePath(f) else { continue }
            if append && FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) {
                    try? fh.seekToEnd()
                    try? fh.write(contentsOf: Data(stdin.utf8))
                    try? fh.close()
                }
            } else {
                try? Data(stdin.utf8).write(to: url)
            }
        }
        return Result(exitCode: 0, stdout: stdin, stderr: "")
    }

    private func cmdBase64(_ args: [String], stdin: String) -> Result {
        let decode = args.contains("-d") || args.contains("--decode")
        let files = args.filter { !$0.hasPrefix("-") }
        let rawData: Data
        if let f = files.first, let url = resolvePath(f), let d = try? Data(contentsOf: url) {
            rawData = d
        } else {
            rawData = Data(stdin.utf8)
        }
        if decode {
            let cleaned = String(decoding: rawData, as: UTF8.self).filter { !$0.isWhitespace }
            guard let dec = Data(base64Encoded: cleaned) else {
                return Result(exitCode: 1, stdout: "", stderr: "base64: invalid input\n")
            }
            return Result(exitCode: 0, stdout: String(decoding: dec, as: UTF8.self), stderr: "")
        }
        return Result(exitCode: 0, stdout: rawData.base64EncodedString() + "\n", stderr: "")
    }

    private func cmdHash(_ args: [String], stdin: String, sha256: Bool) -> Result {
        func digestHex(_ data: Data) -> String {
            if sha256 {
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            } else {
                return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
        }
        let files = args.filter { !$0.hasPrefix("-") }
        if files.isEmpty {
            return Result(exitCode: 0, stdout: "\(digestHex(Data(stdin.utf8)))  -\n", stderr: "")
        }
        var out = ""
        for f in files {
            guard let url = resolvePath(f), let d = try? Data(contentsOf: url) else {
                return Result(exitCode: 1, stdout: out, stderr: "cannot read '\(f)'\n")
            }
            out += "\(digestHex(d))  \(f)\n"
        }
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdXxd(_ args: [String], stdin: String) -> Result {
        let files = args.filter { !$0.hasPrefix("-") }
        let data: Data
        if let f = files.first, let url = resolvePath(f), let d = try? Data(contentsOf: url) {
            data = d.prefix(4096)
        } else {
            data = Data(stdin.utf8).prefix(4096)
        }
        var out = ""
        let bytes = Array(data)
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            let chunk = bytes[offset..<min(offset + 16, bytes.count)]
            let hex = chunk.map { String(format: "%02x", $0) }.joined(separator: " ")
            let ascii = chunk.map { (32...126).contains($0) ? String(UnicodeScalar($0)) : "." }.joined()
            let hexPadded = hex.padding(toLength: 47, withPad: " ", startingAt: 0)
            out += String(format: "%08x: ", offset) + "\(hexPadded)  \(ascii)\n"
        }
        return Result(exitCode: 0, stdout: out, stderr: "")
    }

    private func cmdJq(_ args: [String], stdin: String) -> Result {
        let rawOut = args.contains("-r")
        let pos = args.filter { !$0.hasPrefix("-") }
        let filter = pos.first ?? "."
        let files = Array(pos.dropFirst())
        let (text, err) = readInputs(files, stdin: stdin)
        if let err { return Result(exitCode: 1, stdout: "", stderr: "jq: \(err)") }
        guard let data = text.data(using: .utf8),
              var current = try? JSONSerialization.jsonObject(with: data) else {
            return Result(exitCode: 1, stdout: "", stderr: "jq: invalid JSON input\n")
        }
        if filter != "." {
            let parts = filter.trimmingCharacters(in: CharacterSet(charactersIn: ".")).split(separator: ".")
            for part in parts {
                let s = String(part)
                if let dict = current as? [String: Any], let next = dict[s] {
                    current = next
                } else if let idx = Int(s), let arr = current as? [Any], idx >= 0 && idx < arr.count {
                    current = arr[idx]
                } else {
                    return Result(exitCode: 0, stdout: "null\n", stderr: "")
                }
            }
        }
        if rawOut, let str = current as? String {
            return Result(exitCode: 0, stdout: str + "\n", stderr: "")
        }
        if JSONSerialization.isValidJSONObject(current),
           let pretty = try? JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: pretty, encoding: .utf8) {
            return Result(exitCode: 0, stdout: s + "\n", stderr: "")
        }
        return Result(exitCode: 0, stdout: "\(current)\n", stderr: "")
    }

    private func cmdCurl(_ args: [String]) -> Result {
        var method = "GET"
        var headers: [String: String] = [:]
        var body: String?
        var headOnly = false
        var urlStr: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "-X": if i + 1 < args.count { method = args[i + 1]; i += 2 } else { i += 1 }
            case "-H":
                if i + 1 < args.count {
                    let parts = args[i + 1].split(separator: ":", maxSplits: 1)
                    if parts.count == 2 {
                        headers[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                            String(parts[1]).trimmingCharacters(in: .whitespaces)
                    }
                    i += 2
                } else { i += 1 }
            case "-d", "--data":
                if i + 1 < args.count {
                    body = args[i + 1]
                    if method == "GET" { method = "POST" }
                    i += 2
                } else { i += 1 }
            case "-I", "--head": headOnly = true; method = "HEAD"; i += 1
            default:
                if !args[i].hasPrefix("-") { urlStr = args[i] }
                i += 1
            }
        }
        guard let urlStr, let url = URL(string: urlStr) else {
            return Result(exitCode: 3, stdout: "", stderr: "curl: missing or invalid URL\n")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body { req.httpBody = Data(body.utf8) }

        guard !Thread.isMainThread else {
            return Result(exitCode: 1, stdout: "", stderr: "curl: cannot run synchronously on the main thread\n")
        }
        final class Box {
            let lock = NSLock()
            var data: Data?
            var resp: HTTPURLResponse?
            var err: Error?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { d, r, e in
            box.lock.lock()
            box.data = d
            box.resp = r as? HTTPURLResponse
            box.err = e
            box.lock.unlock()
            sem.signal()
        }
        task.resume()
        let remaining = currentDeadline.map { max(0.5, $0.timeIntervalSinceNow) } ?? 22.0
        if sem.wait(timeout: .now() + min(22.0, remaining)) == .timedOut {
            task.cancel()
            return Result(exitCode: 28, stdout: "", stderr: "curl: request timed out\n")
        }
        box.lock.lock()
        let outData = box.data
        let outResp = box.resp
        let outErr = box.err
        box.lock.unlock()

        if let outErr {
            return Result(exitCode: 7, stdout: "", stderr: "curl: \(outErr.localizedDescription)\n")
        }
        if headOnly, let resp = outResp {
            var hdr = "HTTP \(resp.statusCode)\n"
            for (k, v) in resp.allHeaderFields { hdr += "\(k): \(v)\n" }
            return Result(exitCode: 0, stdout: hdr, stderr: "")
        }
        let txt = String(decoding: (outData ?? Data()).prefix(32_000), as: UTF8.self)
        return Result(exitCode: 0, stdout: txt, stderr: "")
    }

    private func cmdJs(_ args: [String], stdin: String) -> Result {
        let code: String
        if args.first == "-e", args.count >= 2 {
            code = args[1]
        } else if let f = args.first, let url = resolvePath(f), let s = try? String(contentsOf: url, encoding: .utf8) {
            code = s
        } else if !stdin.isEmpty {
            code = stdin
        } else {
            return Result(exitCode: 1, stdout: "", stderr: "js: usage: js -e '<code>' | js <file.js>\n")
        }
        let outcome = AgentToolExecutor.shared.runJavaScript(code: code, workspaceURL: workspaceRoot)
        return Result(
            exitCode: outcome.isError ? 1 : 0,
            stdout: outcome.isError ? "" : outcome.content + (outcome.content.hasSuffix("\n") ? "" : "\n"),
            stderr: outcome.isError ? outcome.content + "\n" : ""
        )
    }
}
