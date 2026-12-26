import SwiftUI
import UIKit

/// Camera status: camera switch, flash, date stamp, shots remaining and battery. A row above the
/// viewfinder in portrait, a column beside it in landscape.
struct StatusBar: View {
    @Environment(CameraModel.self) private var model
    let vertical: Bool
    let openMenu: () -> Void
    @State private var shotsRemaining = 0

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            Button(action: openMenu) {
                HStack(spacing: 5) {
                    Image(systemName: "camera.fill").foregroundStyle(Theme.orange)
                    Text(model.camera.badge)
                }
                .statusKey()
            }
            .accessibilityLabel("Camera: \(model.camera.name). Tap to change.")
            if model.camera.hasMovies {
                Button { model.takesMovies.toggle() } label: {
                    Image(systemName: "video.fill")
                        .foregroundStyle(model.takesMovies ? Theme.orange : Theme.silver)
                        .statusKey()
                }
                .disabled(model.isCapturing)
                .accessibilityLabel("Movies")
                .accessibilityAddTraits(model.takesMovies ? .isSelected : [])
            }
            if !model.takesMovies { photoStatus }
            Spacer(minLength: 0)
            if !model.takesMovies {
                Text(String(shotsRemaining))
                    .monospacedDigit()
                    .accessibilityLabel("\(shotsRemaining) shots remaining")
                    .padding(vertical ? .bottom : .trailing, 14)
            }
            BatteryIcon()
        }
        .font(Theme.font(15))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(vertical ? .vertical : .horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BarBackground().ignoresSafeArea())
        .disabled(model.movieStart != nil)
        .task(id: [Int(model.camera.rawValue), model.photosSaved]) {
            shotsRemaining = await Self.shotsRemaining(for: model.camera)
        }
    }

    @ViewBuilder private var photoStatus: some View {
        Button { model.flash = model.flash.next } label: { FlashIcon(mode: model.camera.hasFlash ? model.flash : .off).statusKey() }
            .disabled(!model.camera.hasFlash)
            .accessibilityLabel(model.camera.hasFlash ? "Flash \(model.flash.rawValue)" : "No flash")
        if model.dateStamp != .off {
            Text("DATE")
                .font(Theme.font(11))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
        }
    }

    /// Runs off the main thread: iOS may take a while to work out how much space it can free.
    private nonisolated static func shotsRemaining(for camera: Camera) async -> Int {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let bytes = Double(values?.volumeAvailableCapacityForImportantUsage ?? 0)
        let perShot = Double(camera.info.file_megabytes_average) * 1e6
        return min(9999, Int(bytes / perShot))
    }
}

private extension View {
    /// A comfortable touch target around a small status icon.
    func statusKey() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}

struct FlashIcon: View {
    let mode: FlashMode

    var body: some View {
        switch mode {
        case .auto:
            HStack(spacing: 1) {
                Image(systemName: "bolt.fill")
                Text("A").font(Theme.font(10))
            }
        case .on: Image(systemName: "bolt.fill").foregroundStyle(Theme.orange)
        case .off: Image(systemName: "bolt.slash.fill").foregroundStyle(Theme.silver)
        }
    }
}

private struct BatteryIcon: View {
    @State private var level = UIDevice.current.batteryLevel

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(level >= 0 && level < 0.125 ? Theme.warning : .white)
            .accessibilityHidden(true)
            .onAppear {
                UIDevice.current.isBatteryMonitoringEnabled = true
                level = UIDevice.current.batteryLevel
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
                level = UIDevice.current.batteryLevel
            }
    }

    private var symbol: String {
        switch level {
        case ..<0: "battery.100"
        case 0.875...: "battery.100"
        case 0.625...: "battery.75"
        case 0.375...: "battery.50"
        case 0.125...: "battery.25"
        default: "battery.0"
        }
    }
}
