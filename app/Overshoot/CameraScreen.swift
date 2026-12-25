import AVKit
import SwiftUI
import UIKit

/// Portrait: status row, 3:4 viewfinder, soft-key row. Landscape: status column, 4:3
/// viewfinder, soft-key column. The menu opens over the viewfinder; the gallery covers the screen.
struct CameraScreen: View {
    @Environment(CameraModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var menuOpen = false
    @State private var galleryOpen = false
    @State private var previewRotation = Angle.zero

    /// The gallery covers the viewfinder, so the camera rests while it is open.
    private var viewfinderVisible: Bool { scenePhase != .background && !galleryOpen }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            Group {
                if landscape {
                    // The picture runs under the home indicator to the bottom edge.
                    let height = geometry.size.height + geometry.safeAreaInsets.bottom
                    HStack(spacing: 0) {
                        StatusBar(vertical: true, openMenu: openMenu)
                        Viewfinder(previewRotation: previewRotation)
                            .frame(width: height * 4 / 3, height: height)
                        SoftKeyBar(vertical: true, openGallery: openGallery, openMenu: openMenu)
                    }
                    .frame(height: height)
                } else {
                    VStack(spacing: 0) {
                        StatusBar(vertical: false, openMenu: openMenu).frame(height: 48)
                        Viewfinder(previewRotation: previewRotation)
                            .frame(width: geometry.size.width, height: geometry.size.width * 4 / 3)
                        SoftKeyBar(vertical: false, openGallery: openGallery, openMenu: openMenu)
                    }
                }
            }
            .overlay {
                if menuOpen {
                    ZStack {
                        Color.black.opacity(0.4).ignoresSafeArea().onTapGesture { menuOpen = false }
                        MenuPanel { menuOpen = false }
                            .frame(maxWidth: 440)
                            .padding(16)
                    }
                }
            }
            .onChange(of: landscape, initial: true) { updateRotation() }
        }
        .background(Color.black.ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // The scene reports its new orientation after the notification.
            DispatchQueue.main.async { updateRotation() }
        }
        // Serves the Camera Control and the volume buttons.
        .onCameraCaptureEvent { event in
            if event.phase == .ended, !menuOpen, !galleryOpen { model.shutter() }
        }
        .fullScreenCover(isPresented: $galleryOpen) {
            GalleryScreen { galleryOpen = false }
                .environment(model)
        }
        // iOS takes the video encoder away in the background, so the movie ends before.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.stopMovie() }
        }
        .onChange(of: viewfinderVisible, initial: true) { _, visible in
            if visible { model.capture.start() } else { model.capture.stop() }
        }
        .task { await model.loadLastThumbnail() }
    }

    private func openGallery() { galleryOpen = true }
    private func openMenu() { menuOpen = true }

    /// The preview arrives in the device's portrait orientation; a landscape layout turns it
    /// against the interface rotation so the scene stays upright.
    private func updateRotation() {
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        previewRotation = switch scene?.effectiveGeometry.interfaceOrientation {
        case .landscapeRight: .degrees(-90)
        case .landscapeLeft: .degrees(90)
        default: .zero
        }
    }
}
