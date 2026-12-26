import SwiftUI

struct ActiveModifiers: Equatable {
    var command = false
    var option = false
    var control = false
    var shift = false

    mutating func clear() {
        command = false
        option = false
        control = false
        shift = false
    }

    mutating func consume() -> [UInt32] {
        var keys = [UInt32]()
        if control { keys.append(MacKeysym.controlLeft) }
        if option { keys.append(MacKeysym.optionLeft) }
        if shift { keys.append(MacKeysym.shiftLeft) }
        if command { keys.append(MacKeysym.commandLeft) }
        clear()
        return keys
    }
}

struct MacKeyBarView: View {
    @Binding var activeModifiers: ActiveModifiers
    let onTapKey: (UInt32) -> Void
    let onShortcut: (UInt32, [UInt32]) -> Void
    let onPasteClipboard: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                modifierButton("⌘", isOn: $activeModifiers.command)
                modifierButton("⌥", isOn: $activeModifiers.option)
                modifierButton("⌃", isOn: $activeModifiers.control)
                modifierButton("⇧", isOn: $activeModifiers.shift)

                Divider()
                    .frame(height: 22)
                    .overlay(Color.white.opacity(0.25))

                keyButton("Esc") { onTapKey(MacKeysym.escape) }
                keyButton("Tab") { onTapKey(MacKeysym.tab) }
                keyButton("←") { onTapKey(MacKeysym.left) }
                keyButton("↓") { onTapKey(MacKeysym.down) }
                keyButton("↑") { onTapKey(MacKeysym.up) }
                keyButton("→") { onTapKey(MacKeysym.right) }
                keyButton("⌫") { onTapKey(MacKeysym.backspace) }
                keyButton("↩") { onTapKey(MacKeysym.returnKey) }

                Divider()
                    .frame(height: 22)
                    .overlay(Color.white.opacity(0.25))

                shortcutButton("⌘Tab") { onShortcut(MacKeysym.tab, [MacKeysym.commandLeft]) }
                shortcutButton("⌘Space") { onShortcut(MacKeysym.space, [MacKeysym.commandLeft]) }
                shortcutButton("⌘W") { onShortcut(UInt32(Character("w").asciiValue!), [MacKeysym.commandLeft]) }
                shortcutButton("⌘R") { onShortcut(UInt32(Character("r").asciiValue!), [MacKeysym.commandLeft]) }

                Divider()
                    .frame(height: 22)
                    .overlay(Color.white.opacity(0.25))

                Button(action: onPasteClipboard) {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial.opacity(0.95))
        .environment(\.colorScheme, .dark)
    }

    private func modifierButton(_ label: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(label)
                .font(.system(size: 16, weight: .semibold))
                .frame(minWidth: 36, minHeight: 34)
                .background(
                    isOn.wrappedValue ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.white.opacity(0.14)),
                    in: RoundedRectangle(cornerRadius: 8)
                )
        }
    }

    private func keyButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(minWidth: 34, minHeight: 34)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func shortcutButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .background(.tint.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
