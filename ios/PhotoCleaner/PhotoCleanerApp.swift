import SwiftUI

@main
struct PhotoCleanerApp: App {
    var body: some Scene {
        WindowGroup {
            TabView {
                ScanView()
                    .tabItem { Label("Scan", systemImage: "square.stack.3d.down.right") }
                ContentView()  // v1: compare two photos
                    .tabItem { Label("Compare", systemImage: "rectangle.on.rectangle") }
            }
        }
    }
}
