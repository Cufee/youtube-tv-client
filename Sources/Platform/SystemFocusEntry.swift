import SwiftUI

extension View {
    /// Where focus enters this view on tvOS. On the Mac the controls say so themselves, with
    /// `tvSectionEntry` and `tvDefaultFocus`.
    @ViewBuilder
    func systemDefaultFocus<Value: Hashable>(
        _ binding: FocusState<Value?>.Binding, _ value: Value?, priority: DefaultFocusEvaluationPriority = .automatic
    ) -> some View {
        #if os(tvOS)
        defaultFocus(binding, value, priority: priority)
        #else
        self
        #endif
    }
}
