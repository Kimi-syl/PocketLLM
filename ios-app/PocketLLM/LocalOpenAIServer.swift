import Darwin
import Foundation
import Network

/// Embedded OpenAI-compatible HTTP/1.1 server built directly on Apple's
/// `Network.framework` (`NWListener`), exposing the active on-device model
/// (`llama.cpp` or standalone `PocketMoE`) and on-device `PhononTTSEngine`
/// to local apps or LAN clients.
///
/// Endpoints:
/// - `GET  /health`
/// - `GET  /v1/models`
/// - `POST /v1/chat/completions` (streaming SSE + non-streaming JSON)
/// - `POST /v1/audio/speech` (24 kHz PCM WAV via Phonon Core ML)
/// - `OPTIONS /*` (CORS preflight)
final class LocalOpenAIServer: ObservableObject {

    static let shared = LocalOpenAIServer()

    @Published private(set) var isRunning = false
    @Published private(set) var boundPort: UInt16 = 8080
    @Published private(set) var lanAddress: String = "127.0.0.1"
    @Published private(set) var activeRequests: Int = 0
    @Published private(set) var totalRequests: Int = 0
    @Published private(set) var lastError: String?

    private var listener: NWListener?
    private let networkQueue = DispatchQueue(label: "ai.pocketllm.openai.net", qos: .userInitiated)
    private let inferenceQueue = DispatchQueue(label: "ai.pocketllm.openai.infer", qos: .userInitiated)

    private init() {
        lanAddress = Self.detectLANIPv4() ?? "127.0.0.1"
    }

    var baseURLString: String {
        let host = AppSettings.shared.openAIServerAllowLAN ? lanAddress : "127.0.0.1"
        return "http://\(host):\(boundPort)/v1"
    }

