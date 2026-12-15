//
//  blobswap.swift
//  blobswap
//
//  Created by ruter on 12.12.26.
//

import SwiftUI
import UIKit

@main
struct blobswap: App {
    @ObservedObject private var jumpManager = AudioJumpManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                if jumpManager.isRedirecting {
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
                jumpManager.handleBecomeActive()
            case .background:
                jumpManager.handleDidEnterBackground()
            default:
                break
            }
        }
    }
}
