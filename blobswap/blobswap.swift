//
//  blobswap.swift
//  blobswap
//
//  Created by ruter on 12.12.26.
//

import SwiftUI

@main
struct blobswap: App {
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                AudioJumpManager.shared.handleBecomeActive()
            }
        }
    }
}
