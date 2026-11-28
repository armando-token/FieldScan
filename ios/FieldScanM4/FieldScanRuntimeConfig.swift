import Foundation
import Darwin

/// Central runtime configuration, configurable bench endpoints, and memory telemetry for FieldScan CAD v2.1 on iPad Air M4 (12 GB RAM).
public enum FieldScanEndpointMode: String, CaseIterable {
    case embeddedLocal = "embedded_local"
    case usbTetherSecure = "usb_tether_https"
    case usbTetherHTTP = "usb_tether_http"
    case lanWorkstation = "lan_workstation"
    case bundledOfflineStudio = "bundled_offline_studio"
    case customEndpoint = "custom_endpoint"

    public var displayTitle: String {
        switch self {
        case .embeddedLocal:
            return "iPad Local · Autonomous Bench (127.0.0.1:8088)"
        case .usbTetherSecure:
            return "Mac Mini Assisted · USB-C HTTPS"
        case .usbTetherHTTP:
            return "Mac Mini Assisted · USB-C HTTP"
        case .lanWorkstation:
            return "Mac Mini Assisted · LAN Bench"
        case .bundledOfflineStudio:
            return "Bundled Offline 3D & Manual"
        case .customEndpoint:
            return "Configured Assisted Endpoint"
        }
    }

    public var isMacAssisted: Bool {
        switch self {
        case .usbTetherSecure, .usbTetherHTTP, .lanWorkstation, .customEndpoint:
            return true
        case .embeddedLocal, .bundledOfflineStudio:
            return false
        }
    }
}

public struct FieldScanMemoryTelemetry: Codable {
    public let physicalMemoryBytes: UInt64
    public let physicalMemoryGB: Double
    public let availableMemoryBytes: UInt64
    public let availableMemoryGB: Double
    public let usedMemoryEstimateGB: Double
    public let increasedMemoryLimitActive: Bool
    public let deviceArchitecture: String

    public func toDictionary() -> [String: Any] {
        return [
            "physical_memory_bytes": physicalMemoryBytes,
            "physical_memory_gb": (physicalMemoryGB * 100).rounded() / 100,
            "available_memory_bytes": availableMemoryBytes,
            "available_memory_gb": (availableMemoryGB * 100).rounded() / 100,
            "used_memory_estimate_gb": (usedMemoryEstimateGB * 100).rounded() / 100,
            "increased_memory_limit_active": increasedMemoryLimitActive,
            "device_architecture": deviceArchitecture,
        ]
    }
}

public final class FieldScanRuntimeConfig {
    public static let shared = FieldScanRuntimeConfig()

    public static let defaultPusrAPHost = "10.10.100.254"
    public static let alternatePusrAPHost = "192.168.0.7"
    public static let defaultPusrPort = 502

    private let defaults = UserDefaults.standard
    private let kPusrHost = "fieldscan.pusr.host"
    private let kPusrPort = "fieldscan.pusr.port"
    private let kPusrTopology = "fieldscan.pusr.topology"
    private let kMacTetherHost = "fieldscan.mac.tether_host"
    private let kMacTetherHTTPSPort = "fieldscan.mac.https_port"
    private let kMacTetherHTTPPort = "fieldscan.mac.http_port"
    private let kPinnedTLSFingerprint = "fieldscan.tls.pinned_sha256"
    private let kCloudCatalogBaseURL = "fieldscan.cloud.base_url"
    private let kCloudCatalogSyncEnabled = "fieldscan.cloud.sync_enabled"
    private let kCloudAssistantEnabled = "fieldscan.cloud.assistant_enabled"
    private let kCloudAssistantTier = "fieldscan.cloud.assistant_tier"
    private let kCloudAssistantStreaming = "fieldscan.cloud.assistant_streaming"
    private let kCloudAssistantTransport = "fieldscan.cloud.assistant_transport"
    private let kDirectBedrockProvider = "fieldscan.bedrock.direct_provider"
    private let kDirectBedrockRegion = "fieldscan.bedrock.direct_region"
    private let kDirectBedrockFastModel = "fieldscan.bedrock.direct_fast_model"
    private let kDirectBedrockFrontierModel = "fieldscan.bedrock.direct_frontier_model"

