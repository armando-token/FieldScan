import Foundation
import Security

/// Dedicated Native HTTPS Client & Job Coordinator for FieldScan Cloud (`Section 3.1` & `Section 3.4`).
///
/// Completely isolated from `WKWebView` origins and local Modbus sockets:
/// - `syncEnabled` defaults to `false` on launch (`0` unsolicited WAN requests, `M4-BASE-01`).
/// - Enforces HTTPS (allowing loopback HTTP strictly when `allowLoopbackHTTPForTests == true`),
///   blocks cross-origin redirects (`M4-WAN-04`), and stores access tokens in Keychain (`OFF-05`, `M4-WAN-06`).
/// - Deduplicates active jobs per `(manufacturer, model, variant, endpoint)` (`M4-WAN-02`), handles
///   `200`, `202`, `304` (`If-None-Match` ETag), `401/403`, `404/410`, `429` (`Retry-After`), and `5xx` (`M4-WAN-03`).
/// - Downloads blobs to temporary files and verifies exact byte count & SHA-256 before committing to `FieldScanPackageStore` (`M4-WAN-05`).
public final class FieldScanCatalogClient: NSObject, URLSessionTaskDelegate {
    public static let shared = FieldScanCatalogClient(store: .shared)

    public let store: FieldScanPackageStore
    public let allowLoopbackHTTPForTests: Bool

    private let lock = NSRecursiveLock()
    private var urlSession: URLSession!
    private var syncEnabledFlag: Bool = false
    private var baseURLString: String = ""
    private var allowedHost: String = ""
    private var allowedScheme: String = "https"

    private let keychainService = "com.fieldscan.tht02.ipadm4.catalog"
    private let keychainAccount = "cloud_access_token"
    private let keychainBoatGateAccount = "boat_port_auth_token"
    private let keychainDirectBedrockAccount = "bedrock_direct_api_token"
    private var inMemoryTokenFallback: String?
    private var inMemoryBoatGateFallback: String?
    private var inMemoryDirectBedrockFallback: String?
    private var directBedrockKeychainChecked: Bool = false
    private var directBedrockBudgetWindowStart: TimeInterval = 0
    private var directBedrockBudgetTokensUsed: Int = 0
    private let directBedrockHourlyBudget: Int = 120_000

    private var activeJobsByKey: [String: [String: Any]] = [:]
    private var jobsById: [String: [String: Any]] = [:]
    private var etagCache: [String: (etag: String, manifestSha256: String)] = [:]
    private var activeTasks: [UUID: URLSessionTask] = [:]
    private var blockedRedirectTaskIds: Set<Int> = []
    private var cancelEpoch: Int = 0
    private var uiAttemptSeq: Int = 0

    private var httpsRequestsEmitted: Int = 0
    private var lastContactUTC: String?
    private var lastHealthStatus: String = "unchecked"
    private var syncLogs: [[String: Any]] = []

    // Hybrid Cloud Assistant telemetry (Amazon Bedrock / Anthropic Claude over HTTPS SSE)
    private var assistantCallsCount: Int = 0
    private var assistantTotalTokens: Int = 0
    private var assistantCachedTokens: Int = 0
    private var assistantCacheCreationTokens: Int = 0
    private var assistantLastLatencyMs: Int = 0
    private var assistantLastTier: String = "local"
    private var assistantLastModel: String = ""
    private var assistantLastProvider: String = ""
    private var assistantBudgetRemaining: Int? = nil
    private var assistantLastError: String? = nil

    public init(
        store: FieldScanPackageStore,
        baseURL: String = "",
        syncEnabled: Bool = false,
        allowLoopbackHTTPForTests: Bool = true,
        customProtocolClasses: [AnyClass]? = nil
    ) {
        self.store = store
        self.allowLoopbackHTTPForTests = allowLoopbackHTTPForTests
        super.init()

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12.0
        cfg.timeoutIntervalForResource = 60.0
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protos = customProtocolClasses {
            cfg.protocolClasses = protos
        }
        self.urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)

