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
    }
}
