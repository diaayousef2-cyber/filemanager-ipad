import SwiftUI

@main
struct FileManagerApp: App {
    @StateObject private var center = AppCenter()
    var body: some Scene {
        WindowGroup { WindowRoot(center: center) }
            .commands { FileCommands() }
    }
}
