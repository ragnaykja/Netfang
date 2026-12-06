import AppKit
import SwiftData
import SwiftUI

@main
struct NetfangApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let container: ModelContainer
    @State private var environment: AppEnvironment

    init() {
        let container = PersistenceController.makeContainer(inMemory: AppDelegate.isRunningTests)
        self.container = container
        let environment = AppEnvironment(modelContext: container.mainContext)
        _environment = State(initialValue: environment)
        AppDelegate.environment = environment
    }

    var body: some Scene {
        WindowGroup("Netfang", id: "main") {
            RootView()
                .environment(environment)
                .environment(environment.settings)
                .frame(minWidth: 980, minHeight: 640)
        }
        .modelContainer(container)
        .windowToolbarStyle(.unified)
        .commands {
            NetfangCommands(environment: environment)
        }

        Settings {
            SettingsView()
                .environment(environment)
                .environment(environment.settings)
                .modelContainer(container)
                .frame(width: 620, height: 560)
        }
    }
}

struct NetfangCommands: Commands {
    let environment: AppEnvironment

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Divider()
            ForEach(Array(SidebarItem.allCases.enumerated()), id: \.element) { index, item in
                if index < 9 {
                    Button(item.title) { environment.selection = item }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
        }
        CommandMenu(String(localized: "Measurement")) {
            Button(String(localized: "Start Speed Test")) {
                environment.selection = .speedTest
                environment.speedTest.start()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(environment.speedTest.isBusy)

            Button(String(localized: "Cancel Speed Test")) {
                environment.speedTest.cancel()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!environment.speedTest.isBusy)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var environment: AppEnvironment?

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Remove test files left over from an interrupted SMB test (only files Netfang created).
        Task.detached(priority: .utility) {
            _ = TestFileRegistry.shared.cleanUpLeftovers()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running while a server or long-term monitoring is active.
        MainActor.assumeIsolated {
            guard let environment = Self.environment else { return true }
            return !(environment.server.isRunning || environment.monitoring.isRunning)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            Self.environment?.shutdown()
        }
        ProcessRegistry.shared.terminateAll()
    }
}
