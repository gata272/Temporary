import SwiftUI

@main
struct InspectorApp: App {
    var body: some Scene {
        WindowGroup {
            InspectorView()
                .tint(Theme.accent)
        }
    }
}
