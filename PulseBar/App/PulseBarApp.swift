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
                .frame(width: 760, height: 640)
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