        if !baseURL.isEmpty {
            _ = try? configureEndpoint(baseURL: baseURL, syncEnabled: syncEnabled, authToken: nil)
        }
    }

    // MARK: - Strict Redirect Origin Guard (`M4-WAN-04`)

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        let expHost = allowedHost
        let expScheme = allowedScheme
        lock.unlock()

        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              scheme == expScheme,
              host == expHost else {
            // Cancel redirect outside authorized environment host (`M4-WAN-04`)
            lock.lock()
            blockedRedirectTaskIds.insert(task.taskIdentifier)
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    // MARK: - Configuration, Keychain Token & Egress Telemetry

    public func configureEndpoint(
        baseURL: String,
        syncEnabled: Bool? = nil,
        authToken: String? = nil,
        boatPortAuthToken: String? = nil,
        persistInKeychain: Bool = false
    ) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }

        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !raw.isEmpty {
            guard let parsed = URL(string: raw),
                  let scheme = parsed.scheme?.lowercased(),
                  let host = parsed.host?.lowercased(), !host.isEmpty else {
                throw FieldScanCatalogError(code: "INSECURE_CLOUD_ENDPOINT", message: "Malformed Cloud Catalog URL")
            }
            let isLoopback = (host == "127.0.0.1" || host == "localhost" || host == "::1")
            if scheme != "https" && !(scheme == "http" && isLoopback && allowLoopbackHTTPForTests) {
                throw FieldScanCatalogError(
                    code: "INSECURE_CLOUD_ENDPOINT",
                    message: "Cloud Catalog endpoint must use HTTPS (HTTP allowed only for loopback test fixtures)."
                )
            }
            self.baseURLString = raw
            self.allowedHost = host
            self.allowedScheme = scheme
        }

        if let tok = authToken {
            let clean = tok.trimmingCharacters(in: .whitespacesAndNewlines)
            inMemoryTokenFallback = clean.isEmpty ? nil : clean
            if persistInKeychain {
                saveSecretToKeychain(clean.isEmpty ? nil : clean, account: keychainAccount)
            }
        }

        if let boatTok = boatPortAuthToken {
            let clean = boatTok.trimmingCharacters(in: .whitespacesAndNewlines)
            inMemoryBoatGateFallback = clean.isEmpty ? nil : clean
            if persistInKeychain {
                saveSecretToKeychain(clean.isEmpty ? nil : clean, account: keychainBoatGateAccount)
            }
        }

        if let nextSync = syncEnabled {
            let wasEnabled = self.syncEnabledFlag
            self.syncEnabledFlag = nextSync
            if wasEnabled && !nextSync {
                cancelEpoch += 1
                let tasks = Array(activeTasks.values)
                activeTasks.removeAll()
                for t in tasks {
                    t.cancel()
                }
            }
        }

        return getSyncTelemetry()
    }

    public func setSyncEnabled(_ enabled: Bool) throws -> [String: Any] {
        let effectiveBase = baseURLString.isEmpty ? FieldScanRuntimeConfig.shared.cloudCatalogBaseURL : baseURLString
        return try configureEndpoint(baseURL: effectiveBase, syncEnabled: enabled)
    }

    private func persistentDeviceIdentifier() -> String {
        let key = "fieldscan.cloud.device_id"
        if let existing = UserDefaults.standard.string(forKey: key), existing.count >= 6 {
            return existing
        }
        let generated = "ipad-\(UUID().uuidString.lowercased())"
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    /// Automatically connects to the default server and enrolls a per-device Keychain Bearer token (zero manual typing).
    public func ensureAutoEnrolledIfNeeded(
        defaultBaseURL: String = FieldScanRuntimeConfig.shared.cloudCatalogBaseURL,
        forceReenroll: Bool = false
    ) throws {
        lock.lock()
        let currentBase = baseURLString
        let hasToken = resolveAuthTokenUnlocked() != nil
        let isEnabled = syncEnabledFlag
        lock.unlock()

        let targetBase = currentBase.isEmpty ? defaultBaseURL : currentBase
        if currentBase.isEmpty || !isEnabled {
            _ = try configureEndpoint(baseURL: targetBase, syncEnabled: true, persistInKeychain: true)
            FieldScanRuntimeConfig.shared.cloudCatalogBaseURL = targetBase
            FieldScanRuntimeConfig.shared.cloudCatalogSyncEnabled = true
        }

        if hasToken && !forceReenroll {
            return
        }
        if forceReenroll && hasToken {
            _ = try configureEndpoint(baseURL: targetBase, syncEnabled: true, authToken: "", persistInKeychain: true)
        }

        let enrollBody: [String: Any] = [
            "device_id": persistentDeviceIdentifier(),
            "platform": "ipados",
            "app_version": "2.1",
        ]
        let res = try performDataRequest(method: "POST", relPath: "/v1/devices/enroll", jsonBody: enrollBody)
        guard res.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: res.body)) as? [String: Any],
              let token = json["access_token"] as? String,
              !token.isEmpty else {
            throw FieldScanCatalogError(
                code: "AUTO_ENROLL_FAILED",
                message: "Automatic device enrollment with FieldScan Cloud did not return an access token.",
                statusCode: res.statusCode
            )
        }
        _ = try configureEndpoint(baseURL: targetBase, syncEnabled: true, authToken: token, persistInKeychain: true)
    }

    /// One-tap update flow: auto-connects, enrolls transparently in Keychain, verifies Ed25519 + SHA-256, and installs latest.
    public func downloadLatestPackage(
        productId: String = "tzone_tht02",
        variantId: String = "v1_1_rs485",
        defaultBaseURL: String = FieldScanRuntimeConfig.shared.cloudCatalogBaseURL
    ) throws -> [String: Any] {
        try ensureAutoEnrolledIfNeeded(defaultBaseURL: defaultBaseURL, forceReenroll: false)
        do {
            return try fetchAndInstallVariant(productId: productId, variantId: variantId, channel: "pilot")
        } catch let cerr as FieldScanCatalogError where cerr.code == "HTTP_UNAUTHORIZED" {
            // Token rotated or revoked on server -> transparently re-enroll once and retry
            try ensureAutoEnrolledIfNeeded(defaultBaseURL: defaultBaseURL, forceReenroll: true)
            return try fetchAndInstallVariant(productId: productId, variantId: variantId, channel: "pilot")
        }
    }

    private func saveSecretToKeychain(_ token: String?, account: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard let t = token, !t.isEmpty, let data = t.data(using: .utf8) else { return }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func readSecretFromKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let str = String(data: data, encoding: .utf8), !str.isEmpty {
            return str
        }
        return nil
    }

    private func resolveAuthTokenUnlocked() -> String? {
        if let mem = inMemoryTokenFallback, !mem.isEmpty {
            return mem
        }
        if let kc = readSecretFromKeychain(account: keychainAccount) {
            inMemoryTokenFallback = kc
            return kc
        }
        return nil
    }

    private func resolveBoatGateTokenUnlocked() -> String? {
        if let mem = inMemoryBoatGateFallback, !mem.isEmpty {
            return mem
        }
        if let kc = readSecretFromKeychain(account: keychainBoatGateAccount) {
            inMemoryBoatGateFallback = kc
            return kc
        }
        return nil
    }

    private func resolveDirectBedrockTokenUnlocked() -> String? {
        if let mem = inMemoryDirectBedrockFallback, !mem.isEmpty {
            return mem
        }
        if directBedrockKeychainChecked {
            return nil
        }
        directBedrockKeychainChecked = true
        if let kc = readSecretFromKeychain(account: keychainDirectBedrockAccount) {
            inMemoryDirectBedrockFallback = kc
            return kc
        }
        return nil
    }

    public func hasDirectBedrockToken() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return resolveDirectBedrockTokenUnlocked() != nil
    }

    /// Saves or clears the Direct Amazon Bedrock Bearer token strictly in iPadOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
    /// Never echoed back to JS, never written to UserDefaults, never logged.
    public func configureDirectBedrockToken(_ rawToken: String?, persistInKeychain: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        let clean = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        inMemoryDirectBedrockFallback = clean.isEmpty ? nil : clean
        directBedrockKeychainChecked = true
        if persistInKeychain {
            saveSecretToKeychain(clean.isEmpty ? nil : clean, account: keychainDirectBedrockAccount)
        }
    }

    public func getSyncTelemetry() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let activeCount = jobsById.values.filter {
            let st = ($0["job_state"] as? String) ?? ""
            return st == "queued" || st == "running"
        }.count
        return [
            "sync_enabled": syncEnabledFlag,
            "egress_policy": syncEnabledFlag ? "catalog_https_authorized" : "strict_local_only",
            "configured_endpoint": baseURLString.isEmpty ? NSNull() : baseURLString,
            "has_credentials": resolveAuthTokenUnlocked() != nil,
            "has_boat_gate_cookie": resolveBoatGateTokenUnlocked() != nil,
            "trusted_signer_key_ids": Array(store.trustedKeys.keys).sorted(),
            "https_requests_emitted": httpsRequestsEmitted,
            "last_contact_utc": lastContactUTC ?? NSNull(),
            "last_health_status": lastHealthStatus,
            "active_jobs_count": activeCount,
            "recent_sync_logs": Array(syncLogs.suffix(12)),
        ]
    }

    private func recordLog(phase: String, correlationId: String, statusCode: Int?, bytes: Int, elapsedMs: Double, errorCode: String?) {
        lock.lock()
        syncLogs.append([
            "ts_utc": FieldScanSessionEngine.utcNowISO(),
            "phase": phase,
            "correlation_id": correlationId,
            "status_code": statusCode ?? NSNull(),
            "bytes": bytes,
            "elapsed_ms": (elapsedMs * 10).rounded() / 10,
            "error_code": errorCode ?? NSNull(),
        ])
        if syncLogs.count > 100 {
            syncLogs.removeFirst(syncLogs.count - 100)
        }
        lock.unlock()
    }

    private func ensureSyncAllowedUnlocked() throws -> (baseURL: String, host: String, scheme: String, epoch: Int, token: String?, boatCookie: String?) {
        guard syncEnabledFlag else {
            throw FieldScanCatalogError(
                code: "SYNC_DISABLED",
                message: "Cloud Catalog synchronization is disabled; operating strictly from local verified packages.",
                statusCode: 409
            )
        }
        guard !baseURLString.isEmpty && !allowedHost.isEmpty else {
            throw FieldScanCatalogError(code: "CLOUD_ENDPOINT_UNCONFIGURED", message: "Cloud Catalog HTTPS URL is not configured.")
        }
        return (baseURLString, allowedHost, allowedScheme, cancelEpoch, resolveAuthTokenUnlocked(), resolveBoatGateTokenUnlocked())
    }

    private func performDataRequest(
        method: String,
        relPath: String,
        jsonBody: [String: Any]? = nil,
        extraHeaders: [String: String] = [:]
    ) throws -> (statusCode: Int, headers: [AnyHashable: Any], body: Data) {
        lock.lock()
        let (base, expHost, expScheme, startEpoch, token, boatCookie) = try ensureSyncAllowedUnlocked()
        httpsRequestsEmitted += 1
        lock.unlock()

        let corr = "req-\(UUID().uuidString.prefix(10).lowercased())"
        guard let url = URL(string: "\(base)\(relPath)"),
              url.scheme?.lowercased() == expScheme,
              url.host?.lowercased() == expHost else {
            recordLog(phase: relPath, correlationId: corr, statusCode: nil, bytes: 0, elapsedMs: 0, errorCode: "REDIRECT_BLOCKED")
            throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Target URL violates configured origin policy", statusCode: 403)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(corr, forHTTPHeaderField: "X-FieldScan-Correlation-Id")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let tok = token {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        if let bc = boatCookie {
            req.setValue("_port_auth=\(bc)", forHTTPHeaderField: "Cookie")
        }
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let bodyObj = jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
        }

        let t0 = ProcessInfo.processInfo.systemUptime
        let sema = DispatchSemaphore(value: 0)
        var outData: Data?
        var outHTTP: HTTPURLResponse?
        var outErr: Error?
        let taskKey = UUID()

        let task = urlSession.dataTask(with: req) { data, resp, err in
            outData = data
            outHTTP = resp as? HTTPURLResponse
            outErr = err
            sema.signal()
        }
        lock.lock()
        activeTasks[taskKey] = task
        lock.unlock()
        task.resume()
        sema.wait()

        lock.lock()
        activeTasks.removeValue(forKey: taskKey)
        let wasRedirectBlocked = blockedRedirectTaskIds.remove(task.taskIdentifier) != nil
        let cancelledByPolicy = (!syncEnabledFlag || cancelEpoch != startEpoch)
        lock.unlock()

        let elapsed = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
        if wasRedirectBlocked {
            recordLog(phase: relPath, correlationId: corr, statusCode: outHTTP?.statusCode ?? 302, bytes: 0, elapsedMs: elapsed, errorCode: "REDIRECT_BLOCKED")
            throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Cross-origin redirect blocked by FieldScan security policy", statusCode: 403)
        }
        if cancelledByPolicy {
            recordLog(phase: relPath, correlationId: corr, statusCode: nil, bytes: 0, elapsedMs: elapsed, errorCode: "DOWNLOAD_CANCELLED")
            throw FieldScanCatalogError(code: "DOWNLOAD_CANCELLED", message: "Operation cancelled because Cloud Sync was disabled.")
        }

        if let err = outErr {
            recordLog(phase: relPath, correlationId: corr, statusCode: nil, bytes: 0, elapsedMs: elapsed, errorCode: "NETWORK_UNREACHABLE")
            throw FieldScanCatalogError(
                code: "NETWORK_UNREACHABLE",
                message: "Cloud Catalog unreachable (\(err.localizedDescription)). Local cached packages remain operational.",
                statusCode: 503
            )
        }

        guard let http = outHTTP else {
            throw FieldScanCatalogError(code: "NETWORK_UNREACHABLE", message: "No HTTP response received", statusCode: 503)
        }

        // Detect blocked cross-origin redirect (URLSession returns the 30x response when delegate passes `nil`!)
        if (300...399).contains(http.statusCode) && http.statusCode != 304 {
            recordLog(phase: relPath, correlationId: corr, statusCode: http.statusCode, bytes: 0, elapsedMs: elapsed, errorCode: "REDIRECT_BLOCKED")
            throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Cross-origin redirect blocked by FieldScan security policy", statusCode: 403)
        }

        lock.lock()
        lastContactUTC = FieldScanSessionEngine.utcNowISO()
        lock.unlock()

        let data = outData ?? Data()
        let code = http.statusCode

        if code == 401 || code == 403 {
            recordLog(phase: relPath, correlationId: corr, statusCode: code, bytes: data.count, elapsedMs: elapsed, errorCode: "HTTP_UNAUTHORIZED")
            throw FieldScanCatalogError(code: "HTTP_UNAUTHORIZED", message: "Cloud Catalog credentials rejected (\(code)).", statusCode: code)
        }
        if code == 404 || code == 410 {
            recordLog(phase: relPath, correlationId: corr, statusCode: code, bytes: data.count, elapsedMs: elapsed, errorCode: "HTTP_JOB_EXPIRED")
            throw FieldScanCatalogError(code: "HTTP_JOB_EXPIRED", message: "Requested job or catalog resource expired (\(code)).", statusCode: code)
        }
        if code == 429 {
            let raStr = (http.value(forHTTPHeaderField: "Retry-After") ?? "5").trimmingCharacters(in: .whitespaces)
            let ra = Int(raStr) ?? 5
            recordLog(phase: relPath, correlationId: corr, statusCode: 429, bytes: data.count, elapsedMs: elapsed, errorCode: "HTTP_RATE_LIMITED")
            throw FieldScanCatalogError(code: "HTTP_RATE_LIMITED", message: "Cloud Catalog rate-limited (429). Retry after \(ra)s.", statusCode: 429, retryAfterSeconds: ra)
        }
        if code >= 500 {
            recordLog(phase: relPath, correlationId: corr, statusCode: code, bytes: data.count, elapsedMs: elapsed, errorCode: "HTTP_SERVER_ERROR")
            throw FieldScanCatalogError(code: "HTTP_SERVER_ERROR", message: "Cloud Catalog temporary server error (\(code)).", statusCode: 503)
        }

        recordLog(phase: relPath, correlationId: corr, statusCode: code, bytes: data.count, elapsedMs: elapsed, errorCode: nil)
        return (statusCode: code, headers: http.allHeaderFields, body: data)
    }

    // MARK: - 5 Agreed Cloud Endpoints (`Section 3.1`)

    public func checkHealth() -> [String: Any] {
        do {
            let res = try performDataRequest(method: "GET", relPath: "/healthz")
            let ok = (res.statusCode == 200)
            lock.lock()
            lastHealthStatus = ok ? "healthy" : "http_\(res.statusCode)"
            lock.unlock()
            return ["ok": ok, "status": ok ? "healthy" : "http_\(res.statusCode)", "telemetry": getSyncTelemetry()]
        } catch let cerr as FieldScanCatalogError {
            lock.lock()
            lastHealthStatus = cerr.code.lowercased()
            lock.unlock()
            var d = cerr.toDictionary()
            d["telemetry"] = getSyncTelemetry()
            return d
        } catch {
            return ["ok": false, "error_code": "NETWORK_UNREACHABLE", "message": error.localizedDescription]
        }
    }

    private static func hoistIdentityAliases(_ json: inout [String: Any]) {
        let ident = (json["identity"] as? [String: Any]) ?? [:]
        let cached = (json["cached_publication"] as? [String: Any]) ?? [:]
        if json["product_id"] == nil || json["product_id"] is NSNull {
            if let pid = (ident["product_id"] as? String) ?? (cached["product_id"] as? String) {
                json["product_id"] = pid
            }
        }
        if json["variant_id"] == nil || json["variant_id"] is NSNull {
            if let vid = (ident["variant_id"] as? String) ?? (cached["variant_id"] as? String) {
                json["variant_id"] = vid
            }
        }
    }

    public func clearCacheForCleanOnboarding() {
        lock.lock()
        etagCache.removeAll()
        activeJobsByKey.removeAll()
        jobsById.removeAll()
        lock.unlock()
    }

    public func resolveCatalog(
        manufacturer: String?,
        model: String,
        variant: String? = nil,
        hardwareRevision: String? = nil,
        forceRefresh: Bool = false
    ) throws -> [String: Any] {
        lock.lock()
        let (base, _, _, _, _, _) = try ensureSyncAllowedUnlocked()
        uiAttemptSeq += 1
        let attemptId = uiAttemptSeq
        let rawKey = "\((manufacturer ?? "").lowercased())|\(model.lowercased())|\((variant ?? "").lowercased())|\((hardwareRevision ?? "").lowercased())|\(base.lowercased())"
        let normKey = String(FieldScanCatalogContract.sha256Hex(Data(rawKey.utf8)).prefix(24))
        if !forceRefresh,
           var existing = activeJobsByKey[normKey],
           let st = existing["job_state"] as? String, (st == "queued" || st == "running") {
            lock.unlock()
            existing["reused_existing_job"] = true
            existing["ui_attempt_id"] = attemptId
            return existing
        }
        lock.unlock()

        let cleanMfg = manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var body: [String: Any] = [
            "manufacturer": cleanMfg.isEmpty ? "UNKNOWN" : cleanMfg,
            "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
            "variant": (variant?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? variant! : NSNull(),
            "hardware_revision": (hardwareRevision?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? hardwareRevision! : NSNull(),
        ]
        if forceRefresh {
            body["force_refresh"] = true
        }
        let res = try performDataRequest(method: "POST", relPath: "/v1/catalog/resolve", jsonBody: body)
        guard var json = (try? JSONSerialization.jsonObject(with: res.body)) as? [String: Any] else {
            throw FieldScanCatalogError(code: "INVALID_ENVELOPE", message: "Invalid JSON from /v1/catalog/resolve")
        }
        Self.hoistIdentityAliases(&json)
        json["ui_attempt_id"] = attemptId
        json["reused_existing_job"] = false

        let st = (json["job_state"] as? String) ?? ""
        if res.statusCode == 202 || st == "queued" || st == "running" {
            let jid = (json["job_id"] as? String) ?? "job-\(UUID().uuidString.prefix(8).lowercased())"
            json["job_id"] = jid
            json["norm_key"] = normKey
            lock.lock()
            activeJobsByKey[normKey] = json
            jobsById[jid] = json
            lock.unlock()
        }
        return json
    }

    public func pollJob(jobId: String) throws -> [String: Any] {
        let res = try performDataRequest(method: "GET", relPath: "/v1/jobs/\(jobId)")
        guard var json = (try? JSONSerialization.jsonObject(with: res.body)) as? [String: Any] else {
            throw FieldScanCatalogError(code: "INVALID_ENVELOPE", message: "Invalid JSON from /v1/jobs/\(jobId)")
        }
        Self.hoistIdentityAliases(&json)
        json["job_id"] = jobId
        lock.lock()
        if let prev = jobsById[jobId], let nk = prev["norm_key"] as? String {
            json["norm_key"] = nk
            activeJobsByKey[nk] = json
        }
        jobsById[jobId] = json
        lock.unlock()
        return json
    }

    public func fetchAndInstallVariant(
        productId: String,
        variantId: String,
        channel: String = "default"
    ) throws -> [String: Any] {
        lock.lock()
        let (base, expHost, expScheme, startEpoch, token, boatCookie) = try ensureSyncAllowedUnlocked()
        let pvKey = "\(productId)/\(variantId)@\(base)"
        var hdrs: [String: String] = [:]
        var cachedSha: String?
        if let cached = etagCache[pvKey] {
            hdrs["If-None-Match"] = cached.etag
            cachedSha = cached.manifestSha256
        }
        lock.unlock()

        let mRes = try performDataRequest(
            method: "GET",
            relPath: "/v1/catalog/products/\(productId)/variants/\(variantId)/manifest",
            extraHeaders: hdrs
        )
        if mRes.statusCode == 304, let cSha = cachedSha {
            let pkg = try store.getInstalledPackage(manifestSha256: cSha)
            return [
                "ok": true,
                "status": "not_modified_304",
                "reused_cached": true,
                "package": pkg,
            ]
        }

        let (manifest, manifestSha, _) = try FieldScanCatalogContract.verifyAndDecodeManifestEnvelope(
            mRes.body,
            trustedKeys: store.trustedKeys
        )
        let artifacts = (manifest["artifacts"] as? [[String: Any]]) ?? []

        let fm = FileManager.default
        let dlDir = store.stagingDirURL.appendingPathComponent("dl-\(UUID().uuidString.prefix(10).lowercased())", isDirectory: true)
        try fm.createDirectory(at: dlDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dlDir) }

        var blobsMap: [String: URL] = [:]
        for art in artifacts {
            lock.lock()
            let cancelled = (!syncEnabledFlag || cancelEpoch != startEpoch)
            if !cancelled { httpsRequestsEmitted += 1 }
            lock.unlock()
            if cancelled {
                throw FieldScanCatalogError(code: "DOWNLOAD_CANCELLED", message: "Download cancelled because Cloud Sync was disabled.")
            }

            let objSha = (art["sha256"] as? String) ?? ""
            let expLen = (art["byte_count"] as? Int) ?? 0
            let corr = "blob-\(objSha.prefix(10))"
            guard let bURL = URL(string: "\(base)/v1/catalog/blobs/\(objSha)"),
                  bURL.scheme?.lowercased() == expScheme,
                  bURL.host?.lowercased() == expHost else {
                throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Invalid blob URL origin", statusCode: 403)
            }

            var req = URLRequest(url: bURL)
            req.httpMethod = "GET"
            req.setValue(corr, forHTTPHeaderField: "X-FieldScan-Correlation-Id")
            if let tok = token {
                req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            }
            if let bc = boatCookie {
                req.setValue("_port_auth=\(bc)", forHTTPHeaderField: "Cookie")
            }

            let t0 = ProcessInfo.processInfo.systemUptime
            let sema = DispatchSemaphore(value: 0)
            var tmpLoc: URL?
            var dlHTTP: HTTPURLResponse?
            var dlErr: Error?
            let taskKey = UUID()
            let dstFile = dlDir.appendingPathComponent("\(objSha).blob")

            let dlTask = urlSession.downloadTask(with: req) { loc, resp, err in
                dlHTTP = resp as? HTTPURLResponse
                dlErr = err
                if let loc = loc {
                    try? fm.moveItem(at: loc, to: dstFile)
                    tmpLoc = dstFile
                }
                sema.signal()
            }
            lock.lock()
            activeTasks[taskKey] = dlTask
            lock.unlock()
            dlTask.resume()
            sema.wait()

            lock.lock()
            activeTasks.removeValue(forKey: taskKey)
            let midCancelled = (!syncEnabledFlag || cancelEpoch != startEpoch)
            lock.unlock()

            let elapsed = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            if midCancelled {
                recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: nil, bytes: 0, elapsedMs: elapsed, errorCode: "DOWNLOAD_CANCELLED")
                throw FieldScanCatalogError(code: "DOWNLOAD_CANCELLED", message: "Download cancelled because Cloud Sync was disabled.")
            }
            if let err = dlErr {
                recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: nil, bytes: 0, elapsedMs: elapsed, errorCode: "BLOB_TRUNCATED")
                throw FieldScanCatalogError(code: "BLOB_TRUNCATED", message: "Blob transfer interrupted (\(err.localizedDescription)). Active package preserved.", statusCode: 503)
            }
            guard let http = dlHTTP else {
                throw FieldScanCatalogError(code: "BLOB_TRUNCATED", message: "No HTTP response on blob transfer", statusCode: 503)
            }
            if (300...399).contains(http.statusCode) {
                recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: http.statusCode, bytes: 0, elapsedMs: elapsed, errorCode: "REDIRECT_BLOCKED")
                throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Cross-origin redirect blocked on blob download", statusCode: 403)
            }
            guard http.statusCode == 200, let finalTmp = tmpLoc, fm.fileExists(atPath: finalTmp.path) else {
                recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: http.statusCode, bytes: 0, elapsedMs: elapsed, errorCode: "BLOB_DOWNLOAD_FAILED")
                throw FieldScanCatalogError(code: "BLOB_DOWNLOAD_FAILED", message: "Blob HTTP \(http.statusCode)", statusCode: http.statusCode)
            }
            if let ctype = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(), ctype.contains("text/html") {
                throw FieldScanCatalogError(code: "BLOB_DOWNLOAD_FAILED", message: "Unexpected HTML error page instead of binary blob")
            }

            let attrs = try fm.attributesOfItem(atPath: finalTmp.path)
            let actualLen = (attrs[.size] as? NSNumber)?.intValue ?? -1
            if actualLen != expLen {
                recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: 200, bytes: actualLen, elapsedMs: elapsed, errorCode: "BLOB_TRUNCATED")
                throw FieldScanCatalogError(code: "BLOB_TRUNCATED", message: "Truncated blob (\(actualLen) != \(expLen) bytes)")
            }
            guard let actualSha = FieldScanCatalogContract.sha256File(finalTmp), actualSha == objSha else {
                recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: 200, bytes: actualLen, elapsedMs: elapsed, errorCode: "BLOB_HASH_MISMATCH")
                throw FieldScanCatalogError(code: "BLOB_HASH_MISMATCH", message: "Downloaded blob SHA-256 mismatch")
            }

            recordLog(phase: "/v1/catalog/blobs/\(objSha.prefix(12))", correlationId: corr, statusCode: 200, bytes: actualLen, elapsedMs: elapsed, errorCode: nil)
            blobsMap[objSha] = finalTmp
        }

        let installed = try store.installVerifiedPackage(
            envelopeData: mRes.body,
            blobsBySha256: blobsMap,
            channel: channel,
            sourceOrigin: "cloud_https"
        )

        if let etag = (mRes.headers["ETag"] as? String) ?? (mRes.headers["Etag"] as? String) ?? (mRes.headers["etag"] as? String) {
            lock.lock()
            etagCache[pvKey] = (etag: etag, manifestSha256: manifestSha)
            lock.unlock()
        }

        return [
            "ok": true,
            "status": "installed",
            "reused_cached": false,
            "package": installed,
        ]
    }

    // MARK: - Hybrid Cloud AI Assistant (`/v1/assistant/status`, `/v1/assistant/chat`, `/v1/assistant/chat/stream`)

    public func getAssistantTelemetry() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let cfg = FieldScanRuntimeConfig.shared
        let hasBedrockTok = resolveDirectBedrockTokenUnlocked() != nil
        let directReady = (cfg.cloudAssistantTransport == "direct_bedrock" && hasBedrockTok)
        let proxyReady = (cfg.cloudAssistantTransport == "cloud_proxy" && syncEnabledFlag)
        return [
            "cloud_assistant_enabled": cfg.cloudAssistantEnabled,
            "sync_enabled": syncEnabledFlag,
            "transport": cfg.cloudAssistantTransport,
            "direct_bedrock_provider": cfg.directBedrockProvider,
            "direct_bedrock_region": cfg.directBedrockRegion,
            "direct_bedrock_fast_model": cfg.directBedrockFastModel,
            "direct_bedrock_frontier_model": cfg.directBedrockFrontierModel,
            "has_direct_bedrock_token": hasBedrockTok,
            "hybrid_active": cfg.cloudAssistantEnabled && (directReady || proxyReady),
            "tier_preference": cfg.cloudAssistantTier,
            "streaming_enabled": cfg.cloudAssistantStreamingEnabled,
            "local_llama_offloaded": !cfg.shouldLaunchLocalLlamaInProcess,
            "calls_count": assistantCallsCount,
            "total_tokens": assistantTotalTokens,
            "cached_tokens": assistantCachedTokens,
            "cache_creation_tokens": assistantCacheCreationTokens,
            "last_latency_ms": assistantLastLatencyMs,
            "last_tier": assistantLastTier,
            "last_model": assistantLastModel,
            "last_provider": assistantLastProvider,
            "budget_remaining_tokens": assistantBudgetRemaining ?? NSNull(),
            "last_error": assistantLastError ?? NSNull(),
        ]
    }

    public func checkAssistantStatus() -> [String: Any] {
        do {
            try ensureAutoEnrolledIfNeeded(forceReenroll: false)
            let res = try performDataRequest(method: "GET", relPath: "/v1/assistant/status")
            guard res.statusCode == 200,
                  var json = (try? JSONSerialization.jsonObject(with: res.body)) as? [String: Any] else {
                return ["ok": false, "enabled": false, "error_code": "INVALID_RESPONSE", "telemetry": getAssistantTelemetry()]
            }
            json["ok"] = true
            json["telemetry"] = getAssistantTelemetry()
            return json
        } catch let cerr as FieldScanCatalogError {
            var d = cerr.toDictionary()
            d["enabled"] = false
            d["telemetry"] = getAssistantTelemetry()
            return d
        } catch {
            return ["ok": false, "enabled": false, "error_code": "NETWORK_UNREACHABLE", "message": error.localizedDescription, "telemetry": getAssistantTelemetry()]
        }
    }

    private func recordAssistantTelemetry(from json: [String: Any]) {
        lock.lock()
        assistantCallsCount += 1
        if let usage = json["usage"] as? [String: Any] {
            let tt = (usage["total_tokens"] as? Int) ?? (usage["total_tokens"] as? NSNumber)?.intValue ?? 0
            assistantTotalTokens += max(0, tt)
        }
        let ct = (json["cached_tokens"] as? Int) ?? (json["cached_tokens"] as? NSNumber)?.intValue ?? 0
        let cct = (json["cache_creation_tokens"] as? Int) ?? (json["cache_creation_tokens"] as? NSNumber)?.intValue ?? 0
        assistantCachedTokens += max(0, ct)
        assistantCacheCreationTokens += max(0, cct)
        assistantLastLatencyMs = (json["latency_ms"] as? Int) ?? (json["latency_ms"] as? NSNumber)?.intValue ?? 0
        assistantLastTier = (json["tier_used"] as? String) ?? "fast"
        assistantLastModel = (json["model"] as? String) ?? ""
        assistantLastProvider = (json["provider"] as? String) ?? ""
        if let rem = (json["budget_remaining_tokens"] as? Int) ?? (json["budget_remaining_tokens"] as? NSNumber)?.intValue {
            assistantBudgetRemaining = rem
        }
        assistantLastError = nil
        lock.unlock()
    }

    public func queryCloudAssistant(
        systemPrompt: String,
        cachedContext: String?,
        history: [[String: String]],
        userText: String,
        imageB64: String? = nil,
        imageRole: String = "context",
        roiImageB64: String? = nil,
        tools: [[String: Any]]? = nil,
        tier: String = "auto",
        sessionKey: String? = nil,
        maxTokens: Int = 320,
        temperature: Double = 0.2
    ) throws -> [String: Any] {
        try ensureAutoEnrolledIfNeeded(forceReenroll: false)
        var body: [String: Any] = [
            "system_prompt": systemPrompt,
            "messages": history,
            "user_text": userText,
            "image_role": imageRole,
            "tier": tier,
            "enable_prompt_caching": true,
            "max_tokens": maxTokens,
            "temperature": temperature,
        ]
        if let ctx = cachedContext, !ctx.isEmpty {
            body["cached_context"] = ctx
        }
        if let img = imageB64, !img.isEmpty {
            body["image_b64"] = img
            body["image_media_type"] = "image/jpeg"
        }
        if let roi = roiImageB64, !roi.isEmpty {
            body["roi_image_b64"] = roi
            body["roi_image_media_type"] = "image/jpeg"
        }
        if let tList = tools, !tList.isEmpty {
            body["tools"] = tList
        }
        if let sk = sessionKey, !sk.isEmpty {
            body["session_key"] = sk
        }

        let res: (statusCode: Int, headers: [AnyHashable: Any], body: Data)
        do {
            res = try performDataRequest(method: "POST", relPath: "/v1/assistant/chat", jsonBody: body)
        } catch let cerr as FieldScanCatalogError where cerr.code == "HTTP_UNAUTHORIZED" {
            try ensureAutoEnrolledIfNeeded(forceReenroll: true)
            res = try performDataRequest(method: "POST", relPath: "/v1/assistant/chat", jsonBody: body)
        } catch let cerr as FieldScanCatalogError {
            lock.lock()
            assistantLastError = cerr.code
            lock.unlock()
            throw cerr
        }

        guard res.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: res.body)) as? [String: Any] else {
            lock.lock()
            assistantLastError = "HTTP_\(res.statusCode)"
            lock.unlock()
            throw FieldScanCatalogError(code: "ASSISTANT_BAD_RESPONSE", message: "Unexpected HTTP \(res.statusCode) from /v1/assistant/chat", statusCode: res.statusCode)
        }
        recordAssistantTelemetry(from: json)
        return json
    }

    private final class SSEStreamDelegate: NSObject, URLSessionDataDelegate {
        let allowedHost: String
        let allowedScheme: String
        let onClause: ((String) -> Void)?
        let onDone: (Result<[String: Any], Error>) -> Void

        private var lineBuffer = ""
        private var currentEvent = ""
        private var clauseBuffer = ""
        private var accumulatedText = ""
        private var accumulatedTools: [[String: Any]] = []
        private var finalDonePayload: [String: Any]?
        private var streamError: Error?
        private var statusCode: Int = 0
        private var rawBody = Data()
        private var isSSE = false
        private var completed = false

        init(allowedHost: String, allowedScheme: String, onClause: ((String) -> Void)?, onDone: @escaping (Result<[String: Any], Error>) -> Void) {
            self.allowedHost = allowedHost
            self.allowedScheme = allowedScheme
            self.onClause = onClause
            self.onDone = onDone
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  url.scheme?.lowercased() == allowedScheme,
                  url.host?.lowercased() == allowedHost else {
                streamError = FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Cross-origin redirect blocked on assistant stream", statusCode: 403)
                completionHandler(nil)
                task.cancel()
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
                let ctype = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                isSSE = (statusCode == 200 && ctype.contains("text/event-stream"))
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if !isSSE {
                rawBody.append(data)
                return
            }
            guard let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty else { return }
            lineBuffer.append(chunk)
            while let nl = lineBuffer.firstIndex(of: "\n") {
                var line = String(lineBuffer[..<nl])
                lineBuffer.removeSubrange(...nl)
                if line.hasSuffix("\r") { line.removeLast() }
                processSSELine(line)
            }
        }

        private func flushCompletedClauses(forceAll: Bool) {
            guard let cb = onClause else { return }
            if forceAll {
                let rem = clauseBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                clauseBuffer = ""
                if !rem.isEmpty { cb(rem) }
                return
            }
            let delimiters: Set<Character> = [".", "!", "?", ";", ":"]
            while let idx = clauseBuffer.firstIndex(where: { delimiters.contains($0) }) {
                let nextIdx = clauseBuffer.index(after: idx)
                let candidate = String(clauseBuffer[..<nextIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                // Avoid splitting abbreviations or decimals like "25.0" prematurely
                if candidate.count < 14 && clauseBuffer[idx] == "." && nextIdx < clauseBuffer.endIndex && clauseBuffer[nextIdx].isNumber {
                    break
                }
                clauseBuffer.removeSubrange(..<nextIdx)
                if !candidate.isEmpty {
                    cb(candidate)
                }
            }
        }

        private func processSSELine(_ line: String) {
            if line.isEmpty {
                currentEvent = ""
                return
            }
            if line.hasPrefix("event:") {
                currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                return
            }
            guard line.hasPrefix("data:") else { return }
            let rawJSON = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !rawJSON.isEmpty,
                  let data = rawJSON.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return
            }
            if currentEvent == "delta", let piece = obj["text"] as? String, !piece.isEmpty {
                accumulatedText.append(piece)
                clauseBuffer.append(piece)
                flushCompletedClauses(forceAll: false)
            } else if currentEvent == "tool_call", let tc = obj["tool_call"] as? [String: Any] {
                accumulatedTools.append(tc)
            } else if currentEvent == "done" {
                flushCompletedClauses(forceAll: true)
                finalDonePayload = obj
            } else if currentEvent == "error" {
                let code = (obj["code"] as? String) ?? "ASSISTANT_STREAM_ERROR"
                let msg = (obj["message"] as? String) ?? "Cloud assistant stream failed"
                streamError = FieldScanCatalogError(code: code, message: msg, statusCode: 502)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard !completed else { return }
            completed = true
            defer { session.finishTasksAndInvalidate() }
            if let se = streamError {
                onDone(.failure(se))
                return
            }
            if let err = error {
                onDone(.failure(FieldScanCatalogError(code: "NETWORK_UNREACHABLE", message: err.localizedDescription, statusCode: 503)))
                return
            }
            if statusCode != 200 {
                let errCode: String
                if statusCode == 401 || statusCode == 403 { errCode = "HTTP_UNAUTHORIZED" }
                else if statusCode == 404 || statusCode == 405 { errCode = "STREAM_NOT_SUPPORTED" }
                else if statusCode == 429 { errCode = "HTTP_RATE_LIMITED" }
                else { errCode = "HTTP_SERVER_ERROR" }
                onDone(.failure(FieldScanCatalogError(code: errCode, message: "Assistant stream HTTP \(statusCode)", statusCode: statusCode)))
                return
            }
            if !isSSE {
                if let obj = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any] {
                    if let txt = obj["reply_text"] as? String, !txt.isEmpty {
                        onClause?(txt)
                    }
                    onDone(.success(obj))
                } else {
                    onDone(.failure(FieldScanCatalogError(code: "ASSISTANT_BAD_RESPONSE", message: "Malformed non-SSE response", statusCode: 502)))
                }
                return
            }
            if !lineBuffer.isEmpty {
                processSSELine(lineBuffer)
                lineBuffer = ""
            }
            flushCompletedClauses(forceAll: true)
            if let doneObj = finalDonePayload {
                onDone(.success(doneObj))
            } else if !accumulatedText.isEmpty || !accumulatedTools.isEmpty {
                onDone(.success([
                    "reply_text": accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines),
                    "tool_calls": accumulatedTools,
                    "tier_used": "fast",
                ]))
            } else {
                onDone(.failure(FieldScanCatalogError(code: "ASSISTANT_EMPTY_STREAM", message: "Assistant SSE stream ended without content", statusCode: 502)))
            }
        }
    }

    /// Streams Hybrid Cloud Assistant over HTTPS SSE (`/v1/assistant/chat/stream`), emitting sentence clauses
    /// live to `onClause` for low-latency local Option A TTS while transparently falling back to `/v1/assistant/chat`.
    public func streamCloudAssistant(
        systemPrompt: String,
        cachedContext: String?,
        history: [[String: String]],
        userText: String,
        imageB64: String? = nil,
        imageRole: String = "context",
        roiImageB64: String? = nil,
        tools: [[String: Any]]? = nil,
        tier: String = "auto",
        sessionKey: String? = nil,
        maxTokens: Int = 320,
        temperature: Double = 0.2,
        onClause: ((String) -> Void)? = nil
    ) throws -> [String: Any] {
        let rtCfg = FieldScanRuntimeConfig.shared
        if rtCfg.cloudAssistantTransport == "direct_bedrock" {
            return try invokeDirectAmazonBedrock(
                systemPrompt: systemPrompt,
                cachedContext: cachedContext,
                history: history,
                userText: userText,
                imageB64: imageB64,
                imageRole: imageRole,
                roiImageB64: roiImageB64,
                tools: tools,
                tier: tier,
                maxTokens: maxTokens,
                temperature: temperature,
                onClause: onClause
            )
        }
        guard rtCfg.cloudAssistantStreamingEnabled else {
            let syncRes = try queryCloudAssistant(
                systemPrompt: systemPrompt,
                cachedContext: cachedContext,
                history: history,
                userText: userText,
                imageB64: imageB64,
                imageRole: imageRole,
                roiImageB64: roiImageB64,
                tools: tools,
                tier: tier,
                sessionKey: sessionKey,
                maxTokens: maxTokens,
                temperature: temperature
            )
            if let txt = syncRes["reply_text"] as? String, !txt.isEmpty {
                onClause?(txt)
            }
            return syncRes
        }

        try ensureAutoEnrolledIfNeeded(forceReenroll: false)
        lock.lock()
        let (base, expHost, expScheme, _, token, boatCookie) = try ensureSyncAllowedUnlocked()
        httpsRequestsEmitted += 1
        lock.unlock()

        guard let url = URL(string: "\(base)/v1/assistant/chat/stream"),
              url.scheme?.lowercased() == expScheme,
              url.host?.lowercased() == expHost else {
            throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Invalid assistant stream origin", statusCode: 403)
        }

        var body: [String: Any] = [
            "system_prompt": systemPrompt,
            "messages": history,
            "user_text": userText,
            "image_role": imageRole,
            "tier": tier,
            "enable_prompt_caching": true,
            "max_tokens": maxTokens,
            "temperature": temperature,
        ]
        if let ctx = cachedContext, !ctx.isEmpty { body["cached_context"] = ctx }
        if let img = imageB64, !img.isEmpty {
            body["image_b64"] = img
            body["image_media_type"] = "image/jpeg"
        }
        if let roi = roiImageB64, !roi.isEmpty {
            body["roi_image_b64"] = roi
            body["roi_image_media_type"] = "image/jpeg"
        }
        if let tList = tools, !tList.isEmpty { body["tools"] = tList }
        if let sk = sessionKey, !sk.isEmpty { body["session_key"] = sk }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("asst-\(UUID().uuidString.prefix(10).lowercased())", forHTTPHeaderField: "X-FieldScan-Correlation-Id")
        if let tok = token { req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization") }
        if let bc = boatCookie { req.setValue("_port_auth=\(bc)", forHTTPHeaderField: "Cookie") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let sema = DispatchSemaphore(value: 0)
        var outcome: Result<[String: Any], Error> = .failure(FieldScanCatalogError(code: "STREAM_TIMEOUT", message: "Assistant SSE stream timed out", statusCode: 504))
        let delegate = SSEStreamDelegate(allowedHost: expHost, allowedScheme: expScheme, onClause: onClause) { res in
            outcome = res
            sema.signal()
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 22.0
        cfg.timeoutIntervalForResource = 30.0
        cfg.httpShouldSetCookies = false
        if let existingProtos = urlSession.configuration.protocolClasses {
            cfg.protocolClasses = existingProtos
        }
        let streamSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let task = streamSession.dataTask(with: req)
        task.resume()
        let waitRes = sema.wait(timeout: .now() + 25.0)
        if waitRes == .timedOut {
            task.cancel()
            streamSession.invalidateAndCancel()
            throw FieldScanCatalogError(code: "STREAM_TIMEOUT", message: "Assistant SSE stream timed out", statusCode: 504)
        }

        switch outcome {
        case .success(let json):
            lock.lock()
            lastContactUTC = FieldScanSessionEngine.utcNowISO()
            lock.unlock()
            recordAssistantTelemetry(from: json)
            return json
        case .failure(let err):
            if let cerr = err as? FieldScanCatalogError, cerr.code == "STREAM_NOT_SUPPORTED" || cerr.code == "HTTP_UNAUTHORIZED" {
                if cerr.code == "HTTP_UNAUTHORIZED" {
                    try ensureAutoEnrolledIfNeeded(forceReenroll: true)
                }
                let syncRes = try queryCloudAssistant(
                    systemPrompt: systemPrompt,
                    cachedContext: cachedContext,
                    history: history,
                    userText: userText,
                    imageB64: imageB64,
                    imageRole: imageRole,
                    roiImageB64: roiImageB64,
                    tools: tools,
                    tier: tier,
                    sessionKey: sessionKey,
                    maxTokens: maxTokens,
                    temperature: temperature
                )
                if let txt = syncRes["reply_text"] as? String, !txt.isEmpty {
                    onClause?(txt)
                }
                return syncRes
            }
            lock.lock()
            assistantLastError = (err as? FieldScanCatalogError)?.code ?? "STREAM_FAILED"
            lock.unlock()
            throw err
        }
    }

    // MARK: - Direct On-Device Amazon Bedrock Client (iPad Keychain -> AWS Bedrock Converse / Mantle)

    private func selectDirectBedrockModel(tier: String, userText: String, hasImage: Bool, hasRoi: Bool) -> (modelId: String, tierUsed: String) {
        let cfg = FieldScanRuntimeConfig.shared
        let fastModel = cfg.directBedrockFastModel
        let frontierModel = cfg.directBedrockFrontierModel
        guard !frontierModel.isEmpty else { return (fastModel, "fast") }
        if tier == "fast" { return (fastModel, "fast") }
        if tier == "frontier" { return (frontierModel, "frontier") }
        let low = userText.lowercased()
        // Tighter Frontier gate: escalate to Sonnet 5.5 ONLY on explicit ROI capture or physical defect/close-read inspection
        let complexVisual = hasImage && low.range(
            of: "\\b(corrosi\\w*|burn\\w*|charred|melted|damage\\w*|broken|frayed|short\\s*circuit|solder|crack\\w*|inspect\\s+closely|read\\s+(the\\s+)?label|serial(\\s+number)?|part\\s+number)\\b",
            options: .regularExpression
        ) != nil
        if hasRoi || complexVisual {
            return (frontierModel, "frontier")
        }
        return (fastModel, "fast")
    }

    private func checkAndReserveDirectBedrockBudget() throws -> Int {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        if directBedrockBudgetWindowStart == 0 || (now - directBedrockBudgetWindowStart) >= 3600.0 {
            directBedrockBudgetWindowStart = now
            directBedrockBudgetTokensUsed = 0
        }
        let rem = max(0, directBedrockHourlyBudget - directBedrockBudgetTokensUsed)
        if rem <= 0 {
            assistantLastError = "BUDGET_EXCEEDED"
            throw FieldScanCatalogError(code: "BUDGET_EXCEEDED", message: "Hourly on-device Bedrock token budget reached; continuing offline.", statusCode: 429, retryAfterSeconds: 60)
        }
        return rem
    }

    private func consumeDirectBedrockBudget(tokens: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        directBedrockBudgetTokensUsed += max(0, tokens)
        return max(0, directBedrockHourlyBudget - directBedrockBudgetTokensUsed)
    }

    private static func emitClauses(_ replyText: String, to onClause: ((String) -> Void)?) {
        guard let cb = onClause else { return }
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var buf = ""
        let delims: Set<Character> = [".", "!", "?", ";"]
        let chars = Array(trimmed)
        for i in 0..<chars.count {
            let ch = chars[i]
            buf.append(ch)
            let isNumDecimal = (ch == "." && i > 0 && chars[i - 1].isNumber && (i + 1) < chars.count && chars[i + 1].isNumber)
            if delims.contains(ch) && !isNumDecimal {
                let piece = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                buf = ""
                if !piece.isEmpty { cb(piece) }
            }
        }
        let tail = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { cb(tail) }
    }

    private static func buildCompactVisualStub(replyText: String, imageRole: String, hasRoi: Bool) -> String {
        let words = replyText.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.prefix(24)
        let snip = words.joined(separator: " ")
        let tag = hasRoi ? "CONTEXT+ROI" : (imageRole == "roi" ? "ROI" : "CONTEXT")
        return "[VISUAL_\(tag): \(snip.isEmpty ? "Frame inspected" : snip)]"
    }

    private func performDirectBedrockPOST(url: URL, headers: [String: String], payload: [String: Any]) throws -> (statusCode: Int, data: Data) {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              (host.hasSuffix(".amazonaws.com") || host.hasSuffix(".api.aws")) else {
            throw FieldScanCatalogError(code: "REDIRECT_BLOCKED", message: "Direct Bedrock client allows only official AWS HTTPS endpoints.", statusCode: 403)
        }
        lock.lock()
        httpsRequestsEmitted += 1
        lock.unlock()

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25.0
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let sema = DispatchSemaphore(value: 0)
        var outData: Data?
        var outHTTP: HTTPURLResponse?
        var outErr: Error?

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 24.0
        cfg.timeoutIntervalForResource = 30.0
        cfg.httpShouldSetCookies = false
        if let existingProtos = urlSession.configuration.protocolClasses {
            cfg.protocolClasses = existingProtos
        }
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { data, resp, err in
            outData = data
            outHTTP = resp as? HTTPURLResponse
            outErr = err
            sema.signal()
        }
        task.resume()
        let waited = sema.wait(timeout: .now() + 26.0)
        session.finishTasksAndInvalidate()
        if waited == .timedOut {
            task.cancel()
            throw FieldScanCatalogError(code: "NETWORK_UNREACHABLE", message: "Amazon Bedrock request timed out.", statusCode: 504)
        }
        if let err = outErr {
            throw FieldScanCatalogError(code: "NETWORK_UNREACHABLE", message: "Amazon Bedrock unreachable (\(err.localizedDescription)).", statusCode: 503)
        }
        guard let http = outHTTP else {
            throw FieldScanCatalogError(code: "NETWORK_UNREACHABLE", message: "No HTTP response from Amazon Bedrock.", statusCode: 503)
        }
        return (http.statusCode, outData ?? Data())
    }

    /// Direct HTTPS call from iPad to Amazon Bedrock (Converse or Mantle) using Keychain Bearer token.
    /// Zero remote Cloud server configuration required; enforces Prompt Caching, Native Strict Tool Calling,
    /// Ephemeral Visual Slot, Fast->Frontier Cascade, and 1-hour rolling token budget locally on iPad.
    public func invokeDirectAmazonBedrock(
        systemPrompt: String,
        cachedContext: String?,
        history: [[String: String]],
        userText: String,
        imageB64: String? = nil,
        imageRole: String = "context",
        roiImageB64: String? = nil,
        tools: [[String: Any]]? = nil,
        tier: String = "auto",
        maxTokens: Int = 320,
        temperature: Double = 0.2,
        onClause: ((String) -> Void)? = nil
    ) throws -> [String: Any] {
        let cfg = FieldScanRuntimeConfig.shared
        guard cfg.cloudAssistantEnabled else {
            throw FieldScanCatalogError(code: "ASSISTANT_DISABLED", message: "Hybrid Cloud AI is disabled.", statusCode: 409)
        }
        lock.lock()
        let tokenOpt = resolveDirectBedrockTokenUnlocked()
        lock.unlock()
        guard let apiKey = tokenOpt, !apiKey.isEmpty else {
            throw FieldScanCatalogError(code: "MISSING_BEDROCK_TOKEN", message: "No Amazon Bedrock token saved in iPad Keychain.", statusCode: 401)
        }
        _ = try checkAndReserveDirectBedrockBudget()

        let hasImage = (imageB64 != nil && !(imageB64!.isEmpty))
        let hasRoi = (roiImageB64 != nil && !(roiImageB64!.isEmpty))
        let (modelId, tierUsed) = selectDirectBedrockModel(tier: tier, userText: userText, hasImage: hasImage || hasRoi, hasRoi: hasRoi)
        let region = cfg.directBedrockRegion
        let dialect = cfg.directBedrockProvider
        let t0 = ProcessInfo.processInfo.systemUptime

        var imagesToSend: [String] = []
        if let img = imageB64, !img.isEmpty { imagesToSend.append(img) }
        if let roi = roiImageB64, !roi.isEmpty { imagesToSend.append(roi) }

        let result: [String: Any]
        if dialect == "bedrock_mantle" {
            result = try invokeDirectBedrockMantle(
                region: region,
                modelId: modelId,
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                cachedContext: cachedContext,
                history: history,
                userText: userText,
                imagesB64: imagesToSend,
                tools: tools,
                maxTokens: maxTokens,
                temperature: temperature,
                tierUsed: tierUsed,
                imageRole: imageRole,
                hasRoi: hasRoi,
                startUptime: t0
            )
        } else {
            result = try invokeDirectBedrockConverse(
                region: region,
                modelId: modelId,
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                cachedContext: cachedContext,
                history: history,
                userText: userText,
                imagesB64: imagesToSend,
                tools: tools,
                maxTokens: maxTokens,
                temperature: temperature,
                tierUsed: tierUsed,
                imageRole: imageRole,
                hasRoi: hasRoi,
                startUptime: t0
            )
        }

        lock.lock()
        lastContactUTC = FieldScanSessionEngine.utcNowISO()
        lock.unlock()
        recordAssistantTelemetry(from: result)
        if let txt = result["reply_text"] as? String, !txt.isEmpty {
            Self.emitClauses(txt, to: onClause)
        }
        return result
    }

    private static func isClaude5OrAdaptiveThinkingModel(_ modelId: String) -> Bool {
        let low = modelId.lowercased()
        return low.contains("claude-haiku-5")
            || low.contains("claude-sonnet-5")
            || low.contains("claude-opus-5")
            || low.contains("claude-fable-5")
            || low.contains("claude-opus-4-7")
            || low.contains("claude-opus-4-8")
    }

    private static func defaultClaude5ThinkingType(_ modelId: String) -> String? {
        let low = modelId.lowercased()
        if low.contains("claude-haiku-5") {
            return "disabled"
        }
        if low.contains("claude-sonnet-5") || low.contains("claude-opus-5") || low.contains("claude-fable-5") {
            return "between_tools"
        }
        return nil
    }

    private func invokeDirectBedrockConverse(
        region: String,
        modelId: String,
        apiKey: String,
        systemPrompt: String,
        cachedContext: String?,
        history: [[String: String]],
        userText: String,
        imagesB64: [String],
        tools: [[String: Any]]?,
        maxTokens: Int,
        temperature: Double,
        tierUsed: String,
        imageRole: String,
        hasRoi: Bool,
        startUptime: TimeInterval
    ) throws -> [String: Any] {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encodedModel = modelId.addingPercentEncoding(withAllowedCharacters: allowed) ?? modelId
        guard let url = URL(string: "https://bedrock-runtime.\(region).amazonaws.com/model/\(encodedModel)/converse") else {
            throw FieldScanCatalogError(code: "INVALID_MODEL", message: "Invalid Bedrock model ID", statusCode: 400)
        }

        var messages: [[String: Any]] = []
        for turn in history {
            let role = turn["role"] ?? ""
            let content = (turn["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if (role == "user" || role == "assistant") && !content.isEmpty {
                messages.append(["role": role, "content": [["text": content]]])
            }
        }
        var userBlocks: [[String: Any]] = []
        for b64 in imagesB64 {
            userBlocks.append(["image": ["format": "jpeg", "source": ["bytes": b64]]])
        }
        userBlocks.append(["text": userText])
        messages.append(["role": "user", "content": userBlocks])

        let isClaude5 = Self.isClaude5OrAdaptiveThinkingModel(modelId)

        func buildPayload(withCache: Bool, withTools: Bool, withTemperature: Bool, thinkingType: String?) -> [String: Any] {
            var infCfg: [String: Any] = ["maxTokens": maxTokens]
            if withTemperature {
                infCfg["temperature"] = temperature
            }
            var pl: [String: Any] = [
                "messages": messages,
                "inferenceConfig": infCfg,
            ]
            if let tType = thinkingType {
                pl["additionalModelRequestFields"] = ["thinking": ["type": tType]]
            }
            var sysBlocks: [[String: Any]] = []
            if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sysBlocks.append(["text": systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            if let ctx = cachedContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                sysBlocks.append(["text": ctx])
            }
            if !sysBlocks.isEmpty {
                if withCache { sysBlocks.append(["cachePoint": ["type": "default"]]) }
                pl["system"] = sysBlocks
            }
            if withTools, let tList = tools, !tList.isEmpty {
                var specs: [[String: Any]] = tList.compactMap { t in
                    guard let name = t["name"] as? String else { return nil }
                    let desc = (t["description"] as? String) ?? "Execute action \(name)"
                    let schema = (t["input_schema"] as? [String: Any]) ?? ["type": "object", "properties": [:]]
                    return ["toolSpec": ["name": name, "description": desc, "inputSchema": ["json": schema]]]
                }
                if withCache && !specs.isEmpty { specs.append(["cachePoint": ["type": "default"]]) }
                if !specs.isEmpty { pl["toolConfig"] = ["tools": specs] }
            }
            return pl
        }

        let headers = ["Authorization": "Bearer \(apiKey)", "Content-Type": "application/json"]
        var useCache = true
        var useTools = (tools != nil && !(tools!.isEmpty))
        var useTemp = !isClaude5
        var thinkingType = Self.defaultClaude5ThinkingType(modelId)
        var (code, data) = try performDirectBedrockPOST(
            url: url,
            headers: headers,
            payload: buildPayload(withCache: useCache, withTools: useTools, withTemperature: useTemp, thinkingType: thinkingType)
        )
        for _ in 0..<4 {
            guard code == 400 else { break }
            let errStr = (String(data: data, encoding: .utf8) ?? "").lowercased()
            var changed = false
            if useTemp && errStr.contains("temperature") {
                useTemp = false
                changed = true
            } else if thinkingType == "disabled" && errStr.contains("between_tools") {
                thinkingType = "between_tools"
                changed = true
            } else if thinkingType != nil && (errStr.contains("thinking") || errStr.contains("additionalmodelrequestfields")) {
                thinkingType = nil
                changed = true
            } else if useCache && errStr.contains("cache") {
                useCache = false
                changed = true
            } else if useTools && errStr.contains("tool") {
                useTools = false
                changed = true
            }
            if !changed { break }
            (code, data) = try performDirectBedrockPOST(
                url: url,
                headers: headers,
                payload: buildPayload(withCache: useCache, withTools: useTools, withTemperature: useTemp, thinkingType: thinkingType)
            )
        }
        guard code == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let snippet = String((String(data: data, encoding: .utf8) ?? "").prefix(220))
            lock.lock()
            assistantLastError = "BEDROCK_HTTP_\(code)"
            lock.unlock()
            throw FieldScanCatalogError(code: code == 401 || code == 403 ? "HTTP_UNAUTHORIZED" : "BEDROCK_ERROR", message: "Amazon Bedrock HTTP \(code): \(snippet)", statusCode: code)
        }

        let output = (json["output"] as? [String: Any]) ?? [:]
        let msg = (output["message"] as? [String: Any]) ?? [:]
        let blocks = (msg["content"] as? [[String: Any]]) ?? []
        var textParts: [String] = []
        var toolCalls: [[String: Any]] = []
        for b in blocks {
            if let t = b["text"] as? String { textParts.append(t) }
            if let tu = b["toolUse"] as? [String: Any], let name = tu["name"] as? String {
                toolCalls.append([
                    "id": (tu["toolUseId"] as? String) ?? "call_\(toolCalls.count + 1)",
                    "name": name,
                    "arguments": (tu["input"] as? [String: Any]) ?? [:],
                ])
            }
        }
        let replyText = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let uRaw = (json["usage"] as? [String: Any]) ?? [:]
        let inTok = (uRaw["inputTokens"] as? Int) ?? (uRaw["inputTokens"] as? NSNumber)?.intValue ?? 0
        let outTok = (uRaw["outputTokens"] as? Int) ?? (uRaw["outputTokens"] as? NSNumber)?.intValue ?? 0
        let cachedTok = (uRaw["cacheReadInputTokens"] as? Int) ?? (uRaw["cacheReadInputTokens"] as? NSNumber)?.intValue ?? 0
        let cacheCreate = (uRaw["cacheWriteInputTokens"] as? Int) ?? (uRaw["cacheWriteInputTokens"] as? NSNumber)?.intValue ?? 0
        let totTok = (uRaw["totalTokens"] as? Int) ?? (inTok + outTok + cachedTok + cacheCreate)
        let remBudget = consumeDirectBedrockBudget(tokens: totTok)
        let latencyMs = max(1, Int(((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0).rounded()))

        var out: [String: Any] = [
            "reply_text": replyText,
            "model": modelId,
            "provider": "direct_bedrock_converse",
            "tier_used": tierUsed,
            "tool_calls": toolCalls,
            "usage": [
                "prompt_tokens": inTok,
                "completion_tokens": outTok,
                "total_tokens": totTok,
                "cached_tokens": cachedTok,
                "cache_creation_tokens": cacheCreate,
            ],
            "cached_tokens": cachedTok,
            "cache_creation_tokens": cacheCreate,
            "budget_remaining_tokens": remBudget,
            "latency_ms": latencyMs,
        ]
        if !imagesB64.isEmpty {
            out["visual_summary_stub"] = Self.buildCompactVisualStub(replyText: replyText, imageRole: imageRole, hasRoi: hasRoi)
        }
        return out
    }

    private func invokeDirectBedrockMantle(
        region: String,
        modelId: String,
        apiKey: String,
        systemPrompt: String,
        cachedContext: String?,
        history: [[String: String]],
        userText: String,
        imagesB64: [String],
        tools: [[String: Any]]?,
        maxTokens: Int,
        temperature: Double,
        tierUsed: String,
        imageRole: String,
        hasRoi: Bool,
        startUptime: TimeInterval
    ) throws -> [String: Any] {
        let isAnthropic = modelId.lowercased().contains("anthropic.")
        let urlStr = isAnthropic
            ? "https://bedrock-mantle.\(region).api.aws/anthropic/v1/messages"
            : "https://bedrock-mantle.\(region).api.aws/v1/chat/completions"
        guard let url = URL(string: urlStr) else {
            throw FieldScanCatalogError(code: "INVALID_MODEL", message: "Invalid Bedrock Mantle URL", statusCode: 400)
        }

        if isAnthropic {
            var msgs: [[String: Any]] = []
            for turn in history {
                let r = turn["role"] ?? ""
                let c = (turn["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if (r == "user" || r == "assistant") && !c.isEmpty {
                    msgs.append(["role": r, "content": c])
                }
            }
            var contentBlocks: [[String: Any]] = imagesB64.map { b64 in
                ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": b64]]
            }
            contentBlocks.append(["type": "text", "text": userText])
            msgs.append(["role": "user", "content": contentBlocks])

            let isClaude5 = Self.isClaude5OrAdaptiveThinkingModel(modelId)
            func buildAnthropic(withCache: Bool, withTemperature: Bool, thinkingType: String?) -> [String: Any] {
                var pl: [String: Any] = ["model": modelId, "max_tokens": maxTokens, "messages": msgs]
                if withTemperature { pl["temperature"] = temperature }
                if let tType = thinkingType { pl["thinking"] = ["type": tType] }
                var sysBlocks: [[String: Any]] = []
                if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sysBlocks.append(["type": "text", "text": systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)])
                }
                if let ctx = cachedContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                    sysBlocks.append(["type": "text", "text": ctx])
                }
                if !sysBlocks.isEmpty {
                    if withCache { sysBlocks[sysBlocks.count - 1]["cache_control"] = ["type": "ephemeral"] }
                    pl["system"] = sysBlocks
                }
                if let tList = tools, !tList.isEmpty {
                    var defs: [[String: Any]] = tList.compactMap { t in
                        guard let name = t["name"] as? String else { return nil }
                        return ["name": name, "description": (t["description"] as? String) ?? "", "input_schema": (t["input_schema"] as? [String: Any]) ?? ["type": "object", "properties": [:]]]
                    }
                    if withCache && !defs.isEmpty { defs[defs.count - 1]["cache_control"] = ["type": "ephemeral"] }
                    if !defs.isEmpty { pl["tools"] = defs }
                }
                return pl
            }

            let headers = ["Authorization": "Bearer \(apiKey)", "anthropic-version": "2023-06-01", "Content-Type": "application/json"]
            var useCache = true
            var useTemp = !isClaude5
            var thinkingType = Self.defaultClaude5ThinkingType(modelId)
            var (code, data) = try performDirectBedrockPOST(
                url: url,
                headers: headers,
                payload: buildAnthropic(withCache: useCache, withTemperature: useTemp, thinkingType: thinkingType)
            )
            for _ in 0..<4 {
                guard code == 400 else { break }
                let errLow = (String(data: data, encoding: .utf8) ?? "").lowercased()
                var changed = false
                if useTemp && errLow.contains("temperature") {
                    useTemp = false
                    changed = true
                } else if thinkingType == "disabled" && errLow.contains("between_tools") {
                    thinkingType = "between_tools"
                    changed = true
                } else if thinkingType != nil && errLow.contains("thinking") {
                    thinkingType = nil
                    changed = true
                } else if useCache && errLow.contains("cache_control") {
                    useCache = false
                    changed = true
                }
                if !changed { break }
                (code, data) = try performDirectBedrockPOST(
                    url: url,
                    headers: headers,
                    payload: buildAnthropic(withCache: useCache, withTemperature: useTemp, thinkingType: thinkingType)
                )
            }
            guard code == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                let snippet = String((String(data: data, encoding: .utf8) ?? "").prefix(220))
                throw FieldScanCatalogError(code: code == 401 || code == 403 ? "HTTP_UNAUTHORIZED" : "BEDROCK_ERROR", message: "Bedrock Mantle Anthropic HTTP \(code): \(snippet)", statusCode: code)
            }
            let blocks = (json["content"] as? [[String: Any]]) ?? []
            let replyText = blocks.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            var toolCalls: [[String: Any]] = []
            for b in blocks where (b["type"] as? String) == "tool_use" {
                if let name = b["name"] as? String {
                    toolCalls.append(["id": (b["id"] as? String) ?? "call_\(toolCalls.count + 1)", "name": name, "arguments": (b["input"] as? [String: Any]) ?? [:]])
                }
            }
            let uRaw = (json["usage"] as? [String: Any]) ?? [:]
            let inTok = (uRaw["input_tokens"] as? Int) ?? 0
            let outTok = (uRaw["output_tokens"] as? Int) ?? 0
            let cRead = (uRaw["cache_read_input_tokens"] as? Int) ?? 0
            let cWrite = (uRaw["cache_creation_input_tokens"] as? Int) ?? 0
            let totTok = inTok + outTok + cRead + cWrite
            let remBudget = consumeDirectBedrockBudget(tokens: totTok)
            let latencyMs = max(1, Int(((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0).rounded()))
            var out: [String: Any] = [
                "reply_text": replyText,
                "model": (json["model"] as? String) ?? modelId,
                "provider": "direct_bedrock_mantle_anthropic",
                "tier_used": tierUsed,
                "tool_calls": toolCalls,
                "usage": ["prompt_tokens": inTok, "completion_tokens": outTok, "total_tokens": totTok, "cached_tokens": cRead, "cache_creation_tokens": cWrite],
                "cached_tokens": cRead,
                "cache_creation_tokens": cWrite,
                "budget_remaining_tokens": remBudget,
                "latency_ms": latencyMs,
            ]
            if !imagesB64.isEmpty {
                out["visual_summary_stub"] = Self.buildCompactVisualStub(replyText: replyText, imageRole: imageRole, hasRoi: hasRoi)
            }
            return out
        }

        // OpenAI-compatible Bedrock Mantle models (e.g. Kimi K2.5, Mistral, Qwen)
        var fullSys = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ctx = cachedContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
            fullSys = (fullSys + "\n\n" + ctx).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var msgs: [[String: Any]] = []
        if !fullSys.isEmpty { msgs.append(["role": "system", "content": fullSys]) }
        for turn in history {
            let r = turn["role"] ?? ""
            let c = (turn["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if (r == "user" || r == "assistant") && !c.isEmpty { msgs.append(["role": r, "content": c]) }
        }
        if imagesB64.isEmpty {
            msgs.append(["role": "user", "content": userText])
        } else {
            var uBlocks: [[String: Any]] = [["type": "text", "text": userText]]
            for b64 in imagesB64 { uBlocks.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]]) }
            msgs.append(["role": "user", "content": uBlocks])
        }
        var pl: [String: Any] = ["model": modelId, "messages": msgs, "temperature": temperature, "max_tokens": maxTokens]
        if let tList = tools, !tList.isEmpty {
            pl["tools"] = tList.compactMap { t -> [String: Any]? in
                guard let name = t["name"] as? String else { return nil }
                return ["type": "function", "function": ["name": name, "description": (t["description"] as? String) ?? "", "parameters": (t["input_schema"] as? [String: Any]) ?? ["type": "object", "properties": [:]]]]
            }
            pl["tool_choice"] = "auto"
        }
        let headers = ["Authorization": "Bearer \(apiKey)", "Content-Type": "application/json"]
        let (code, data) = try performDirectBedrockPOST(url: url, headers: headers, payload: pl)
        guard code == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any] else {
            let snippet = String((String(data: data, encoding: .utf8) ?? "").prefix(220))
            throw FieldScanCatalogError(code: code == 401 || code == 403 ? "HTTP_UNAUTHORIZED" : "BEDROCK_ERROR", message: "Bedrock Mantle HTTP \(code): \(snippet)", statusCode: code)
        }
        let replyText = ((msg["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var toolCalls: [[String: Any]] = []
        for rawTc in (msg["tool_calls"] as? [[String: Any]]) ?? [] {
            let fn = (rawTc["function"] as? [String: Any]) ?? [:]
            guard let name = fn["name"] as? String, !name.isEmpty else { continue }
            var argsObj: [String: Any] = [:]
            if let aStr = fn["arguments"] as? String, let aData = aStr.data(using: .utf8),
               let dec = (try? JSONSerialization.jsonObject(with: aData)) as? [String: Any] {
                argsObj = dec
            } else if let aDict = fn["arguments"] as? [String: Any] {
                argsObj = aDict
            }
            toolCalls.append(["id": (rawTc["id"] as? String) ?? "call_\(toolCalls.count + 1)", "name": name, "arguments": argsObj])
        }
        let uRaw = (json["usage"] as? [String: Any]) ?? [:]
        let inTok = (uRaw["prompt_tokens"] as? Int) ?? 0
        let outTok = (uRaw["completion_tokens"] as? Int) ?? 0
        let totTok = (uRaw["total_tokens"] as? Int) ?? (inTok + outTok)
        let remBudget = consumeDirectBedrockBudget(tokens: totTok)
        let latencyMs = max(1, Int(((ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0).rounded()))
        var out: [String: Any] = [
            "reply_text": replyText,
            "model": (json["model"] as? String) ?? modelId,
            "provider": "direct_bedrock_mantle",
            "tier_used": tierUsed,
            "tool_calls": toolCalls,
            "usage": ["prompt_tokens": inTok, "completion_tokens": outTok, "total_tokens": totTok],
            "cached_tokens": 0,
            "cache_creation_tokens": 0,
            "budget_remaining_tokens": remBudget,
            "latency_ms": latencyMs,
        ]
        if !imagesB64.isEmpty {
            out["visual_summary_stub"] = Self.buildCompactVisualStub(replyText: replyText, imageRole: imageRole, hasRoi: hasRoi)
        }
        return out
    }
}
