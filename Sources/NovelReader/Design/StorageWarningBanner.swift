#if canImport(SwiftUI)
import SwiftUI

/// Shared by the root and the full-screen reader so progress-save errors are
/// visible while reading as well as after returning to the shelf.
struct StorageWarningBanner: View {
    @EnvironmentObject private var app: AppModel
    var body: some View {
        if let warning = app.storageWarning {
            HStack {
                Label(warning, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.footnote).fixedSize(horizontal: false, vertical: true)
                Button("知道了") { app.storageWarning = nil }
            }.padding().background(.regularMaterial)
                .overlay(alignment: .bottom) { Rectangle().fill(.orange).frame(height: 2) }
        }
    }
}
#endif
