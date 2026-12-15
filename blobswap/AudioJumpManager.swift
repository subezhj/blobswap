//
//  AudioJumpManager.swift
//  blobswap
//
//  Reads active/recent audio app metadata reported by AudioJumpHelper.dylib
//  via shared App Group / Keychain Sharing and handles instant redirect.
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

    /// Plan B: True while instant redirect is in flight so UI shows a minimal blank transition instead of flashing the full hotd0g list.
    @Published private(set) var isRedirecting: Bool = false
    @Published private(set) var redirectingTargetName: String = ""

    private var lastRedirectTime: Date = .distantPast
    private let redirectCooldown: TimeInterval = 3.0

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "aj_autoJumpEnabled") == nil {
            self.autoJumpEnabled = true
        } else {
            self.autoJumpEnabled = defaults.bool(forKey: "aj_autoJumpEnabled")
        }
        self.jumpWhenPaused = defaults.bool(forKey: "aj_jumpWhenPaused")

        detectSharedChannels()
        loadCustomApps()
        refresh()

        // Pre-arm minimal transition overlay on cold launch if audio is already playing
        if shouldAutoRedirectNow(checkingCooldown: false) != nil {
            isRedirecting = true
            redirectingTargetName = (currentApp ?? allQuickJumpApps.first)?.name ?? ""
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
        var parts: [String] = []
        if let appGroupID {
            parts.append("AppGroup: \(appGroupID)")
        }
        if let keychainGroup {
            parts.append("Keychain: \(keychainGroup)")
        }
        return parts.isEmpty ? "未检测到共享通道（请使用自签证书签名）" : parts.joined(separator: " | ")
    }

    private func shouldAutoRedirectNow(checkingCooldown: Bool) -> AudioAppRecord? {
        guard autoJumpEnabled else { return nil }

        let now = Date()
        if checkingCooldown && now.timeIntervalSince(lastRedirectTime) < redirectCooldown {
            return nil
        }

        guard let target = currentApp ?? allQuickJumpApps.first else {
            return nil
        }

        let playing = AVAudioSession.sharedInstance().isOtherAudioPlaying
        isOtherAudioPlaying = playing

        let isRecentEnough = (now.timeIntervalSince1970 - target.ts) < 1800
        if playing || (jumpWhenPaused && (target.ts == 0 || isRecentEnough)) {
            return target
        }
        return nil
    }

    /// Called as early as possible (didFinishLaunching / willEnterForeground / didBecomeActive)
    func handleForegroundTransition() {
        refresh()

        guard let target = shouldAutoRedirectNow(checkingCooldown: true) else {
            isRedirecting = false
            return
        }

        lastRedirectTime = Date()
        isRedirecting = true
        redirectingTargetName = target.name
        openApp(target)

        // Failsafe: if openURL didn't leave the app within 0.8s, reveal normal UI
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.isRedirecting = false
        }
    }

    func handleDidEnterBackground() {
        isRedirecting = false
    }

    func refresh() {
        isOtherAudioPlaying = AVAudioSession.sharedInstance().isOtherAudioPlaying

        let agPayload = readPayloadFromAppGroup()
        let kcPayload = readPayloadFromKeychain()

        let chosen: AudioJumpPayload?
        switch (agPayload, kcPayload) {
        case let (a?, b?):
            let aTs = a.current?.ts ?? 0
            let bTs = b.current?.ts ?? 0
            chosen = aTs >= bTs ? a : b
        case let (a?, nil):
            chosen = a
        case let (nil, b?):
            chosen = b
        case (nil, nil):
            chosen = nil
        }

        currentApp = chosen?.current
        recentApps = chosen?.recent ?? []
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

    // MARK: - Provisioning Profile Auto-Detection

    private func detectSharedChannels() {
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
            appGroupID = groups.first { !$0.isEmpty && !$0.contains("*") }
        }

        if let kcGroups = entitlements["keychain-access-groups"] as? [String],
           let first = kcGroups.first(where: { !$0.isEmpty }) {
            if first.hasSuffix(".*") {
                keychainGroup = String(first.dropLast(1)) + "audiojump.shared"
            } else {
                keychainGroup = first
            }
        }
    }

    // MARK: - Storage Readers

    private func readPayloadFromAppGroup() -> AudioJumpPayload? {
        guard let appGroupID else { return nil }

        // 1. Direct JSON file in App Group container (zero cfprefsd overhead)
        if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            let fileURL = containerURL.appendingPathComponent("audiojump.json")
            if let fileData = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode(AudioJumpPayload.self, from: fileData) {
                return decoded
            }
        }

        // 2. Legacy fallback: UserDefaults(suiteName:)
        guard let defaults = UserDefaults(suiteName: appGroupID) else {
            return nil
        }

        let data: Data?
        if let raw = defaults.data(forKey: storageKey) {
            data = raw
        } else if let str = defaults.string(forKey: storageKey) {
            data = str.data(using: .utf8)
        } else {
            data = nil
        }

        guard let data else { return nil }
        return try? JSONDecoder().decode(AudioJumpPayload.self, from: data)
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
