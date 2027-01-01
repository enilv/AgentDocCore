import SwiftUI

// Minimal example app for AgentDocCore. Create a new iOS/macOS 26 app
// project in Xcode, add AgentDocCore as a package dependency, replace the
// template's App and ContentView files with the two files in this folder,
// and run. See Examples/README.md.
@main
struct QuickStartApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                #if os(macOS)
                .frame(minWidth: 430, minHeight: 430)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 580, height: 700)
        #endif
    }
}
