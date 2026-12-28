import SwiftUI
import TVUIKit

// Pages pushed over a section's root: the system's navigation on tvOS, TV Kit's on the Mac, which has
// no such full-screen stack of its own.

struct PageStack<Root: View>: View {
    @ViewBuilder let root: Root
    #if os(macOS)
    @State private var pages = PushedPages()
    #endif

    var body: some View {
        #if os(tvOS)
        NavigationStack { root }
        #else
        TVNavigationStack(path: $pages.path) { root } destination: { $0.content }
            .environment(\.pushedPages, pages)
        #endif
    }
}

struct PageLink<Destination: View, Label: View>: View {
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let label: () -> Label
    #if os(macOS)
    @Environment(\.pushedPages) private var pages
    #endif

    var body: some View {
        #if os(tvOS)
        NavigationLink(destination: destination, label: label)
        #else
        Button { pages?.push(destination()) } label: { label() }
        #endif
    }
}

extension View {
    /// Shows a page over this one while `item` has a value.
    @ViewBuilder
    func pageDestination<Item: Hashable, Page: View>(
        item: Binding<Item?>, @ViewBuilder page: @escaping (Item) -> Page
    ) -> some View {
        #if os(tvOS)
        navigationDestination(item: item, destination: page)
        #else
        modifier(PageDestination(item: item, page: page))
        #endif
    }
}

#if os(macOS)
@MainActor @Observable
final class PushedPages {
    struct Page: Hashable {
        let id = UUID()
        let content: AnyView
        let onPop: () -> Void
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    var path: [Page] = [] {
        didSet { oldValue.filter { !path.contains($0) }.forEach { $0.onPop() } }
    }

    func push(_ page: some View, onPop: @escaping () -> Void = {}) {
        path.append(Page(content: AnyView(page), onPop: onPop))
    }

    func pop() { _ = path.popLast() }
}

extension EnvironmentValues {
    @Entry var pushedPages: PushedPages?
}

private struct PageDestination<Item: Hashable, Page: View>: ViewModifier {
    @Binding var item: Item?
    @ViewBuilder let page: (Item) -> Page
    @Environment(\.pushedPages) private var pages

    func body(content: Content) -> some View {
        content.onChange(of: item) { _, item in
            if let item { pages?.push(page(item)) { [$item] in $item.wrappedValue = nil } }
        }
    }
}
#endif
