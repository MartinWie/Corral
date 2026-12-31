import SwiftUI
import UIKit

/// The message field: a text view without smart quotes, dashes, autocorrect or capitals (they break
/// commands), growing to `maxLines`; Return sends, pasted line breaks stay.
struct MessageField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var maxLines = 5
    var onSubmit: () -> Void
    /// The user changed the text (not a binding update).
    var onEdit: () -> Void = {}
    /// The keyboard came up (true) or went away (false).
    var onFocus: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> UITextView {
        let v = Field()
        v.onWidth = { [maxLines] in Coordinator.fit($0, maxLines: maxLines) }
        v.delegate = context.coordinator
        v.font = .preferredFont(forTextStyle: .body)
        v.adjustsFontForContentSizeCategory = true
        v.backgroundColor = .clear
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.isScrollEnabled = false
        v.autocorrectionType = .no
        v.autocapitalizationType = .none
        v.smartQuotesType = .no
        v.smartDashesType = .no
        v.smartInsertDeleteType = .no
        v.spellCheckingType = .no
        v.returnKeyType = .send
        v.accessibilityLabel = placeholder
        let label = UILabel()
        label.text = placeholder
        label.font = v.font
        label.textColor = .placeholderText
        label.adjustsFontForContentSizeCategory = true
        label.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(label)
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: v.leadingAnchor),
                                     label.topAnchor.constraint(equalTo: v.topAnchor)])
        context.coordinator.placeholder = label
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        context.coordinator.parent = self
        if v.text != text {
            v.text = text
            Coordinator.fit(v, maxLines: maxLines)
        }
        context.coordinator.placeholder?.isHidden = !text.isEmpty
        context.coordinator.placeholder?.text = placeholder
        v.accessibilityLabel = placeholder
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        let line = v.font?.lineHeight ?? 20
        let fitted = v.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(max(fitted, line), line * CGFloat(maxLines)))
    }

    /// Text it is made with (a draft) is there before its width: fitted once that is known.
    final class Field: UITextView {
        var onWidth: (UITextView) -> Void = { _ in }
        private var fitted: CGFloat = 0

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.width != fitted else { return }
            fitted = bounds.width
            onWidth(self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MessageField
        weak var placeholder: UILabel?
        init(parent: MessageField) { self.parent = parent }

        func textView(_ v: UITextView, shouldChangeTextIn range: NSRange, replacementText s: String) -> Bool {
            // The Return key (not a pasted line break, not while composing CJK text) sends.
            guard s == "\n", v.markedTextRange == nil else { return true }
            parent.onSubmit()
            return false
        }

        func textViewDidBeginEditing(_ v: UITextView) { parent.onFocus(true) }
        func textViewDidEndEditing(_ v: UITextView) { parent.onFocus(false) }

        func textViewDidChange(_ v: UITextView) {
            parent.text = v.text
            placeholder?.isHidden = !v.text.isEmpty
            parent.onEdit()
            Self.fit(v, maxLines: parent.maxLines)
        }

        /// Past maxLines it scrolls, keeping the caret in view (typed or set, e.g. dictated).
        static func fit(_ v: UITextView, maxLines: Int) {
            // Not laid out yet: sizeThatFits would see zero width (`Field` fits it then).
            guard v.bounds.width > 0 else { return }
            let line = v.font?.lineHeight ?? 20
            let fitted = v.sizeThatFits(CGSize(width: v.bounds.width, height: .greatestFiniteMagnitude)).height
            v.isScrollEnabled = fitted > line * CGFloat(maxLines) + 1
            v.scrollRangeToVisible(v.selectedRange)
            v.invalidateIntrinsicContentSize()
        }
    }
}
