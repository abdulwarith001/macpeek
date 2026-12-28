import SwiftUI
import UIKit

/// Hidden `UITextField` bridge giving iOS full `UITextInput` support so native
/// iOS Keyboard Dictation (iPhone microphone) stays active without getting aborted
/// by programmatic `textField.text` resets.
struct KeyboardInputBridge: UIViewRepresentable {
    @Binding var isFirstResponder: Bool
    let onInsertText: (String) -> Void
    let onDeleteBackward: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> DictationTextField {
        let field = DictationTextField()
        field.delegate = context.coordinator
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.keyboardAppearance = .dark
        field.returnKeyType = .default
        field.textColor = .clear
        field.tintColor = .clear
        field.backgroundColor = .clear
        field.text = ""
        field.addTarget(context.coordinator, action: #selector(Coordinator.textDidChange(_:)), for: .editingChanged)
        field.onDeleteEmpty = {
            context.coordinator.parent.onDeleteBackward()
        }
        return field
    }

    func updateUIView(_ uiView: DictationTextField, context: Context) {
        context.coordinator.parent = self
        if isFirstResponder && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.becomeFirstResponder()
            }
        } else if !isFirstResponder && uiView.isFirstResponder {
            DispatchQueue.main.async {
                _ = uiView.resignFirstResponder()
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: KeyboardInputBridge
        private var lastSyncedText = ""

        init(parent: KeyboardInputBridge) {
            self.parent = parent
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            syncDiffIfFinalized(textField)
            parent.onInsertText("\n")
            textField.resignFirstResponder()
            return false
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            lastSyncedText = textField.text ?? ""
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            syncDiffIfFinalized(textField)
            // Safe to clear only after editing/dictation has fully ended.
            textField.text = ""
            lastSyncedText = ""
            DispatchQueue.main.async {
                if self.parent.isFirstResponder {
                    self.parent.isFirstResponder = false
                }
            }
        }

        @objc func textDidChange(_ textField: UITextField) {
            syncDiffIfFinalized(textField)
        }

        /// Diffs `textField.text` against `lastSyncedText` without EVER mutating
        /// `textField.text` programmatically during active editing/dictation.
        private func syncDiffIfFinalized(_ textField: UITextField) {
            guard textField.markedTextRange == nil else { return }
            let current = textField.text ?? ""
            guard current != lastSyncedText else { return }

            let oldChars = Array(lastSyncedText)
            let newChars = Array(current)

            var commonPrefix = 0
            let minLen = min(oldChars.count, newChars.count)
            while commonPrefix < minLen && oldChars[commonPrefix] == newChars[commonPrefix] {
                commonPrefix += 1
            }

            let deleteCount = oldChars.count - commonPrefix
            if deleteCount > 0 {
                for _ in 0..<deleteCount {
                    parent.onDeleteBackward()
                }
            }

            if commonPrefix < newChars.count {
                let added = String(newChars[commonPrefix...])
                if !added.isEmpty {
                    parent.onInsertText(added)
                }
            }

            lastSyncedText = current
        }
    }
}

final class DictationTextField: UITextField {
    var onDeleteEmpty: (() -> Void)?

    override func deleteBackward() {
        if (text ?? "").isEmpty {
            onDeleteEmpty?()
            return
        }
        super.deleteBackward()
    }
}
