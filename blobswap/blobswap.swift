//
//  blobswap.swift
//  blobswap
//
//  Created by ruter on 12.12.26.
//

import SwiftUI
import UIKit

final class AudioJumpAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Trigger redirect on the earliest possible frame after launch
        DispatchQueue.main.async {
            AudioJumpManager.shared.handleForegroundTransition()
        }
        return true
    }
}

@main
struct blobswap: App {
    @UIApplicationDelegateAdaptor(AudioJumpAppDelegate.self) private var appDelegate
    @ObservedObject private var jumpManager = AudioJumpManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                if jumpManager.isRedirecting {
                    // Minimal transition surface so hotd0g's full UI doesn't flash during instant redirect
                    Color(.systemBackground)
                        .ignoresSafeArea()
                    VStack(spacing: 10) {
                        Image(systemName: "waveform")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        if !jumpManager.redirectingTargetName.isEmpty {
                            Text("正在返回 \(jumpManager.redirectingTargetName)…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    ContentView()
                }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                jumpManager.handleForegroundTransition()
            case .background:
                jumpManager.handleDidEnterBackground()
            default:
                break
            }
        }
    }
}