    public let bundleIdentifier = "com.fieldscan.tht02.ipadm4"
    public let localBackendURL = URL(string: "http://127.0.0.1:8088")!
    public let localVisionLlamaURL = URL(string: "http://127.0.0.1:8091")!
    public let localAudioLlamaURL = URL(string: "http://127.0.0.1:8092")!

    // Configurable bench endpoints (never treated as hardcoded Mac identity; `Phase 6.2`)
    public var pusrGatewayHost: String {
        get { defaults.string(forKey: kPusrHost) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kPusrHost) }
    }

    public var pusrGatewayPort: Int {
        get {
            let p = defaults.integer(forKey: kPusrPort)
            return p > 0 ? p : Self.defaultPusrPort
        }
        set { defaults.set(newValue, forKey: kPusrPort) }
    }

    /// Preferred PUSR link topology (`ap_direct` primary for field no-router use; `sta_lan` optional secondary for lab/router use).
    public var pusrGatewayTopology: String {
        get {
            let raw = (defaults.string(forKey: kPusrTopology) ?? "ap_direct").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return raw == "sta_lan" ? "sta_lan" : "ap_direct"
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            defaults.set(clean == "sta_lan" ? "sta_lan" : "ap_direct", forKey: kPusrTopology)
        }
    }

    public var macTetherHost: String {
        get { defaults.string(forKey: kMacTetherHost) ?? "armandos-mac-mini.local" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kMacTetherHost) }
    }

    public var macHTTPSPort: Int {
        get {
            let p = defaults.integer(forKey: kMacTetherHTTPSPort)
            return p > 0 ? p : 8443
        }
        set { defaults.set(newValue, forKey: kMacTetherHTTPSPort) }
    }

    public var macHTTPPort: Int {
        get {
            let p = defaults.integer(forKey: kMacTetherHTTPPort)
            return p > 0 ? p : 8088
        }
        set { defaults.set(newValue, forKey: kMacTetherHTTPPort) }
    }

    public var pinnedTLSFingerprintSHA256: String? {
        get { defaults.string(forKey: kPinnedTLSFingerprint) }
        set { defaults.set(newValue, forKey: kPinnedTLSFingerprint) }
    }

    /// Cloud Catalog HTTPS URL (accessed exclusively by `FieldScanCatalogClient`, NEVER trusted as a WKWebView HMI origin).
    public var cloudCatalogBaseURL: String {
        get {
            let stored = (defaults.string(forKey: kCloudCatalogBaseURL) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return stored.isEmpty ? FieldScanCatalogContract.defaultPilotCloudBaseURL : stored
        }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kCloudCatalogBaseURL) }
    }

    /// Separate preference for Cloud Catalog synchronization; defaults to `false` so startup is 100% offline (`M4-BASE-01`).
    public var cloudCatalogSyncEnabled: Bool {
        get { defaults.bool(forKey: kCloudCatalogSyncEnabled) }
        set { defaults.set(newValue, forKey: kCloudCatalogSyncEnabled) }
    }

    /// Opt-in Hybrid Cloud AI assistant (Amazon Bedrock / Anthropic Claude over HTTPS SSE; Option A local voice on iPad).
    /// Defaults to `false` on fresh install so cold startup remains 100% air-gapped (`M4-BASE-01`).
    public var cloudAssistantEnabled: Bool {
        get { defaults.bool(forKey: kCloudAssistantEnabled) }
        set { defaults.set(newValue, forKey: kCloudAssistantEnabled) }
    }

    /// Cascade tier preference (`auto` | `fast` | `frontier`). Defaults to `auto` (Fast ~85%, Frontier ~15% on visual ROI/faults).
    public var cloudAssistantTier: String {
        get {
            let raw = (defaults.string(forKey: kCloudAssistantTier) ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (raw == "fast" || raw == "frontier") ? raw : "auto"
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            defaults.set((clean == "fast" || clean == "frontier") ? clean : "auto", forKey: kCloudAssistantTier)
        }
    }

    /// Enables incremental clause-by-clause SSE streaming for sub-second local Option A TTS start.
    public var cloudAssistantStreamingEnabled: Bool {
        get {
            if defaults.object(forKey: kCloudAssistantStreaming) == nil { return true }
            return defaults.bool(forKey: kCloudAssistantStreaming)
        }
        set { defaults.set(newValue, forKey: kCloudAssistantStreaming) }
    }

    /// Transport mode for Hybrid Cloud AI: `"direct_bedrock"` (iPad Keychain -> Amazon Bedrock directly for testing)
    /// or `"cloud_proxy"` (via FieldScan Cloud FastAPI proxy for production fleets).
    public var cloudAssistantTransport: String {
        get {
            let raw = (defaults.string(forKey: kCloudAssistantTransport) ?? "direct_bedrock").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return raw == "cloud_proxy" ? "cloud_proxy" : "direct_bedrock"
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            defaults.set(clean == "cloud_proxy" ? "cloud_proxy" : "direct_bedrock", forKey: kCloudAssistantTransport)
        }
    }

    /// Direct Bedrock API dialect: `"bedrock"` (Converse API) or `"bedrock_mantle"` (Mantle Anthropic/OpenAI SSE).
    public var directBedrockProvider: String {
        get {
            let raw = (defaults.string(forKey: kDirectBedrockProvider) ?? "bedrock").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return raw == "bedrock_mantle" ? "bedrock_mantle" : "bedrock"
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            defaults.set(clean == "bedrock_mantle" ? "bedrock_mantle" : "bedrock", forKey: kDirectBedrockProvider)
        }
    }

    /// AWS region for Direct Bedrock mode (validated lowercase AWS region, e.g. `us-east-1`).
    public var directBedrockRegion: String {
        get {
            let raw = (defaults.string(forKey: kDirectBedrockRegion) ?? "us-east-1").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return raw.range(of: "^[a-z]{2}(?:-[a-z]+)+-\\d+$", options: .regularExpression) != nil ? raw : "us-east-1"
        }
        set {
            let clean = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if clean.range(of: "^[a-z]{2}(?:-[a-z]+)+-\\d+$", options: .regularExpression) != nil {
                defaults.set(clean, forKey: kDirectBedrockRegion)
            }
        }
    }

    /// Fast tier model on Amazon Bedrock (~85% of Cloud turns). Default: Anthropic Claude Haiku 5.5 on Bedrock.
    public var directBedrockFastModel: String {
        get {
            let raw = (defaults.string(forKey: kDirectBedrockFastModel) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? "us.anthropic.claude-haiku-5-5" : raw
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kDirectBedrockFastModel)
        }
    }

    /// Optional Frontier escalation model on Amazon Bedrock (~15% complex visual ROI turns; same Bedrock token).
    public var directBedrockFrontierModel: String {
        get {
            return (defaults.string(forKey: kDirectBedrockFrontierModel) ?? "us.anthropic.claude-sonnet-5-5")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: kDirectBedrockFrontierModel)
        }
    }

    /// Minimum physical RAM (GB) required before launching an in-process 3.8 GB GGUF `llama.cpp` server.
    /// iPhone 13 Pro Max (6 GB RAM) stays strictly below this threshold so iOS jetsam never terminates the app.
    public static let minimumRamGBForLocalLlama: Double = 8.5

    /// True when running on a compact memory device (e.g., iPhone 6 GB RAM) that must never allocate local GGUF weights.
    public var isLowRamDeviceForLocalLlama: Bool {
        let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        return physicalGB < Self.minimumRamGBForLocalLlama
    }

    /// Unloads in-process `llama.cpp` on `< 8.5 GB` RAM devices (iPhone) or when Hybrid Cloud AI is active
    /// to free ~3.8 GB RAM and 100% of the Metal GPU for 60 FPS Three.js and Kokoro-82M CoreML ANE speech.
    public var shouldLaunchLocalLlamaInProcess: Bool {
        if isLowRamDeviceForLocalLlama {
            return false
        }
        if cloudAssistantEnabled && (cloudCatalogSyncEnabled || cloudAssistantTransport == "direct_bedrock") {
            return false
        }
        return true
    }

    public var usbTetherHTTPSURL: URL {
        return URL(string: "https://\(macTetherHost):\(macHTTPSPort)") ?? localBackendURL
    }

    public var usbTetherHTTPURL: URL {
        return URL(string: "http://\(macTetherHost):\(macHTTPPort)") ?? localBackendURL
    }

    public var usbModbusBridgeHost: String {
        return macTetherHost
    }

    public let usbModbusBridgePort = 5502
    public let lanWorkstationURL = URL(string: "http://armandos-mac-mini.local:8088")!

    public let qwenModelFilename = "Qwen3VL-4B-Instruct-Q4_K_M.gguf"
    public let qwenMmprojFilename = "mmproj-Qwen3VL-4B-Instruct-Q8_0.gguf"
    public let omniModelFilename = "LFM3-Omni-2B-Q4_0.gguf"
    public let omniMmprojFilename = "mmproj-LFM3-Omni-2B-Q4_0.gguf"
    public let omniQ8ModelFilename = "LFM3-Omni-2B-Q8_0.gguf"
    public let omniQ8MmprojFilename = "mmproj-LFM3-Omni-2B-Q8_0.gguf"
    public let visionModelFilename = "LFM3-VL-2B-QAD-Q4_0.gguf"
    public let visionMmprojFilename = "mmproj-LFM3-VL-2B-Q8_0.gguf"
    public let audioModelFilename = "LFM3-Audio-2B-Q4_0.gguf"
    public let audioMmprojFilename = "mmproj-LFM3-Audio-2B-Q4_0.gguf"
    public let piperVoiceFilename = "en_US-lessac-medium.onnx"

    public var currentMode: FieldScanEndpointMode = .embeddedLocal
    public var activeEndpointURL: URL = URL(string: "http://127.0.0.1:8088")!

    private init() {}

    /// Returns trusted WebView hosts strictly allowed to access native bridges (`OFF-05`, `M4-WAN-06`).
    public func isTrustedHMIHost(_ rawHost: String?) -> Bool {
        guard let h = rawHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !h.isEmpty else {
            return true // local `file://` bundle URLs have empty host
        }
        // Never grant native WebView bridge privileges to the external Cloud Catalog origin (`M4-WAN-06`)
        if let cloudHost = URL(string: cloudCatalogBaseURL)?.host?.lowercased(), !cloudHost.isEmpty, h == cloudHost {
            return false
        }
        if h == "127.0.0.1" || h == "localhost" || h == "::1" {
            return true
        }
        if currentMode.isMacAssisted {
            let configuredMac = macTetherHost.lowercased()
            let activeHost = activeEndpointURL.host?.lowercased() ?? ""
            if h == configuredMac || (!activeHost.isEmpty && h == activeHost) {
                return true
            }
        }
        return false
    }

    /// Queries physical RAM (12 GB on iPad Air M4) and current process head-room via `os_proc_available_memory()`.
    public func sampleMemoryTelemetry() -> FieldScanMemoryTelemetry {
        let physicalBytes = ProcessInfo.processInfo.physicalMemory
        let physicalGB = Double(physicalBytes) / 1_073_741_824.0

        var availBytes: UInt64 = 0
        #if os(iOS) || os(tvOS) || os(watchOS)
        availBytes = UInt64(os_proc_available_memory())
        #endif
        if availBytes == 0 {
            availBytes = UInt64(Double(physicalBytes) * 0.72)
        }

        let availGB = Double(availBytes) / 1_073_741_824.0
        let usedGB = max(0.0, physicalGB - availGB)
        let increasedLimit = availGB > 4.5 || physicalGB >= 11.0

        let archLabel = physicalGB >= 9.0 ? "arm64-apple-m4-metal3" : "arm64-apple-ios-metal3"
        return FieldScanMemoryTelemetry(
            physicalMemoryBytes: physicalBytes,
            physicalMemoryGB: physicalGB,
            availableMemoryBytes: availBytes,
            availableMemoryGB: availGB,
            usedMemoryEstimateGB: usedGB,
            increasedMemoryLimitActive: increasedLimit,
            deviceArchitecture: archLabel
        )
    }

    public var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    public func prepareSharedDirectories() {
        let fm = FileManager.default
        let modelsDir = documentsDirectory.appendingPathComponent("vendor/models", isDirectory: true)
        let piperDir = documentsDirectory.appendingPathComponent("vendor/piper", isDirectory: true)
        let exportsDir = documentsDirectory.appendingPathComponent("exports", isDirectory: true)

        for dir in [modelsDir, piperDir, exportsDir] {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
    }
}
