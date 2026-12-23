import SwiftUI

@main
struct OvershootApp: App {
    @State private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .environment(model)
                .statusBarHidden()
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    StillPipeline.release()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { StillPipeline.release() }
        }
    }
}
