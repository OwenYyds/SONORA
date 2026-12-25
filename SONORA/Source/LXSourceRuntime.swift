import Foundation
import JavaScriptCore
import CryptoKit
import Security
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// 音源脚本主动上报的更新提示（LX `lx.send('updateAlert', ...)`）。
struct LXSourceUpdateAlert {
    let log: String
    let updateUrl: String?
}

/// 运行 LX 自定义音源（User API v2）的 JavaScriptCore 宿主。
/// 只暴露官方 preload 需要的网络、加密、定时器桥；不向脚本暴露文件/进程能力。
final class LXSourceRuntime: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.owen.lxmusic.source", qos: .userInitiated)
    /// 超时/探活独立于 JS 队列：即使脚本同步死循环阻塞 JS 队列，watchdog 仍能触发
    private let watchdogQueue = DispatchQueue(label: "com.owen.lxmusic.source.watchdog", qos: .userInitiated)
    private let stored: StoredSource
    private let scriptText: String
    private let setupKey = "lx-" + UUID().uuidString
    private let session: URLSession
    private let onUpdateAlert: ((LXSourceUpdateAlert) -> Void)?

    private var context: JSContext?
    private var initInfo: LXSourceInfo?

    /// 以下状态由 JS 队列与 watchdog 队列共同访问，统一用 stateLock 保护
    private let stateLock = NSLock()
    private var isDead = false
    private var loadContinuation: CheckedContinuation<LXSourceInfo, Error>?
    private var loadTimeout: DispatchWorkItem?
    private var pendingRequests: [String: CheckedContinuation<String, Error>] = [:]
    private var pendingPayloadRequests: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var requestTimeouts: [String: DispatchWorkItem] = [:]
    private var urlTasks: [String: URLSessionDataTask] = [:]
    /// 探活代次：超时后向 JS 队列投递一个空任务，若迟迟不执行说明 JS 队列被同步代码卡死
    private var probeGeneration = 0
    private var probeCompletedGeneration = 0

    init(
        stored: StoredSource,
        scriptText: String,
        onUpdateAlert: ((LXSourceUpdateAlert) -> Void)? = nil
    ) {
        self.stored = stored
        self.scriptText = scriptText
        self.onUpdateAlert = onUpdateAlert
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    deinit {
        loadTimeout?.cancel()
        stateLock.lock()
        let load = loadContinuation
        loadContinuation = nil
        let requests = pendingRequests
        let payloads = pendingPayloadRequests
        let timeouts = requestTimeouts
        let tasks = urlTasks
        pendingRequests.removeAll()
        pendingPayloadRequests.removeAll()
        requestTimeouts.removeAll()
        urlTasks.removeAll()
        stateLock.unlock()
        load?.resume(throwing: AppError.message("音源已释放"))
        requests.values.forEach { $0.resume(throwing: AppError.message("音源已释放")) }
        payloads.values.forEach { $0.resume(throwing: AppError.message("音源已释放")) }
        timeouts.values.forEach { $0.cancel() }
        tasks.values.forEach { $0.cancel() }
        session.invalidateAndCancel()
    }

    /// 供 SourceManager 判断运行时是否仍可用（脚本阻塞被隔离后应重新加载音源）
    var isUsable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !isDead
    }

    // MARK: - Public

    func load() async throws -> LXSourceInfo {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: AppError.message("音源已释放"))
                    return
                }
                // 已初始化完成：直接返回缓存结果，不占用 loadContinuation（否则后续 load 会误报“正在加载中”，deinit 还会二次 resume）
                if let info = self.initInfo {
                    continuation.resume(returning: info)
                    return
                }
                self.stateLock.lock()
                let dead = self.isDead
                let busy = self.loadContinuation != nil
                if !dead && !busy {
                    self.loadContinuation = continuation
                }
                self.stateLock.unlock()
                if dead {
                    continuation.resume(throwing: AppError.message("音源无响应，请重新加载音源"))
                    return
                }
                if busy {
                    continuation.resume(throwing: AppError.message("音源正在加载中"))
                    return
                }
                // 先布防超时再执行脚本：脚本顶层同步死循环也能被独立 watchdog 打断等待
                self.armLoadTimeout(seconds: 20)
                self.setupContext()
            }
        }
    }

    private func armLoadTimeout(seconds: Double) {
        let timeout = DispatchWorkItem { [weak self] in
            self?.failLoad("音源初始化超时（20 秒）", markDead: true)
        }
        stateLock.lock()
        loadTimeout?.cancel()
        loadTimeout = timeout
        stateLock.unlock()
        watchdogQueue.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    /// 在 JS 队列上布防请求超时；实际计时由独立 watchdog 队列执行
    private func scheduleRequestTimeout(requestKey: String, seconds: Double, isPayload: Bool) {
        let timeout = DispatchWorkItem { [weak self] in
            self?.timeoutRequest(requestKey, isPayload: isPayload)
        }
        stateLock.lock()
        requestTimeouts[requestKey] = timeout
        stateLock.unlock()
        watchdogQueue.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    func musicURL(source: String, musicInfo: [String: Any], quality: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: AppError.message("音源已释放"))
                    return
                }
                guard self.isUsable else {
                    continuation.resume(throwing: AppError.message("音源无响应，请重新加载音源"))
                    return
                }
                guard self.initInfo != nil, self.context != nil else {
                    continuation.resume(throwing: AppError.message("音源尚未加载完成"))
                    return
                }
                guard JSONSerialization.isValidJSONObject(musicInfo) else {
                    continuation.resume(throwing: AppError.message("歌曲信息无法序列化"))
                    return
                }
                let requestKey = UUID().uuidString
                self.stateLock.lock()
                self.pendingRequests[requestKey] = continuation
                self.stateLock.unlock()
                self.scheduleRequestTimeout(requestKey: requestKey, seconds: 30, isPayload: false)
                let data: [String: Any] = [
                    "requestKey": requestKey,
                    "data": [
                        "source": source,
                        "action": "musicUrl",
                        "info": [
                            "type": quality,
                            "musicInfo": musicInfo,
                        ],
                    ],
                ]
                self.callJS(action: "request", object: data)
            }
        }
    }

    /// 请求歌词。返回音源 lyric action 的 data 对象（lyric / tlyric / rlyric / lxlyric）。
    func lyric(source: String, musicInfo: [String: Any]) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: AppError.message("音源已释放"))
                    return
                }
                guard self.isUsable else {
                    continuation.resume(throwing: AppError.message("音源无响应，请重新加载音源"))
                    return
                }
                guard self.initInfo != nil, self.context != nil else {
                    continuation.resume(throwing: AppError.message("音源尚未加载完成"))
                    return
                }
                guard JSONSerialization.isValidJSONObject(musicInfo) else {
                    continuation.resume(throwing: AppError.message("歌曲信息无法序列化"))
                    return
                }
                let requestKey = UUID().uuidString
                self.stateLock.lock()
                self.pendingPayloadRequests[requestKey] = continuation
                self.stateLock.unlock()
                self.scheduleRequestTimeout(requestKey: requestKey, seconds: 20, isPayload: true)
                let data: [String: Any] = [
                    "requestKey": requestKey,
                    "data": [
                        "source": source,
                        "action": "lyric",
                        "info": [
                            "musicInfo": musicInfo,
                        ],
                    ],
                ]
                self.callJS(action: "request", object: data)
            }
        }
    }

    /// 请求超时：立即让调用方失败；同时向 JS 队列投递探活任务，
    /// 若 1.5 秒内未执行说明脚本同步阻塞了 JS 队列，则隔离整个运行时。
    private func timeoutRequest(_ requestKey: String, isPayload: Bool) {
        stateLock.lock()
        let timeout = requestTimeouts.removeValue(forKey: requestKey)
        // 超时后不再等待响应，顺手取消仍在跑的下载任务，避免后台继续占用连接与内存
        let task = urlTasks.removeValue(forKey: requestKey)
        let payloadContinuation: CheckedContinuation<[String: Any], Error>? = isPayload
            ? pendingPayloadRequests.removeValue(forKey: requestKey)
            : nil
        let urlContinuation: CheckedContinuation<String, Error>? = isPayload
            ? nil
            : pendingRequests.removeValue(forKey: requestKey)
        probeGeneration += 1
        let generation = probeGeneration
        stateLock.unlock()
        timeout?.cancel()
        task?.cancel()
        payloadContinuation?.resume(throwing: AppError.message("歌词请求超时"))
        urlContinuation?.resume(throwing: AppError.message("音源请求超时"))

        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            if generation > self.probeCompletedGeneration {
                self.probeCompletedGeneration = generation
            }
            self.stateLock.unlock()
        }
        watchdogQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let blocked = self.probeCompletedGeneration < generation && !self.isDead
            self.stateLock.unlock()
            if blocked {
                self.quarantine()
            }
        }
    }

    /// 脚本同步阻塞导致 JS 队列不可用：废弃当前运行时，让所有等待方立即失败
    private func quarantine() {
        stateLock.lock()
        if isDead {
            stateLock.unlock()
            return
        }
        isDead = true
        let requests = pendingRequests
        let payloads = pendingPayloadRequests
        let timeouts = requestTimeouts
        let tasks = urlTasks
        pendingRequests.removeAll()
        pendingPayloadRequests.removeAll()
        requestTimeouts.removeAll()
        urlTasks.removeAll()
        stateLock.unlock()
        timeouts.values.forEach { $0.cancel() }
        tasks.values.forEach { $0.cancel() }
        requests.values.forEach { $0.resume(throwing: AppError.message("音源无响应，请重新加载音源")) }
        payloads.values.forEach { $0.resume(throwing: AppError.message("音源无响应，请重新加载音源")) }
    }

    // MARK: - Setup

    private func setupContext() {
        guard let ctx = JSContext() else {
            failLoad("无法创建 JavaScriptCore 环境")
            return
        }
        context = ctx
        ctx.exceptionHandler = { [weak self] _, exception in
            let message = exception?.toString() ?? "未知脚本异常"
            self?.failLoad(message)
        }
        injectNativeFunctions(into: ctx)
        ctx.evaluateScript(Self.preloadScript)
        if let exception = ctx.exception {
            failLoad(exception.toString() ?? "音源 preload 加载失败")
            return
        }
        let metadata = Self.parseMetadata(scriptText, fallback: stored.name)
        let setup = "lx_setup(\(jsLiteral(setupKey)), \(jsLiteral(stored.fileName)), \(jsLiteral(metadata.name)), \(jsLiteral(metadata.descriptionText)), \(jsLiteral(metadata.version)), \(jsLiteral(metadata.author)), \(jsLiteral(metadata.homepage)), \(jsLiteral(scriptText)))"
        ctx.evaluateScript(setup)
        if let exception = ctx.exception {
            failLoad(exception.toString() ?? "音源初始化失败")
            return
        }
        ctx.evaluateScript(scriptText)
        if let exception = ctx.exception {
            failLoad(exception.toString() ?? "音源脚本执行失败")
            return
        }
    }

    private func failLoad(_ message: String, markDead: Bool = false) {
        stateLock.lock()
        let timeout = loadTimeout
        loadTimeout = nil
        let continuation = loadContinuation
        loadContinuation = nil
        if markDead { isDead = true }
        var requests: [String: CheckedContinuation<String, Error>] = [:]
        var payloads: [String: CheckedContinuation<[String: Any], Error>] = [:]
        var timeouts: [String: DispatchWorkItem] = [:]
        var tasks: [String: URLSessionDataTask] = [:]
        if markDead {
            requests = pendingRequests
            payloads = pendingPayloadRequests
            timeouts = requestTimeouts
            tasks = urlTasks
            pendingRequests.removeAll()
            pendingPayloadRequests.removeAll()
            requestTimeouts.removeAll()
            urlTasks.removeAll()
        }
        stateLock.unlock()
        timeout?.cancel()
        continuation?.resume(throwing: AppError.message(message))
        if markDead {
            timeouts.values.forEach { $0.cancel() }
            tasks.values.forEach { $0.cancel() }
            requests.values.forEach { $0.resume(throwing: AppError.message("音源无响应，请重新加载音源")) }
            payloads.values.forEach { $0.resume(throwing: AppError.message("音源无响应，请重新加载音源")) }
        }
    }

    // MARK: - Native bridge

    private func injectNativeFunctions(into ctx: JSContext) {
        let call: @convention(block) (String, String, String?) -> Void = { [weak self] key, action, data in
            self?.handleNativeCall(key: key, action: action, dataJSON: data)
        }
        ctx.setObject(call, forKeyedSubscript: "__lx_native_call__" as NSString)

        let setTimer: @convention(block) (Int, Int) -> Void = { [weak self] identifier, milliseconds in
            guard let self else { return }
            let delay = max(0, milliseconds)
            self.queue.asyncAfter(deadline: .now() + Double(delay) / 1000) { [weak self] in
                self?.callJS(action: "__set_timeout__", rawJSON: "\(identifier)")
            }
        }
        ctx.setObject(setTimer, forKeyedSubscript: "__lx_native_call__set_timeout" as NSString)

        let str2b64: @convention(block) (String) -> String = { value in
            Data(value.utf8).base64EncodedString()
        }
        ctx.setObject(str2b64, forKeyedSubscript: "__lx_native_call__utils_str2b64" as NSString)

        let b642buf: @convention(block) (String) -> String = { value in
            guard let data = Data(base64Encoded: value) else { return "[]" }
            let bytes = data.map { Int8(bitPattern: $0) }
            let numbers = bytes.map { Int($0) }
            guard let json = try? JSONSerialization.data(withJSONObject: numbers) else { return "[]" }
            return String(data: json, encoding: .utf8) ?? "[]"
        }
        ctx.setObject(b642buf, forKeyedSubscript: "__lx_native_call__utils_b642buf" as NSString)

        let md5: @convention(block) (String) -> String = { value in
            let decoded = value.removingPercentEncoding ?? value
            let digest = Insecure.MD5.hash(data: Data(decoded.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        ctx.setObject(md5, forKeyedSubscript: "__lx_native_call__utils_str2md5" as NSString)

        let aes: @convention(block) (String, String, String, String) -> String = { dataB64, keyB64, ivB64, mode in
            Self.aesEncrypt(dataB64: dataB64, keyB64: keyB64, ivB64: ivB64, mode: mode)
        }
        ctx.setObject(aes, forKeyedSubscript: "__lx_native_call__utils_aes_encrypt" as NSString)

        let rsa: @convention(block) (String, String, String) -> String = { dataB64, keyB64, padding in
            Self.rsaEncrypt(dataB64: dataB64, keyB64: keyB64, padding: padding)
        }
        ctx.setObject(rsa, forKeyedSubscript: "__lx_native_call__utils_rsa_encrypt" as NSString)
    }

    private func handleNativeCall(key: String, action: String, dataJSON: String?) {
        guard key == setupKey else { return }
        let data = jsonObject(dataJSON)
        switch action {
        case "init":
            handleInit(data)
        case "request":
            guard let data = data as? [String: Any] else { return }
            performRequest(data)
        case "response":
            guard let data = data as? [String: Any] else { return }
            handleScriptResponse(data)
        case "cancelRequest":
            if let data = data as? [String: Any], let requestKey = data["requestKey"] as? String {
                stateLock.lock()
                let task = urlTasks.removeValue(forKey: requestKey)
                let timeout = requestTimeouts.removeValue(forKey: requestKey)
                stateLock.unlock()
                timeout?.cancel()
                task?.cancel()
            }
        case "showUpdateAlert":
            guard let data = data as? [String: Any] else { return }
            let log = (data["log"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !log.isEmpty else { return }
            let rawURL = (data["updateUrl"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let updateURL = rawURL.isEmpty ? nil : rawURL
            onUpdateAlert?(LXSourceUpdateAlert(log: log, updateUrl: updateURL))
        default:
            break
        }
    }

    private func handleInit(_ data: Any?) {
        guard let data = data as? [String: Any] else {
            failLoad("音源初始化返回格式错误")
            return
        }
        let status = (data["status"] as? Bool) ?? false
        guard status, let info = data["info"] as? [String: Any] else {
            let message = (data["errorMessage"] as? String) ?? "音源初始化失败"
            failLoad(message)
            return
        }
        var sources: [String: LXSourceCapability] = [:]
        if let rawSources = info["sources"] as? [String: Any] {
            for (key, value) in rawSources {
                guard let item = value as? [String: Any] else { continue }
                let actions = item["actions"] as? [String] ?? []
                let qualities = item["qualitys"] as? [String] ?? []
                sources[key] = LXSourceCapability(actions: actions, qualities: qualities)
            }
        }
        let result = LXSourceInfo(
            name: stored.name,
            version: stored.version,
            author: stored.author,
            sources: sources
        )
        initInfo = result
        stateLock.lock()
        let timeout = loadTimeout
        loadTimeout = nil
        let continuation = loadContinuation
        loadContinuation = nil
        stateLock.unlock()
        timeout?.cancel()
        continuation?.resume(returning: result)
    }

    private func handleScriptResponse(_ data: [String: Any]) {
        guard let requestKey = data["requestKey"] as? String else { return }
        stateLock.lock()
        let timeout = requestTimeouts.removeValue(forKey: requestKey)
        let payloadContinuation = pendingPayloadRequests.removeValue(forKey: requestKey)
        let urlContinuation = payloadContinuation == nil ? pendingRequests.removeValue(forKey: requestKey) : nil
        stateLock.unlock()
        timeout?.cancel()

        if let payloadContinuation {
            let status = (data["status"] as? Bool) ?? false
            guard status else {
                let message = (data["errorMessage"] as? String) ?? "音源返回失败"
                payloadContinuation.resume(throwing: AppError.message(message))
                return
            }
            guard let result = data["result"] as? [String: Any],
                  let payload = result["data"] as? [String: Any] else {
                payloadContinuation.resume(throwing: AppError.message("音源没有返回歌词"))
                return
            }
            payloadContinuation.resume(returning: payload)
            return
        }

        guard let continuation = urlContinuation else { return }
        let status = (data["status"] as? Bool) ?? false
        guard status else {
            let message = (data["errorMessage"] as? String) ?? "音源返回失败"
            continuation.resume(throwing: AppError.message(message))
            return
        }
        guard let result = data["result"] as? [String: Any],
              let payload = result["data"] as? [String: Any],
              let url = payload["url"] as? String,
              !url.isEmpty else {
            continuation.resume(throwing: AppError.message("音源没有返回播放地址"))
            return
        }
        continuation.resume(returning: url)
    }

    // MARK: - Network

    private func performRequest(_ data: [String: Any]) {
        guard let requestKey = data["requestKey"] as? String else { return }
        guard let urlString = data["url"] as? String,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            finishRequest(requestKey, error: "请求地址无效", response: nil)
            return
        }
        let options = data["options"] as? [String: Any] ?? [:]
        var request = URLRequest(url: url)
        request.httpMethod = (options["method"] as? String ?? "GET").uppercased()
        if let headers = options["headers"] as? [String: Any] {
            for (key, value) in headers {
                request.setValue(stringValue(value), forHTTPHeaderField: key)
            }
        }
        if let body = options["body"] {
            if let dictionary = body as? [String: Any] {
                request.httpBody = try? JSONSerialization.data(withJSONObject: dictionary)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            } else if let array = body as? [Any] {
                request.httpBody = try? JSONSerialization.data(withJSONObject: array)
            } else if let text = body as? String {
                request.httpBody = text.data(using: .utf8)
            }
        } else if let form = options["form"] as? [String: Any] {
            var components = URLComponents()
            components.queryItems = form.map { URLQueryItem(name: $0.key, value: stringValue($0.value)) }
            request.httpBody = components.percentEncodedQuery?.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        if let timeout = options["timeout"] as? NSNumber {
            request.timeoutInterval = min(max(timeout.doubleValue, 1), 60)
        }
        let task = session.dataTask(with: request) { [weak self] body, response, error in
            guard let self else { return }
            self.queue.async {
                self.stateLock.lock()
                self.urlTasks.removeValue(forKey: requestKey)
                self.stateLock.unlock()
                if let error {
                    self.finishRequest(requestKey, error: error.localizedDescription, response: nil)
                    return
                }
                let http = response as? HTTPURLResponse
                let headers = (http?.allHeaderFields as? [String: Any] ?? [:]).reduce(into: [String: String]()) { result, pair in
                    result[String(describing: pair.key)] = stringValue(pair.value)
                }
                let text = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let parsedBody: Any = self.jsonObject(text) ?? text
                let responseObject: [String: Any] = [
                    "statusCode": http?.statusCode ?? 0,
                    "statusMessage": http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? "",
                    "headers": headers,
                    "body": parsedBody,
                    "url": request.url?.absoluteString ?? urlString,
                    "ok": (200...299).contains(http?.statusCode ?? 0),
                ]
                self.callJS(action: "response", object: [
                    "requestKey": requestKey,
                    "error": NSNull(),
                    "response": responseObject,
                ])
            }
        }
        stateLock.lock()
        urlTasks[requestKey] = task
        stateLock.unlock()
        task.resume()
    }

    private func finishRequest(_ requestKey: String, error: String?, response: Any?) {
        callJS(action: "response", object: [
            "requestKey": requestKey,
            "error": error ?? NSNull(),
            "response": response ?? NSNull(),
        ])
    }

    // MARK: - JS helpers

    private func callJS(action: String, object: Any) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        callJS(action: action, rawJSON: text)
    }

    private func callJS(action: String, rawJSON: String) {
        guard let context else { return }
        let expression = "__lx_native__(\(jsLiteral(setupKey)), \(jsLiteral(action)), \(jsLiteral(rawJSON)))"
        context.evaluateScript(expression)
    }

    private func jsLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return String(text.dropFirst().dropLast())
    }

    private func jsonObject(_ text: String?) -> Any? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: - Crypto

    private static func aesEncrypt(dataB64: String, keyB64: String, ivB64: String, mode: String) -> String {
        guard let data = Data(base64Encoded: dataB64), !data.isEmpty,
              let key = Data(base64Encoded: keyB64),
              key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES192 || key.count == kCCKeySizeAES256 else {
            return ""
        }
        let ecb = mode == "AES"
        let iv: Data
        if ecb {
            // 与 LX API 约定一致：'AES' 表示 AES-ECB + NoPadding，输入必须整块对齐
            guard data.count % kCCBlockSizeAES128 == 0 else { return "" }
            iv = Data()
        } else {
            // CBC 必须提供 16 字节 IV，否则 CCCrypt 行为未定义
            guard let decodedIV = Data(base64Encoded: ivB64), decodedIV.count == kCCBlockSizeAES128 else {
                return ""
            }
            iv = decodedIV
        }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCount = output.count
        var moved = 0
        let options = CCOptions(ecb ? kCCOptionECBMode : kCCOptionPKCS7Padding)
        let ivData = ecb ? Data() : iv
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                ivData.withUnsafeBytes { ivPtr in
                    output.withUnsafeMutableBytes { outputPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            options,
                            keyPtr.baseAddress,
                            key.count,
                            ecb ? nil : ivPtr.baseAddress,
                            dataPtr.baseAddress,
                            data.count,
                            outputPtr.baseAddress,
                            outputCount,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return "" }
        return output.prefix(moved).base64EncodedString()
    }

    private static func rsaEncrypt(dataB64: String, keyB64: String, padding: String) -> String {
        guard let data = Data(base64Encoded: dataB64),
              let keyData = Data(base64Encoded: keyB64) else { return "" }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: keyData.count * 8,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, &error) else { return "" }
        let algorithm: SecKeyAlgorithm = padding.contains("OAEP") ? .rsaEncryptionOAEPSHA1 : .rsaEncryptionRaw
        var input = data
        if algorithm == .rsaEncryptionRaw {
            let blockSize = SecKeyGetBlockSize(key)
            if input.count < blockSize {
                input = Data(repeating: 0, count: blockSize - input.count) + input
            }
        }
        guard let encrypted = SecKeyCreateEncryptedData(key, algorithm, input as CFData, &error) as Data? else { return "" }
        return encrypted.base64EncodedString()
    }

    // MARK: - Preload / metadata

    private static let preloadScript: String = {
        guard let url = Bundle.main.url(forResource: "LXUserAPI", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()

    private struct Metadata {
        var name: String
        var descriptionText: String
        var version: String
        var author: String
        var homepage: String
    }

    private static func parseMetadata(_ text: String, fallback: String) -> Metadata {
        func value(_ key: String) -> String? {
            let pattern = "@\(key)[ \\t]+([^\\n\\r*]+)"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  let resultRange = Range(match.range(at: 1), in: text) else { return nil }
            return text[resultRange].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return Metadata(
            name: value("name") ?? fallback,
            descriptionText: value("description") ?? "",
            version: value("version") ?? "",
            author: value("author") ?? "",
            homepage: value("homepage") ?? ""
        )
    }
}
