import SwiftUI

// Focus the way the Siri Remote moves it on tvOS, for every platform. On tvOS these are the system
// modifiers. On the Mac, SwiftUI moves arrow focus only inside a group, so each control also
// registers its frame with `SpatialFocus`, which moves focus to the nearest control in the arrow's
// direction anywhere on screen. It takes keyboard input: arrows, Return (Select),
// Escape (Back), Space (Play/Pause).
extension View {
    func remoteFocused<Value: Hashable>(_ binding: FocusState<Value?>.Binding, equals value: Value) -> some View {
        #if os(macOS)
        modifier(SpatialFocusTarget(
            isFocused: { binding.wrappedValue == value },
            focus: { binding.wrappedValue = value }
        ))
        .focused(binding, equals: value)
        #else
        focused(binding, equals: value)
        #endif
    }

    func remoteFocused(_ binding: FocusState<Bool>.Binding) -> some View {
        #if os(macOS)
        modifier(SpatialFocusTarget(
            isFocused: { binding.wrappedValue },
            focus: { binding.wrappedValue = true }
        ))
        .focused(binding)
        #else
        focused(binding)
        #endif
    }

    /// Controls inside raise their focus layer: while any is on screen, focus stays among them, as
    /// it stays in a tvOS full-screen cover or panel.
    func spatialFocusLayer(_ layer: Int) -> some View {
        environment(\.spatialFocusLayer, layer)
    }

    /// Controls inside are entered only by moving Left into them, as the tvOS rail is; once focus
    /// is inside, they move among themselves as usual.
    func spatialFocusEnteredFromRight() -> some View {
        environment(\.spatialFocusLeftEntry, true)
    }
}

private struct SpatialFocusLeftEntryKey: EnvironmentKey {
    static var defaultValue: Bool { false }
}

extension EnvironmentValues {
    var spatialFocusLeftEntry: Bool {
        get { self[SpatialFocusLeftEntryKey.self] }
        set { self[SpatialFocusLeftEntryKey.self] = newValue }
    }
}

private struct SpatialFocusLayerKey: EnvironmentKey {
    static var defaultValue: Int { 0 }
}

extension EnvironmentValues {
    var spatialFocusLayer: Int {
        get { self[SpatialFocusLayerKey.self] }
        set { self[SpatialFocusLayerKey.self] = newValue }
    }
}

#if os(macOS)
import AppKit

private struct SpatialFocusTarget: ViewModifier {
    let isFocused: () -> Bool
    let focus: () -> Void
    @Environment(\.spatialFocusLayer) private var layer
    @Environment(\.spatialFocusLeftEntry) private var leftEntry
    @State private var id = UUID()

    func body(content: Content) -> some View {
        // The binding behind these closures can change without the frame changing (a page item
        // moves between the shell's focus and its own while the rail is open), so refresh them
        // on every update, not only on geometry changes.
        let _ = SpatialFocus.shared.refresh(id, layer: layer, leftEntry: leftEntry, isFocused: isFocused, focus: focus)
        return content.focusable()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                SpatialFocus.shared.register(id, SpatialFocus.Target(frame: frame, layer: layer, leftEntry: leftEntry, isFocused: isFocused, focus: focus))
            }
            .onAppear { SpatialFocus.shared.touch(id, layer: layer, isFocused: isFocused, focus: focus) }
            .onDisappear { SpatialFocus.shared.remove(id) }
    }
}

/// Moves focus between the registered controls by direction, across the whole window.
@MainActor
final class SpatialFocus {
    static let shared = SpatialFocus()

    struct Target {
        var frame: CGRect
        var layer: Int
        var leftEntry: Bool
        var isFocused: () -> Bool
        var focus: () -> Void
    }

    enum Direction { case up, down, left, right }

    /// Offered every remote key first, as the player is on tvOS; returns true when it took it.
    var interceptor: ((NSEvent) -> Bool)?
    private var targets: [UUID: Target] = [:]
    private var lastFocused: UUID?
    /// The last control focused outside a left-entry section (the rail), so Right goes back to it.
    private var lastPageTarget: UUID?
    private var monitor: Any?

    func register(_ id: UUID, _ target: Target) { targets[id] = target }

    func touch(_ id: UUID, layer: Int, isFocused: @escaping () -> Bool, focus: @escaping () -> Void) {
        targets[id, default: Target(frame: .null, layer: layer, leftEntry: false, isFocused: isFocused, focus: focus)].layer = layer
    }

