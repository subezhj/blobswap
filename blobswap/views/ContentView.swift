//
//  ContentView.swift
//  blobswap
//
//  Created by ruter on 12.12.26.
//

import SwiftUI
import UIKit

struct ContentView: View {
    @AppStorage("token") private var token = ""
    @ObservedObject private var jumpManager = AudioJumpManager.shared

    @State private var showConfirm = false
    @State private var showAddScheme = false
    @State private var newAppName = ""
    @State private var newAppScheme = ""
    @State private var isRunning = false
    @State private var activationState: ActivationState = .idle

    private let targetPaths = [
        "/private/var/mobile/Containers/Data/Application",
        "/private/var/mobile/Media",
        "/private/var/mobile/Library"
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("播放音频时自动秒跳", isOn: $jumpManager.autoJumpEnabled)
                    Toggle("暂停时也自动跳回最近应用", isOn: $jumpManager.jumpWhenPaused)

                    if let current = jumpManager.currentApp {
                        Button {
                            jumpManager.openApp(current)
                        } label: {
                            HStack {
                                Image(systemName: jumpManager.isOtherAudioPlaying ? "waveform.circle.fill" : "play.circle.fill")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("立即跳回：\(current.name)")
                                        .font(.headline)
                                    Text(current.scheme)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if !jumpManager.allQuickJumpApps.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(jumpManager.allQuickJumpApps) { app in
                                    Button {
                                        jumpManager.openApp(app)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "music.note")
                                            Text(app.name)
                                        }
                                        .font(.subheadline)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Color.accentColor.opacity(0.14))
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Text(app.scheme)
                                        if app.bundleId == "custom" {
                                            Button("删除自定义项", role: .destructive) {
                                                jumpManager.removeCustomApp(app)
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } else {
                        Text("尚未检测到注入 dylib 的音频应用，可播放音频后自动识别，或手动添加 Scheme。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Button {
                            jumpManager.refresh()
                        } label: {
                            Label("刷新状态", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)

                        Spacer()

                        Button {
                            newAppName = ""
                            newAppScheme = ""
                            showAddScheme = true
                        } label: {
                            Label("添加 Scheme", systemImage: "plus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    .font(.footnote)
                } header: {
                    Label("Audio Quick Jump", systemImage: "waveform.and.magnifyingglass")
                } footer: {
                    Text("\(jumpManager.channelSummary)\n提示：3 秒内连续打开两次本应用会停留在当前界面。")
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: statusIcon)
                                .foregroundStyle(statusColor)

                            Text(statusTitle)
                                .font(.headline)

                            Spacer()
                        }

                        Button(action: activate) {
                            HStack {
                                if isRunning {
                                    ProgressView()
                                } else {
                                    Image(systemName: activationState == .active ? "checkmark.circle.fill" : "bolt.fill")
                                }

                                Text(buttonTitle)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .disabled(isRunning || activationState == .active)

                        if activationState == .active {
                            Text("Active thành công — token đã sẵn sàng.")
                                .font(.footnote)
                                .foregroundStyle(.green)
                        } else if activationState == .failed {
                            Text("Yêu cầu đổi bundle app thành bundle của chứng chỉ để hoạt động.")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Label("Activation", systemImage: "bolt.horizontal.circle")
                }

                Section {
                    HStack {
                        Text(token.isEmpty ? "No token set." : token)
                            .font(.system(.footnote, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        Spacer(minLength: 8)

                        Button {
                            UIPasteboard.general.string = token
                        } label: {
                            Image(systemName: "document.on.document")
                        }
                        .disabled(token.isEmpty)
                        .accessibilityLabel("Copy token")
                    }
                    .contextMenu {
                        Text("Class: \(tokenClass)")
                        Text("Path: \(tokenPath)")

                        Button {
                            UIPasteboard.general.string = token
                        } label: {
                            Label("Copy token", systemImage: "doc.on.doc")
                        }
                    }

                    if !token.isEmpty {
                        Button("Clear token", role: .destructive) {
                            showConfirm = true
                        }
                    }
                } header: {
                    Label("Token", systemImage: "lock.shield")
                }

                Section {
                    Credit(name: "roooot", role: "Main developer", profile: URL(string: "https://github.com/rooootdev")!)
                    Credit(name: "lost", role: "hotd0g", profile: URL(string: "https://github.com/lostfnm")!)
                    Credit(name: "YangJiii", role: "Logging UI & Esign guide", profile: URL(string: "https://github.com/YangJiiii")!)
                } header: {
                    Label("Credits", systemImage: "person.3")
                }
            }
            .navigationTitle("hotd0g")
            .alert("Are you sure?", isPresented: $showConfirm) {
                Button("Confirm", role: .destructive) {
                    token = ""
                    activationState = .idle
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Confirm that you want to clear your sandbox token")
            }
            .alert("手动添加音频 App", isPresented: $showAddScheme) {
                TextField("名称（如 Spotify）", text: $newAppName)
                TextField("URL Scheme（如 spotify://）", text: $newAppScheme)
                Button("添加") {
                    jumpManager.addCustomApp(name: newAppName, rawScheme: newAppScheme)
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("用于尚未注入 AudioJumpHelper.dylib 的音频应用。")
            }
        }
    }

    private var buttonTitle: String {
        if isRunning { return "Activating…" }
        if activationState == .active { return "Active" }
        return "Active"
    }

    private var statusTitle: String {
        switch activationState {
        case .idle: return "Ready to Active"
        case .checking: return "Activating…"
        case .active: return "Active"
        case .failed: return "Activation failed"
        }
    }

    private var statusIcon: String {
        switch activationState {
        case .idle: return "bolt.circle"
        case .checking: return "arrow.triangle.2.circlepath"
        case .active: return "checkmark.shield.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch activationState {
        case .idle, .checking: return .secondary
        case .active: return .green
        case .failed: return .orange
        }
    }

    private var tokenClass: String {
        token.split(separator: ";").first { $0.contains("com.apple") }.map(String.init) ?? "N/A"
    }

    private var tokenPath: String {
        token.split(separator: ";").last.map(String.init) ?? "N/A"
    }

    private func activate() {
        guard !isRunning else { return }

        isRunning = true
        activationState = .checking

        DispatchQueue.global(qos: .userInitiated).async {
            for path in targetPaths {
                _ = path.withCString { bs_grant($0) }
            }

            let issuedToken = getToken(for: targetPaths[0])
            let consumed = issuedToken.map(consumeToken) ?? false

            DispatchQueue.main.async {
                if let issuedToken, consumed {
                    token = issuedToken
                    activationState = .active
                } else {
                    activationState = .failed
                }
                isRunning = false
            }
        }
    }

    private func consumeToken(_ token: String) -> Bool {
        token.withCString { sandbox_extension_consume($0) >= 0 }
    }

    private func getToken(for path: String) -> String? {
        guard let result = "com.apple.app-sandbox.read-write".withCString({
            sandbox_extension_issue_file($0, path, 0)
        }) else {
            return nil
        }

        defer { free(result) }
        return String(cString: result)
    }
}

private enum ActivationState {
    case idle
    case checking
    case active
    case failed
}

struct Credit: View {
    let name: String
    let role: String
    let profile: URL

    private var pfp: URL? {
        URL(string: profile.absoluteString + ".png")
    }

    var body: some View {
        Link(destination: profile) {
            HStack(alignment: .top) {
                AsyncImage(url: pfp) { image in
                    image
                        .resizable()
                        .scaledToFill()
                } placeholder: {
                    ProgressView()
                }
                .frame(width: 40, height: 40)
                .clipShape(Circle())

                VStack(alignment: .leading) {
                    Text(name)
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Text(role)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}
