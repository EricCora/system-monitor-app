import SwiftUI

@main
struct PulseBarApp: App {
    @NSApplicationDelegateAdaptor(PulseBarApplicationDelegate.self)
    private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView(
                coordinator: appDelegate.coordinator,
                diagnosticsStore: appDelegate.coordinator.performanceDiagnosticsStore
            )
                .frame(width: 620)
                .padding()
        }
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("Quit PulseBar") {
                    appDelegate.coordinator.quitApplication()
                }
                .keyboardShortcut("q")
            }
        }
    }
}
