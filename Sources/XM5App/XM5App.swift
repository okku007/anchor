import AppKit
import SwiftUI
import XM5Session

@main
struct XM5App: App {
    @State private var model = AppModel()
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
