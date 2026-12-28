import Combine
import Darwin
import Foundation
import Metal
import MetalKit

/// Small headless Linux 6.18 execution environment powered by `Kimi-syl/Kernarium`
/// (`KRuntime_6_18_4K.framework`, Runtime API v65).
///
/// Design for 8 GB iPad Air M2 alongside Qwen4-35B-A3B:
/// - Dynamically loads `KRuntime_6_18_4K.framework` via `dlopen` when bundled
///   in `Frameworks/` (or falls back gracefully to PocketLLM's zero-RAM built-in
///   `POSIXMiniShell` when the framework is not embedded or the VM is stopped).
/// - Boots tiny arm64 Linux images (`.docker.tar`, `.tar.gz`, `.ext4`, `.img`)
///   with a compact default RAM budget (128 MiB, configurable 64–512 MiB),
///   GPU held idle (`set_gpu_hold(1)`), and periodic page-cache trimming enabled
///   so the Linux guest stays lean next to the LLM.
/// - Exposes synchronous sentinel-framed command execution over the guest's
///   serial console (`send_console_input` / `set_console_output_callback`) plus
///   base64 workspace sync between `Documents/AgentWorkspace` and `/workspace`.
final class KernariumLinuxEngine: ObservableObject {

    static let shared = KernariumLinuxEngine()

    enum VMState: String {
        case runtimeMissing = "Runtime not bundled"
        case stopped = "Stopped"
        case booting = "Booting Linux 6.18…"
        case running = "Linux 6.18 Ready"
        case quiesced = "Suspended"
        case error = "Error"
    }

    struct CommandResult {
        let exitCode: Int
        let output: String
        let timedOut: Bool
        let backend: String
    }

    @Published private(set) var runtimeAvailable = false
    @Published private(set) var runtimePath: String?
    @Published private(set) var state: VMState = .stopped
    @Published private(set) var installedImages: [URL] = []
    @Published var selectedImageName: String = ""
    /// Kernarium Runtime API v65 enforces `guest_memory_minimum_mib = 512` in 64 MiB steps.
    @Published var guestMemoryMB: Int = 512
    @Published private(set) var isPullingImage = false
    @Published private(set) var pullStatus: String = ""
    @Published private(set) var consoleLog: String = ""
    @Published private(set) var lastError: String?

    let imagesDir: URL
    let overlaysDir: URL

    private var dlHandle: UnsafeMutableRawPointer?
    private var api: UnsafePointer<pocket_kernarium_api>?
    private var headlessMetalView: MTKView?
    private let vmQueue = DispatchQueue(label: "ai.pocketllm.kernarium.vm", qos: .utility)
    private let consoleLock = NSLock()
    private var consoleBuffer = ""
    private var consoleWaiters: [DispatchSemaphore] = []
    private let commandSerialQueue = DispatchQueue(label: "ai.pocketllm.kernarium.cmd", qos: .userInitiated)
    private let commandQueueKey = DispatchSpecificKey<Bool>()

    private init() {
        commandSerialQueue.setSpecific(key: commandQueueKey, value: true)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        imagesDir = docs.appendingPathComponent("LinuxImages", isDirectory: true)
        overlaysDir = docs.appendingPathComponent("LinuxOverlays", isDirectory: true)
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: overlaysDir, withIntermediateDirectories: true)