    func start() {
        stop()
        let settings = AppSettings.shared
        let portNum = UInt16(clamping: max(1024, min(65535, settings.openAIServerPort)))
        guard let port = NWEndpoint.Port(rawValue: portNum) else {
            DispatchQueue.main.async { self.lastError = "Invalid port \(portNum)" }
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        do {
            let newListener: NWListener
            if settings.openAIServerAllowLAN {
                newListener = try NWListener(using: params, on: port)
            } else {
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
                newListener = try NWListener(using: params)
            }
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.boundPort = newListener.port?.rawValue ?? portNum
                        self.lanAddress = Self.detectLANIPv4() ?? "127.0.0.1"
                        self.isRunning = true
                        self.lastError = nil
                        if settings.openAIServerKeepAlive {
                            AgentBackgroundCoordinator.shared.beginServerKeepAlive(
                                port: Int(self.boundPort),
                                enableKeepAliveAudio: settings.keepAliveAudio
                            )
                        }
                        appLog("openai server listening at \(self.baseURLString)", source: "server")
                    case .failed(let err):
                        self.isRunning = false
                        self.lastError = err.localizedDescription
                        AgentBackgroundCoordinator.shared.endServerKeepAlive()
                        appLog("openai server failed: \(err.localizedDescription)", source: "server")
                    case .cancelled:
                        self.isRunning = false
                        AgentBackgroundCoordinator.shared.endServerKeepAlive()
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener = newListener
            newListener.start(queue: networkQueue)
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.lastError = error.localizedDescription
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            AgentBackgroundCoordinator.shared.endServerKeepAlive()
        }
    }

    // MARK: - Connection & HTTP/1.1 Parsing

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: networkQueue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let chunk { acc.append(chunk) }

            // Guard against unbounded request buffers (8 MB cap).
            if acc.count > 8 * 1024 * 1024 {
                self.sendJSON(on: connection, status: "413 Payload Too Large", object: ["error": ["message": "Request too large"]])
                return
            }

            if let parsed = Self.tryParseRequest(acc) {
                self.dispatchRequest(parsed, on: connection)
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: acc)
        }
    }

    private static func tryParseRequest(_ data: Data) -> HTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: sep) else { return nil }
        guard let headerText = String(data: data[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = range.upperBound
        guard data.count - bodyStart >= contentLength else { return nil }
        let body = data[bodyStart..<(bodyStart + contentLength)]
        return HTTPRequest(method: method, path: path, headers: headers, body: Data(body))
    }

    // MARK: - Routing

    private func dispatchRequest(_ req: HTTPRequest, on connection: NWConnection) {
        if req.method == "OPTIONS" {
            let resp = "HTTP/1.1 204 No Content\r\n" + Self.corsHeaders + "Content-Length: 0\r\nConnection: close\r\n\r\n"
            sendRaw(Data(resp.utf8), on: connection, closeAfter: true)
            return
        }

        // Optional Bearer API key check for /v1/* endpoints.
        let requiredKey = AppSettings.shared.openAIServerAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !requiredKey.isEmpty && req.path.hasPrefix("/v1/") {
            let auth = req.headers["authorization"] ?? ""
            guard auth == "Bearer \(requiredKey)" else {
                sendJSON(on: connection, status: "401 Unauthorized", object: [
                    "error": ["message": "Invalid or missing Bearer API key", "type": "authentication_error"]
                ])
                return
            }
        }

        DispatchQueue.main.async {
            self.totalRequests += 1
        }

        switch (req.method, req.path) {
        case ("GET", "/health"), ("GET", "/"):
            let local = LocalEngine.shared
            sendJSON(on: connection, status: "200 OK", object: [
                "status": "ok",
                "model_loaded": local.isReady,
                "model": local.loadedModelName
            ])

        case ("GET", "/v1/models"):
            handleModels(on: connection)

        case ("POST", "/v1/chat/completions"):
            handleChatCompletions(req, on: connection)

        case ("POST", "/v1/audio/speech"):
            handleAudioSpeech(req, on: connection)

        default:
            sendJSON(on: connection, status: "404 Not Found", object: [
                "error": ["message": "Route \(req.method) \(req.path) not found", "type": "invalid_request_error"]
            ])
        }
    }

    private func handleModels(on connection: NWConnection) {
        let now = Int(Date().timeIntervalSince1970)
        var data: [[String: Any]] = []
        let local = LocalEngine.shared
        if local.isReady {
            data.append([
                "id": local.loadedModelName,
                "object": "model",
                "created": now,
                "owned_by": "pocketllm-local"
            ])
        }
        Task { @MainActor in
            let tts = PhononTTSEngine.shared
            if tts.state == .ready {
                data.append([
                    "id": tts.selectedModelId,
                    "object": "model",
                    "created": now,
                    "owned_by": "phonon-tts"
                ])
            }
            self.sendJSON(on: connection, status: "200 OK", object: [
                "object": "list",
                "data": data
            ])
        }
    }

    private func handleChatCompletions(_ req: HTTPRequest, on connection: NWConnection) {
        guard let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            sendJSON(on: connection, status: "400 Bad Request", object: [
                "error": ["message": "Invalid JSON body", "type": "invalid_request_error"]
            ])
            return
        }
        guard let rawMessages = json["messages"] as? [[String: Any]], !rawMessages.isEmpty else {
            sendJSON(on: connection, status: "400 Bad Request", object: [
                "error": ["message": "Missing non-empty 'messages' array", "type": "invalid_request_error"]
            ])
            return
        }

        let pairs: [[String]] = rawMessages.compactMap { msg in
            guard let role = msg["role"] as? String else { return nil }
            let text: String
            if let s = msg["content"] as? String {
                text = s
            } else if let parts = msg["content"] as? [[String: Any]] {
                text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            } else {
                text = ""
            }
            return [role, text]
        }

        let settings = AppSettings.shared
        let stream = (json["stream"] as? Bool) ?? false
        let requestedMax = (json["max_tokens"] as? Int)
            ?? (json["max_completion_tokens"] as? Int)
            ?? settings.effectiveMaxTokens
        // 0 = unlimited (generate until EOS or full remaining context).
        let maxTokens = requestedMax <= 0 ? 0 : min(settings.contextSize, requestedMax)
        let temperature = Float((json["temperature"] as? Double) ?? settings.temperature)
        let topP = Float((json["top_p"] as? Double) ?? settings.topP)
        let topK = Int32((json["top_k"] as? Int) ?? settings.topK)
        let requestedModel = (json["model"] as? String) ?? LocalEngine.shared.loadedModelName

        inferenceQueue.async { [weak self] in
            guard let self else { return }
            let local = LocalEngine.shared
            guard local.isReady else {
                self.sendJSON(on: connection, status: "503 Service Unavailable", object: [
                    "error": ["message": "No local model is loaded in PocketLLM. Load a model in Chat or Models first.", "type": "service_unavailable"]
                ])
                return
            }

            DispatchQueue.main.async { self.activeRequests += 1 }
            defer { DispatchQueue.main.async { self.activeRequests = max(0, self.activeRequests - 1) } }

            let modelId = local.loadedModelName.isEmpty ? requestedModel : local.loadedModelName
            let prompt = local.applyTemplate(pairs: pairs) ?? Self.fallbackChatML(pairs: pairs)
            let completionId = "chatcmpl-\(UUID().uuidString.prefix(12))"
            let created = Int(Date().timeIntervalSince1970)

            if stream {
                let header = "HTTP/1.1 200 OK\r\n"
                    + Self.corsHeaders
                    + "Content-Type: text/event-stream; charset=utf-8\r\n"
                    + "Cache-Control: no-cache\r\n"
                    + "Connection: close\r\n\r\n"
                self.sendRaw(Data(header.utf8), on: connection, closeAfter: false)

                let roleChunk: [String: Any] = [
                    "id": completionId,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": modelId,
                    "choices": [[
                        "index": 0,
                        "delta": ["role": "assistant"],
                        "finish_reason": NSNull()
                    ]]
                ]
                self.sendSSE(roleChunk, on: connection)

                let result = local.generateAgentTurnSync(
                    prompt: prompt,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    topP: topP,
                    topK: topK
                ) { piece in
                    guard !piece.isEmpty else { return }
                    let deltaChunk: [String: Any] = [
                        "id": completionId,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": modelId,
                        "choices": [[
                            "index": 0,
                            "delta": ["content": piece],
                            "finish_reason": NSNull()
                        ]]
                    ]
                    self.sendSSE(deltaChunk, on: connection)
                }

                let hitLimit = maxTokens > 0 && result.generatedTokens >= maxTokens
                let finishReason = (result.overflow || hitLimit) ? "length" : "stop"
                let doneChunk: [String: Any] = [
                    "id": completionId,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": modelId,
                    "choices": [[
                        "index": 0,
                        "delta": [String: Any](),
                        "finish_reason": finishReason
                    ]],
                    "usage": [
                        "prompt_tokens": result.promptTokens,
                        "completion_tokens": result.generatedTokens,
                        "total_tokens": result.promptTokens + result.generatedTokens,
                        "prompt_tokens_details": ["cached_tokens": result.cachedTokens]
                    ]
                ]
                self.sendSSE(doneChunk, on: connection)
                self.sendRaw(Data("data: [DONE]\n\n".utf8), on: connection, closeAfter: true)
            } else {
                let result = local.generateAgentTurnSync(
                    prompt: prompt,
                    maxTokens: maxTokens,
                    temperature: temperature,
                    topP: topP,
                    topK: topK
                )
                if !result.ok, let err = result.error {
                    let status = result.overflow ? "400 Bad Request" : "500 Internal Server Error"
                    self.sendJSON(on: connection, status: status, object: [
                        "error": ["message": err, "type": "server_error"]
                    ])
                    return
                }
                let hitLimit = maxTokens > 0 && result.generatedTokens >= maxTokens
                let finishReason = (result.overflow || hitLimit) ? "length" : "stop"
                self.sendJSON(on: connection, status: "200 OK", object: [
                    "id": completionId,
                    "object": "chat.completion",
                    "created": created,
                    "model": modelId,
                    "choices": [[
                        "index": 0,
                        "message": ["role": "assistant", "content": result.text],
                        "finish_reason": finishReason
                    ]],
                    "usage": [
                        "prompt_tokens": result.promptTokens,
                        "completion_tokens": result.generatedTokens,
                        "total_tokens": result.promptTokens + result.generatedTokens,
                        "prompt_tokens_details": ["cached_tokens": result.cachedTokens]
                    ]
                ])
            }
        }
    }

    private func handleAudioSpeech(_ req: HTTPRequest, on connection: NWConnection) {
        guard let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
              let input = json["input"] as? String,
              !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendJSON(on: connection, status: "400 Bad Request", object: [
                "error": ["message": "Missing non-empty 'input' text", "type": "invalid_request_error"]
            ])
            return
        }
        let voice = json["voice"] as? String
        Task {
            do {
                let wav = try await PhononTTSEngine.shared.synthesizeWAV(input, voice: voice)
                let header = "HTTP/1.1 200 OK\r\n"
                    + Self.corsHeaders
                    + "Content-Type: audio/wav\r\n"
                    + "Content-Length: \(wav.count)\r\n"
                    + "Connection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(wav)
                self.sendRaw(payload, on: connection, closeAfter: true)
            } catch {
                self.sendJSON(on: connection, status: "503 Service Unavailable", object: [
                    "error": ["message": error.localizedDescription, "type": "tts_unavailable"]
                ])
            }
        }
    }

    // MARK: - Helpers

    private static let corsHeaders =
        "Access-Control-Allow-Origin: *\r\n"
        + "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        + "Access-Control-Allow-Headers: Authorization, Content-Type\r\n"

    private static func fallbackChatML(pairs: [[String]]) -> String {
        var out = ""
        for pair in pairs where pair.count == 2 {
            out += "<|im_start|>\(pair[0])\n\(pair[1])<|im_end|>\n"
        }
        return out + "<|im_start|>assistant\n"
    }

    private func sendSSE(_ object: [String: Any], on connection: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let line = String(data: data, encoding: .utf8) else { return }
        sendRaw(Data("data: \(line)\n\n".utf8), on: connection, closeAfter: false)
    }

    private func sendJSON(on connection: NWConnection, status: String, object: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status)\r\n"
            + Self.corsHeaders
            + "Content-Type: application/json; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        sendRaw(payload, on: connection, closeAfter: true)
    }

    private func sendRaw(_ data: Data, on connection: NWConnection, closeAfter: Bool) {
        connection.send(content: data, completion: .contentProcessed { _ in
            if closeAfter {
                connection.cancel()
            }
        })
    }

    /// Reads the active Wi-Fi/Ethernet IPv4 address (`en0`, `en1`, `en2`) for LAN URL display.
    static func detectLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: ptr.pointee.ifa_name)
            if name == "en0" { return ip }
            if fallback == nil { fallback = ip }
        }
        return fallback
    }
}
