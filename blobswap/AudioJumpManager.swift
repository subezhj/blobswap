//
//  AudioJumpManager.swift
//  blobswap
//
//  Zero-XPC fast-path reader for AudioJumpHelper.dylib (< 0.2ms on foreground).
//

import AVFAudio
import Combine
import Foundation
import Security
import UIKit

struct AudioAppRecord: Codable, Identifiable, Equatable {
    let scheme: String
    let bundleId: String
    let name: String
    let ts: Double

    var id: String { scheme.lowercased() }
}

private struct AudioJumpPayload: Codable {
    let current: AudioAppRecord?
    let recent: [AudioAppRecord]
}

@MainActor
final class AudioJumpManager: ObservableObject {
    static let shared = AudioJumpManager()

    private let storageKey = "com.blobswap.audiojump.state"
    private let keychainService = "com.blobswap.audiojump"
    private let keychainAccount = "state"
    private let customAppsKey = "com.blobswap.audiojump.customApps"
    private let cachedAppGroupKey = "com.blobswap.audiojump.cachedAppGroupID"
    private let cachedKeychainGroupKey = "com.blobswap.audiojump.cachedKeychainGroup"

    @Published var autoJumpEnabled: Bool {
        didSet { UserDefaults.standard.set(autoJumpEnabled, forKey: "aj_autoJumpEnabled") }
    }

    @Published var jumpWhenPaused: Bool {
        didSet { UserDefaults.standard.set(jumpWhenPaused, forKey: "aj_jumpWhenPaused") }
    }

    @Published private(set) var currentApp: AudioAppRecord?
    @Published private(set) var recentApps: [AudioAppRecord] = []
    @Published private(set) var customApps: [AudioAppRecord] = []
    @Published private(set) var appGroupID: String?
    @Published private(set) var keychainGroup: String?
    @Published private(set) var isOtherAudioPlaying: Bool = false

    @Published private(set) var isRedirecting: Bool = false
    @Published private(set) var redirectingTargetName: String = ""

