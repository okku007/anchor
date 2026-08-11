import AppKit
import SwiftUI
import XM5Session

/// Quitting has to give the output device back, and `NSApplication.terminate` is the
/// only path every quit goes through - the popover's button, ⌘Q, and logging out alike.
/// A force quit still cannot be caught by anything, which is what `repairRoutingIfNeeded`
/// on the next launch stays for.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.shutDown() }
    }
}

@main
struct XM5App: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared
    @Environment(\.openWindow) private var openWindow

    init() {
        Brand.registerFonts()
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model) { openWindow(id: "main") }
        } label: {
            Image(systemName: menuBarIcon(engaged: model.engaged,
                                          snapshot: model.snapshot).symbolName)
        }
        .menuBarExtraStyle(.window)

        Window("XM5 head tracking", id: "main") {
            WindowView(model: model)
                .onAppear {
                    // An LSUIElement app's window otherwise has no app menu at all -
                    // no ⌘W, no ⌘Q, and focus behaves strangely. Promote while it is
                    // open, demote when it closes.
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .onDisappear { NSApp.setActivationPolicy(.accessory) }
        }
        .windowResizability(.contentSize)
    }
}
