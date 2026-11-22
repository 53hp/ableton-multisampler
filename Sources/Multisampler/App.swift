import SwiftUI

@main
struct MultisamplerApp: App {
    @StateObject private var recorder = Recorder()

    var body: some Scene {
        Window("Multisampler", id: "main") {
            ContentView()
                .environmentObject(recorder)
                .frame(minWidth: 620, minHeight: 700)
                .task { _ = await recorder.requestMicrophoneAccess() }
        }
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