    private var cachedFileURL: URL?
    private var lastRedirectTime: Date = .distantPast
    private let redirectCooldown: TimeInterval = 2.5

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "aj_autoJumpEnabled") == nil {
            self.autoJumpEnabled = true
        } else {
            self.autoJumpEnabled = defaults.bool(forKey: "aj_autoJumpEnabled")
        }
        self.jumpWhenPaused = defaults.bool(forKey: "aj_jumpWhenPaused")

        loadOrDetectSharedChannels()
        loadCustomApps()

        // Fast-path read (< 0.1ms local file only; never hit Keychain or AVAudioSession in init)
        if let fastPayload = readPayloadFromAppGroupFileOnly() {
            currentApp = fastPayload.current
            recentApps = fastPayload.recent
        }
        if autoJumpEnabled, let target = currentApp ?? allQuickJumpApps.first {
            // Pre-arm clean transition surface on cold launch
            isRedirecting = true
            redirectingTargetName = target.name
        }
    }

    var allQuickJumpApps: [AudioAppRecord] {
        var result: [AudioAppRecord] = []
        var seen = Set<String>()

        for app in recentApps + customApps {
            let key = app.scheme.lowercased()
            if !seen.contains(key) {
                seen.insert(key)
                result.append(app)
            }
        }
        return result
    }

    var channelSummary: String {
        if let appGroupID, cachedFileURL != nil {
            return "AppGroup 文件直连: \(appGroupID)"
        }
        if let keychainGroup {
            return "Keychain: \(keychainGroup)"
        }
        return "未检测到共享通道（请使用自签证书签名）"
    }

    /// Called once when scenePhase becomes .active
    func handleBecomeActive() {
        // 1. Read shared payload (fast local file first; only touch Keychain if no AppGroup file!)
        refreshFast()

        guard autoJumpEnabled else {
            isRedirecting = false
            return
        }

        let now = Date()
        // 2.5 秒内连续打开两次则停留在 hotd0g
        if now.timeIntervalSince(lastRedirectTime) < redirectCooldown {
            isRedirecting = false
            return
        }

        guard let target = currentApp ?? allQuickJumpApps.first else {
            isRedirecting = false
            return
        }

        // Single AVAudioSession check per foreground
        let playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
        isOtherAudioPlaying = playing

        let isRecentEnough = (now.timeIntervalSince1970 - target.ts) < 1800
        guard playing || (jumpWhenPaused && (target.ts == 0 || isRecentEnough)) else {
            isRedirecting = false
            return
        }

        lastRedirectTime = now
        isRedirecting = true
        redirectingTargetName = target.name

        let formatted = target.scheme.contains("://") ? target.scheme : "\(target.scheme)://"
        guard let url = URL(string: formatted) else {
            isRedirecting = false
            return
        }

        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            Task { @MainActor in
                if !success {
                    self?.isRedirecting = false
                }
            }
        }
    }

    func handleDidEnterBackground() {
        isRedirecting = false
    }

    func refresh() {
        isOtherAudioPlaying = AVAudioSession.sharedInstance().isOtherAudioPlaying
        refreshFast()
    }

    private func refreshFast() {
        // Fast path: App Group file (< 0.1ms, zero XPC). Skip Keychain completely when App Group works!
        if let filePayload = readPayloadFromAppGroupFileOnly() {
            currentApp = filePayload.current
            recentApps = filePayload.recent
            return
        }

        // Fallback only when App Group container is unavailable
        if let kcPayload = readPayloadFromKeychain() {
            currentApp = kcPayload.current
            recentApps = kcPayload.recent
        }
    }

    func openApp(_ record: AudioAppRecord) {
        let formatted = record.scheme.contains("://") ? record.scheme : "\(record.scheme)://"
        guard let url = URL(string: formatted) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    func addCustomApp(name: String, rawScheme: String) {
        let trimmedScheme = rawScheme.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedScheme.isEmpty else { return }
        let formatted = trimmedScheme.contains("://") ? trimmedScheme : "\(trimmedScheme)://"
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = AudioAppRecord(
            scheme: formatted,
            bundleId: "custom",
            name: displayName.isEmpty ? formatted : displayName,
            ts: 0
        )

        customApps.removeAll { $0.scheme.lowercased() == formatted.lowercased() }
        customApps.insert(record, at: 0)
        saveCustomApps()
    }

    func removeCustomApp(_ record: AudioAppRecord) {
        customApps.removeAll { $0.scheme.lowercased() == record.scheme.lowercased() }
        saveCustomApps()
    }

    // MARK: - Provisioning Profile Auto-Detection (Cached to avoid repeated disk/XML parse)

    private func loadOrDetectSharedChannels() {
        let defaults = UserDefaults.standard
        if let savedAG = defaults.string(forKey: cachedAppGroupKey), !savedAG.isEmpty {
            appGroupID = savedAG
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: savedAG) {
                cachedFileURL = container.appendingPathComponent("audiojump.json")
            }
        }
        if let savedKC = defaults.string(forKey: cachedKeychainGroupKey), !savedKC.isEmpty {
            keychainGroup = savedKC
        }

        if cachedFileURL != nil || keychainGroup != nil {
            return
        }

        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let rawData = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let startRange = rawData.range(of: Data("<plist".utf8)),
              let endRange = rawData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<rawData.endIndex)
        else {
            return
        }

        let plistData = rawData.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else {
            return
        }

        if let groups = entitlements["com.apple.security.application-groups"] as? [String] {
            for group in groups where !group.isEmpty && !group.contains("*") {
                if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                    appGroupID = group
                    cachedFileURL = container.appendingPathComponent("audiojump.json")
                    defaults.set(group, forKey: cachedAppGroupKey)
                    break
                }
            }
        }

        if let kcGroups = entitlements["keychain-access-groups"] as? [String],
           let first = kcGroups.first(where: { !$0.isEmpty }) {
            let resolved = first.hasSuffix(".*")
                ? String(first.dropLast(1)) + "audiojump.shared"
                : first
            keychainGroup = resolved
            defaults.set(resolved, forKey: cachedKeychainGroupKey)
        }
    }

    // MARK: - Storage Readers

    private func readPayloadFromAppGroupFileOnly() -> AudioJumpPayload? {
        guard let fileURL = cachedFileURL,
              let fileData = try? Data(contentsOf: fileURL)
        else {
            return nil
        }
        return try? JSONDecoder().decode(AudioJumpPayload.self, from: fileData)
    }

    private func readPayloadFromKeychain() -> AudioJumpPayload? {
        guard let keychainGroup else { return nil }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
            kSecAttrAccessGroup: keychainGroup,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(AudioJumpPayload.self, from: data)
    }

    private func loadCustomApps() {
        guard let data = UserDefaults.standard.data(forKey: customAppsKey),
              let decoded = try? JSONDecoder().decode([AudioAppRecord].self, from: data)
        else {
            return
        }
        customApps = decoded
    }

    private func saveCustomApps() {
        if let data = try? JSONEncoder().encode(customApps) {
            UserDefaults.standard.set(data, forKey: customAppsKey)
        }
    }
}