        probeRuntimeFramework()
        refreshImages()
    }

    var isRunning: Bool {
        state == .running
    }

    // MARK: - Runtime Discovery (dlopen KRuntime_6_18_4K.framework)

    func probeRuntimeFramework() {
        var candidates: [URL] = []
        if let fwDir = Bundle.main.privateFrameworksURL {
            candidates.append(fwDir.appendingPathComponent("KRuntime_6_18_4K.framework/KRuntime_6_18_4K"))
            candidates.append(fwDir.appendingPathComponent("KRuntime_Headless_6_18_4K.framework/KRuntime_Headless_6_18_4K"))
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        candidates.append(docs.appendingPathComponent("KernariumRuntime/KRuntime_6_18_4K.framework/KRuntime_6_18_4K"))

        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if loadRuntime(at: url.path) {
                return
            }
        }
        DispatchQueue.main.async {
            self.runtimeAvailable = false
            self.runtimePath = nil
            self.state = .runtimeMissing
        }
    }

    private func loadRuntime(at path: String) -> Bool {
        if api != nil { return true }
        // Pre-load companion @rpath frameworks by explicit path so dlopen works
        // reliably even inside LiveContainer's guest dyld environment.
        let fwRoot = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for companion in [
            "KosmicKrisp.framework/KosmicKrisp",
            "MesaGallium.framework/MesaGallium",
            "MesaEGL.framework/MesaEGL",
        ] {
            let companionPath = fwRoot.appendingPathComponent(companion).path
            if FileManager.default.fileExists(atPath: companionPath) {
                _ = dlopen(companionPath, RTLD_NOW | RTLD_GLOBAL)
            }
        }
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "dlopen failed"
            DispatchQueue.main.async {
                self.lastError = "Kernarium runtime load failed: \(err)"
            }
            return false
        }
        guard let sym = dlsym(handle, "kernarium_runtime_get_api_v28") else {
            dlclose(handle)
            return false
        }
        let getter = unsafeBitCast(sym, to: pocket_kernarium_get_api_fn.self)
        guard let table = getter() else {
            dlclose(handle)
            return false
        }
        guard table.pointee.abi_version == POCKET_KERNARIUM_API_VERSION,
              table.pointee.guest_flavor == UInt32(POCKET_KERNARIUM_GUEST_LINUX) else {
            dlclose(handle)
            DispatchQueue.main.async {
                self.lastError = "Kernarium runtime ABI mismatch (expected v\(POCKET_KERNARIUM_API_VERSION) Linux, got v\(table.pointee.abi_version))."
            }
            return false
        }
        self.dlHandle = handle
        self.api = table
        DispatchQueue.main.async {
            self.runtimeAvailable = true
            self.runtimePath = path
            self.state = .stopped
            self.lastError = nil
        }
        return true
    }

    // MARK: - Rootfs Image Management

    func refreshImages() {
        let exts = ["tar", "gz", "xz", "ext4", "img", "squashfs", "erofs"]
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: imagesDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let filtered = entries.filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        DispatchQueue.main.async {
            self.installedImages = filtered
            if self.selectedImageName.isEmpty || !filtered.contains(where: { $0.lastPathComponent == self.selectedImageName }) {
                self.selectedImageName = filtered.first?.lastPathComponent ?? ""
            }
        }
    }

    func pullOCIImage(_ reference: String) {
        guard !isPullingImage else { return }
        DispatchQueue.main.async {
            self.isPullingImage = true
            self.pullStatus = "Starting pull for \(reference)…"
            self.lastError = nil
        }
        Task {
            do {
                let url = try await KernariumDockerPull.pull(reference: reference, into: imagesDir) { status in
                    DispatchQueue.main.async {
                        self.pullStatus = status
                    }
                }
                await MainActor.run {
                    self.isPullingImage = false
                    self.selectedImageName = url.lastPathComponent
                    self.refreshImages()
                }
            } catch {
                await MainActor.run {
                    self.isPullingImage = false
                    self.pullStatus = ""
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - VM Lifecycle

    func boot() {
        guard let api else {
            DispatchQueue.main.async {
                self.lastError = "KRuntime_6_18_4K.framework is not embedded in this build. Use POSIX Mini-Shell (active automatically) or run ios-app/scripts/fetch-kernarium-runtime.sh before building."
            }
            return
        }
        guard state == .stopped || state == .error else { return }
        guard let rootfsURL = installedImages.first(where: { $0.lastPathComponent == selectedImageName }) ?? installedImages.first else {
            DispatchQueue.main.async {
                self.lastError = "Pull an arm64 Linux image first (e.g. alpine:latest, 3.5 MB)."
            }
            return
        }

        let overlayURL = overlaysDir.appendingPathComponent("\(rootfsURL.deletingPathExtension().lastPathComponent).overlay.img")
        if !FileManager.default.fileExists(atPath: overlayURL.path) {
            // 512 MiB sparse overlay file (APFS consumes zero blocks until written).
            FileManager.default.createFile(atPath: overlayURL.path, contents: nil)
            if let fh = try? FileHandle(forWritingTo: overlayURL) {
                try? fh.truncate(atOffset: 512 * 1024 * 1024)
                try? fh.close()
            }
        }
        let sessionRecURL = overlaysDir.appendingPathComponent("session-record.json")
        // Remove any previous session record so error reporting only reflects this boot attempt.
        try? FileManager.default.removeItem(at: sessionRecURL)
        // Kernarium enforces `guest_memory_minimum_mib = 512` and `guest_memory_step_mib = 64`.
        let clampedMB = max(512, min(2048, guestMemoryMB))
        let memMB = UInt32(((clampedMB + 63) / 64) * 64)

        // Ensure Mesa has a writable shader cache directory inside the iOS sandbox
        // and selects the Zink Vulkan-on-Metal driver, matching KernariumApp.swift.
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let mesaCache = caches.appendingPathComponent("mesa_shader_cache", isDirectory: true)
            try? FileManager.default.createDirectory(at: mesaCache, withIntermediateDirectories: true)
            setenv("MESA_SHADER_CACHE_DIR", mesaCache.path, 0)
            setenv("MESA_SHADER_CACHE_MAX_SIZE", "64M", 0)
        }
        #if targetEnvironment(simulator)
        setenv("LIBGL_ALWAYS_SOFTWARE", "true", 0)
        #else
        setenv("MESA_LOADER_DRIVER_OVERRIDE", "zink", 0)
        #endif

        // `runtimeRun(view, boot)` rejects `view == nullptr` with `-1` (`-UML_EMULATOR_INVALID_ARGUMENT`).
        // Allocate and retain a lightweight offscreen MTKView with explicit drawable size on the
        // main thread while keeping GPU held idle.
        let makeOffscreenView: () -> MTKView = {
            let v = self.headlessMetalView ?? MTKView(
                frame: CGRect(x: 0, y: 0, width: 640, height: 480),
                device: MTLCreateSystemDefaultDevice()
            )
            v.isPaused = true
            v.enableSetNeedsDisplay = true
            v.autoResizeDrawable = false
            v.contentScaleFactor = 1.0
            v.drawableSize = CGSize(width: 640, height: 480)
            v.layoutIfNeeded()
            self.headlessMetalView = v
            return v
        }
        let metalView: MTKView = Thread.isMainThread
            ? makeOffscreenView()
            : DispatchQueue.main.sync { makeOffscreenView() }

        consoleLock.lock()
        consoleBuffer = ""
        consoleLock.unlock()

        DispatchQueue.main.async {
            self.state = .booting
            self.lastError = nil
            self.consoleLog = "Booting Kernarium Linux 6.18 (\(memMB) MiB RAM, \(rootfsURL.lastPathComponent))…\n"
        }

        let ctxPtr = Unmanaged.passUnretained(self).toOpaque()
        api.pointee.set_console_output_callback?(kernariumConsoleTrampoline, ctxPtr)
        // Headless agent mode: hold GPU idle so no GPU memory competes with Qwen4.
        _ = api.pointee.set_gpu_hold?(1)
        let viewPtr = Unmanaged.passUnretained(metalView).toOpaque()
        appLog("kernarium: booting mem=\(memMB)MiB rootfs=\(rootfsURL.lastPathComponent)", source: "agent")

        vmQueue.async { [weak self] in
            guard let self, let api = self.api else { return }
            let rc: Int32 = rootfsURL.path.withCString { rootPtr in
                overlayURL.path.withCString { ovlPtr in
                    sessionRecURL.path.withCString { recPtr in
                        var req = pocket_kernarium_boot()
                        req.struct_size = UInt32(MemoryLayout<pocket_kernarium_boot>.size)
                        req.width = 640
                        req.height = 480
                        req.dots_per_inch = 160
                        req.guest_memory_mib = memMB
                        req.guest_processor_count = 2
                        req.auto_resize_guest = 0
                        req.rootfs_path = rootPtr
                        req.overlay_path = ovlPtr
                        req.session_record_path = recPtr
                        req.use_jit = UInt32(POCKET_KERNARIUM_ENGINE_GADGETS)
                        return api.pointee.run?(viewPtr, &req) ?? -1
                    }
                }
            }
            let sessionNote: String = {
                guard rc != 0,
                      let data = try? Data(contentsOf: sessionRecURL),
                      let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else {
                    return ""
                }
                return " (\(text.prefix(180)))"
            }()
            DispatchQueue.main.async {
                self.state = rc == 0 ? .stopped : .error
                if rc != 0 {
                    let msg = "Kernarium Linux exited with status \(rc)\(sessionNote)."
                    self.lastError = msg
                    appLog("kernarium: \(msg)", source: "agent")
                }
            }
        }

        // Wait briefly for initial guest console output before probing serial
        // readiness so early kernel init is not flooded with shell input.
        commandSerialQueue.async { [weak self] in
            guard let self else { return }
            let bootStart = Date()
            while Date().timeIntervalSince(bootStart) < 10 && self.state == .booting {
                self.consoleLock.lock()
                let hasOutput = !self.consoleBuffer.isEmpty
                self.consoleLock.unlock()
                if hasOutput { break }
                Thread.sleep(forTimeInterval: 0.25)
            }
            let deadline = Date().addingTimeInterval(35)
            while Date() < deadline && self.state == .booting {
                let probe = self.runRawSerialCommand("echo __KERNARIUM_OK__ && mkdir -p /workspace", timeoutSeconds: 4)
                if probe.output.contains("__KERNARIUM_OK__") {
                    _ = self.api?.pointee.set_page_cache_trimming?(1)
                    DispatchQueue.main.async {
                        self.state = .running
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 1.0)
            }
            if self.state == .booting {
                DispatchQueue.main.async {
                    self.state = .running
                }
            }
        }
    }

    func quiesceForBackground() {
        guard let api, state == .running else { return }
        commandSerialQueue.async {
            var settle = pocket_kernarium_settle(
                struct_size: UInt32(MemoryLayout<pocket_kernarium_settle>.size),
                reserved: 0,
                guest_storage: 0,
                guest_suspension: 0
            )
            _ = api.pointee.quiesce_resident?(&settle)
            DispatchQueue.main.async {
                self.state = .quiesced
            }
        }
    }

    func resumeFromBackground() {
        guard let api, state == .quiesced else { return }
        commandSerialQueue.async {
            api.pointee.resume?()
            DispatchQueue.main.async {
                self.state = .running
            }
        }
    }

    func stop() {
        guard let api else { return }
        sendRawInput("poweroff\n")
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.state != .stopped else { return }
            api.pointee.request_stop?()
        }
    }

    // MARK: - Serial Command Execution

    func sendRawInput(_ text: String) {
        guard let api, let data = text.data(using: .utf8) else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = api.pointee.send_console_input?(base, data.count)
        }
    }

    /// Executes a shell command inside the running Kernarium Linux 6.18 guest
    /// with deterministic sentinel framing to capture stdout/stderr and exit code.
    func executeCommand(_ command: String, timeoutSeconds: TimeInterval = 30) -> CommandResult {
        let body: () -> CommandResult = {
            if self.state == .quiesced {
                self.api?.pointee.resume?()
                DispatchQueue.main.async { self.state = .running }
            }
            guard self.state == .running, self.api != nil else {
                return CommandResult(
                    exitCode: 127,
                    output: "Kernarium Linux VM is not running.",
                    timedOut: false,
                    backend: "kernarium-linux-6.18"
                )
            }
            return self.runRawSerialCommand(command, timeoutSeconds: timeoutSeconds)
        }
        if DispatchQueue.getSpecific(key: commandQueueKey) == true {
            return body()
        }
        return commandSerialQueue.sync(execute: body)
    }

    private func runRawSerialCommand(_ command: String, timeoutSeconds: TimeInterval) -> CommandResult {
        let token = String(UUID().uuidString.prefix(8))
        let startMarker = "__PMOE_B_\(token)__"
        let endPrefix = "__PMOE_E_\(token)_"

        consoleLock.lock()
        let startIndex = consoleBuffer.count
        consoleLock.unlock()

        // Base64-encode the user command so quoting, newlines, and pipes never
        // corrupt the serial line or sentinel markers.
        let b64 = Data(command.utf8).base64EncodedString()
        let wrapped = "printf '\\n\(startMarker)\\n'; ( echo '\(b64)' | base64 -d | sh ) 2>&1; printf '\\n\(endPrefix)%d__\\n' $?\n"
        sendRawInput(wrapped)

        let deadline = Date().addingTimeInterval(max(1, timeoutSeconds))
        while Date() < deadline {
            consoleLock.lock()
            let slice = consoleBuffer.count > startIndex
                ? String(consoleBuffer.dropFirst(startIndex))
                : ""
            consoleLock.unlock()

            if let bRange = slice.range(of: startMarker),
               let eRange = slice.range(of: endPrefix, range: bRange.upperBound..<slice.endIndex),
               let tailEnd = slice.range(of: "__", range: eRange.upperBound..<slice.endIndex) {
                let rawBody = String(slice[bRange.upperBound..<eRange.lowerBound])
                let codeStr = String(slice[eRange.upperBound..<tailEnd.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let code = Int(codeStr) ?? 0
                let cleaned = Self.stripANSI(rawBody)
                    .trimmingCharacters(in: CharacterSet.newlines)
                return CommandResult(
                    exitCode: code,
                    output: cleaned,
                    timedOut: false,
                    backend: "kernarium-linux-6.18"
                )
            }

            let sem = DispatchSemaphore(value: 0)
            consoleLock.lock()
            consoleWaiters.append(sem)
            consoleLock.unlock()
            let waitSec = min(0.25, max(0.02, deadline.timeIntervalSinceNow))
            _ = sem.wait(timeout: .now() + waitSec)
        }

        // Interrupt hung guest command with Ctrl-C.
        sendRawInput("\u{03}\n")
        consoleLock.lock()
        let partial = consoleBuffer.count > startIndex
            ? Self.stripANSI(String(consoleBuffer.dropFirst(startIndex)))
            : ""
        consoleLock.unlock()
        return CommandResult(
            exitCode: 124,
            output: partial + "\n[command timed out after \(Int(timeoutSeconds))s]",
            timedOut: true,
            backend: "kernarium-linux-6.18"
        )
    }

    /// Mirrors a host workspace file into `/workspace/<relPath>` inside Linux.
    func syncFileToGuest(workspaceURL: URL, relativePath: String) -> Bool {
        let hostURL = workspaceURL.appendingPathComponent(relativePath)
        guard let data = try? Data(contentsOf: hostURL), data.count <= 2 * 1024 * 1024 else { return false }
        let b64 = data.base64EncodedString()
        let safeRel = relativePath.replacingOccurrences(of: "'", with: "'\\''")
        let cmd = "mkdir -p \"$(dirname '/workspace/\(safeRel)')\" && printf '%s' '\(b64)' | base64 -d > '/workspace/\(safeRel)'"
        return executeCommand(cmd, timeoutSeconds: 10).exitCode == 0
    }

    /// Reads `/workspace/<relPath>` back out of the Linux guest into host workspace.
    func syncFileFromGuest(workspaceURL: URL, relativePath: String) -> Bool {
        let safeRel = relativePath.replacingOccurrences(of: "'", with: "'\\''")
        let res = executeCommand("base64 '/workspace/\(safeRel)' | tr -d '\\r\\n'", timeoutSeconds: 10)
        guard res.exitCode == 0, let data = Data(base64Encoded: res.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        let hostURL = workspaceURL.appendingPathComponent(relativePath)
        try? FileManager.default.createDirectory(at: hostURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: hostURL)) != nil
    }

    // MARK: - Console Callback Handling

    fileprivate func receiveConsoleBytes(_ ptr: UnsafeRawPointer, length: Int) {
        guard length > 0 else { return }
        let data = Data(bytes: ptr, count: length)
        let chunk = String(decoding: data, as: UTF8.self)

        consoleLock.lock()
        consoleBuffer.append(chunk)
        if consoleBuffer.count > 256 * 1024 {
            consoleBuffer.removeFirst(consoleBuffer.count - 192 * 1024)
        }
        let waiters = consoleWaiters
        consoleWaiters.removeAll()
        consoleLock.unlock()

        for sem in waiters {
            sem.signal()
        }

        let cleaned = Self.stripANSI(chunk)
        DispatchQueue.main.async {
            self.consoleLog.append(cleaned)
            if self.consoleLog.count > 24_000 {
                self.consoleLog.removeFirst(self.consoleLog.count - 16_000)
            }
        }
    }

    private static func stripANSI(_ s: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]") else {
            return s.replacingOccurrences(of: "\r", with: "")
        }
        let ns = s as NSString
        let clean = regex.stringByReplacingMatches(
            in: s,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
        return clean.replacingOccurrences(of: "\r", with: "")
    }
}

private func kernariumConsoleTrampoline(
    context: UnsafeMutableRawPointer?,
    buffer: UnsafeRawPointer?,
    length: Int
) {
    guard let context, let buffer, length > 0 else { return }
    let engine = Unmanaged<KernariumLinuxEngine>.fromOpaque(context).takeUnretainedValue()
    engine.receiveConsoleBytes(buffer, length: length)
}