    func refresh(_ id: UUID, layer: Int, leftEntry: Bool, isFocused: @escaping () -> Bool, focus: @escaping () -> Void) {
        guard targets[id] != nil else { return }
        targets[id]?.layer = layer
        targets[id]?.leftEntry = leftEntry
        targets[id]?.isFocused = isFocused
        targets[id]?.focus = focus
    }

    func remove(_ id: UUID) { targets[id] = nil }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            nonisolated(unsafe) let e = event
            let taken = MainActor.assumeIsolated { SpatialFocus.shared.handle(e) }
            return taken ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              !((event.window ?? NSApp.keyWindow)?.firstResponder is NSTextView) else { return false }
        if let interceptor, interceptor(event) { return true }
        guard event.type == .keyDown, let key = MacRemoteKey(event) else { return false }
        switch key {
        case .up: return move(.up)
        case .down: return move(.down)
        case .left: return move(.left)
        case .right: return move(.right)
        case .select:
            // A focused SwiftUI button presses on Space on the Mac; the remote's Select is Return.
            guard let window = event.window ?? NSApp.keyWindow,
                  let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: event.timestamp,
                                               windowNumber: window.windowNumber, context: nil, characters: " ",
                                               charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)
            else { return false }
            window.sendEvent(space)
            return true
        case .back, .playPause:
            return false
        }
    }

    /// The live targets on the top layer, inside the screen.
    private var candidates: [(UUID, Target)] {
        let screen = NSScreen.main?.frame ?? .infinite
        let live = targets.filter { !$0.value.frame.isNull && $0.value.frame.width > 1 && $0.value.frame.intersects(screen) }
        guard let top = live.values.map(\.layer).max() else { return [] }
        var byFrame: [CGRect: (UUID, Target)] = [:]
        for (id, t) in live where t.layer == top {
            if let seen = byFrame[t.frame], seen.1.isFocused() || !t.isFocused() { continue }
            byFrame[t.frame] = (id, t)
        }
        return Array(byFrame.values)
    }

    @discardableResult
    func move(_ direction: Direction) -> Bool {
        let items = candidates
        guard !items.isEmpty else { return false }
        let current = items.first { $0.1.isFocused() } ?? items.first { $0.0 == lastFocused }
        guard let current else {
            // Nothing focused yet: the top-left control, as tvOS starts at the first one.
            let first = items.min { ($0.1.frame.minY, $0.1.frame.minX) < ($1.1.frame.minY, $1.1.frame.minX) }!
            focus(first)
            return true
        }
        if current.1.leftEntry, direction == .right,
           let back = items.first(where: { $0.0 == lastPageTarget && !$0.1.leftEntry }) {
            focus(back)
            return true
        }
        let others = items.filter {
            $0.0 != current.0 && $0.1.frame != current.1.frame
                && (!$0.1.leftEntry || current.1.leftEntry || direction == .left)
        }
        guard let next = Self.nearest(from: current.1.frame, direction, among: others) else {
            return true // the edge: focus stays, as on tvOS
        }
        focus(next)
        return true
    }

    private func focus(_ item: (UUID, Target)) {
        lastFocused = item.0
        if !item.1.leftEntry { lastPageTarget = item.0 }
        item.1.focus()
    }

    /// The tvOS rule, simplified: candidates wholly past the current control's edge in the arrow's
    /// direction; nearest by distance along the arrow, with sideways distance weighted more and
    /// overlap with the current control's row or column preferred.
    nonisolated static func nearest<ID>(from origin: CGRect, _ direction: Direction, among items: [(ID, Target)]) -> (ID, Target)? {
        var best: ((ID, Target), CGFloat)?
        for item in items {
            let f = item.1.frame
            let along: CGFloat
            let overlaps: Bool
            switch direction {
            case .right: along = f.minX - origin.maxX; overlaps = f.maxY > origin.minY && f.minY < origin.maxY
            case .left: along = origin.minX - f.maxX; overlaps = f.maxY > origin.minY && f.minY < origin.maxY
            case .down: along = f.minY - origin.maxY; overlaps = f.maxX > origin.minX && f.minX < origin.maxX
            case .up: along = origin.minY - f.maxY; overlaps = f.maxX > origin.minX && f.minX < origin.maxX
            }
            guard along > -2 else { continue }
            let across: CGFloat
            switch direction {
            case .left, .right: across = overlaps ? 0 : min(abs(f.minY - origin.maxY), abs(origin.minY - f.maxY))
            case .up, .down: across = overlaps ? 0 : min(abs(f.minX - origin.maxX), abs(origin.minX - f.maxX))
            }
            let score = max(along, 0) + across * 3 + (overlaps ? 0 : 400)
            if best == nil || score < best!.1 { best = (item, score) }
        }
        return best?.0
    }
}
#endif
