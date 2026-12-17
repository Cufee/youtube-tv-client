import SwiftUI

// tvOS-only SwiftUI presentation, in one place so shared views compile for the Mac.
extension View {
    @ViewBuilder func groupedListStyle() -> some View {
        #if os(tvOS)
        listStyle(.grouped)
        #else
        listStyle(.inset)
        #endif
    }

    /// A full-screen cover on tvOS and a window overlay on macOS.
    @ViewBuilder func platformFullScreenCover<Item: Identifiable, Cover: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Cover
    ) -> some View {
        #if os(tvOS)
        fullScreenCover(item: item, content: content)
        #else
        overlay {
            if let value = item.wrappedValue {
                content(value).ignoresSafeArea()
            }
        }
        #endif
    }
}

extension View {
    /// Play/Pause on the remote; Space on the keyboard.
    @ViewBuilder func remotePlayPauseCommand(perform action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        onPlayPauseCommand(perform: action)
        #else
        onKeyPress(.space) {
            action()
            return .handled
        }
        #endif
    }
}
