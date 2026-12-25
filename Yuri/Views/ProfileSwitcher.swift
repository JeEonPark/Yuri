import SwiftUI

/// Bottom row of the sidebar: one icon per profile, plus a button to add one.
/// Clicking another profile switches to it; clicking the active one edits it.
struct ProfileSwitcher: View {
    @Environment(BrowserStore.self) private var store
    @State private var editingProfileID: UUID?
    @State private var isCreating = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(store.profiles) { profile in
                let isActive = profile.id == store.activeProfileID
                let key = Profile.shortcutDigit(of: profile, in: store.profiles).map { " (⌃\($0))" } ?? ""
                ProfileIcon(profile: profile, isActive: isActive) {
                    if isActive {
                        editingProfileID = profile.id
                    } else {
                        store.activateProfile(profile.id)
                    }
                }
                .help(isActive ? "Edit \(profile.name)" : "Switch to \(profile.name)\(key)")
                .contextMenu {
                    Button("Edit Profile…") { editingProfileID = profile.id }
                    if store.profiles.count > 1 {
                        Divider()
                        Button("Delete Profile…", role: .destructive) { confirmDelete(profile) }
                    }
                }
                // Anchored to the icon itself so the arrow points at the profile being edited.
                .popover(isPresented: editingBinding(for: profile), arrowEdge: .top) {
                    ProfileEditForm(profile: profile, canDelete: store.profiles.count > 1) {
                        store.scheduleSave()
                    } onDelete: {
                        editingProfileID = nil
                        confirmDelete(profile)
                    }
                }
            }
            Spacer(minLength: 0)
            IconButton(systemName: "plus", help: "New Profile") {
                isCreating = true
            }
            .popover(isPresented: $isCreating, arrowEdge: .top) {
                NewProfileForm(symbol: nextSymbol, tint: nextTint) { name, symbol, tint, glass, colorStrength, blur in
                    let profile = store.createProfile(name: name, symbol: symbol, tint: tint, glass: glass, colorStrength: colorStrength)
                    profile.blur = blur
                }
            }
        }
        .frame(height: 30)
    }

    private func editingBinding(for profile: Profile) -> Binding<Bool> {
        Binding(
            get: { editingProfileID == profile.id },
            set: { if !$0, editingProfileID == profile.id { editingProfileID = nil } }
        )
    }

    private var nextSymbol: String {
        Profile.symbols.first { symbol in !store.profiles.contains { $0.symbol == symbol } } ?? "star.fill"
    }

    private var nextTint: ProfileTint {
        ProfileTint.pickerOrder.first { tint in !store.profiles.contains { $0.tint == tint } } ?? .gray
    }

    private func confirmDelete(_ profile: Profile) {
        let alert = NSAlert()
        alert.messageText = "Delete “\(profile.name)”?"
        alert.informativeText = "Its tabs, history, cookies and logins will be removed. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            store.deleteProfile(profile)
        }
    }
}

struct ProfileIcon: View {
    let profile: Profile
    let isActive: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: profile.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isActive ? profile.tint.color : Color.secondary)
                .frame(width: 26, height: 26)
                .background {
                    Circle().fill(isActive ? profile.tint.color.opacity(0.2) : Color.primary.opacity(isHovering ? 0.08 : 0))
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Forms

/// Edits a profile in place: every change shows immediately and is saved as it happens.
struct ProfileEditForm: View {
    @Bindable var profile: Profile
    let canDelete: Bool
    let onChange: () -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ProfileNameField(text: $profile.name, weight: .semibold)

            ProfileAppearanceFields(
                symbol: $profile.symbol, tint: $profile.tint, glass: $profile.glass,
                colorStrength: $profile.colorStrength, blur: $profile.blur
            )

            HStack {
                if canDelete {
                    Button("Delete…", role: .destructive, action: onDelete)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 252)
        .onChange(of: profile.name) { onChange() }
        .onChange(of: profile.symbol) { onChange() }
        .onChange(of: profile.tint) { onChange() }
        .onChange(of: profile.glass) { onChange() }
        .onChange(of: profile.colorStrength) { onChange() }
        .onChange(of: profile.blur) { onChange() }
    }
}

struct NewProfileForm: View {
    @State private var name = ""
    @State var symbol: String
    @State var tint: ProfileTint
    @State private var glass = 1.0
    @State private var colorStrength = 0.5
    @State private var blur = 1.0
    let onCreate: (String, String, ProfileTint, Double, Double, Double) -> Void
    @Environment(\.dismiss) private var dismiss

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Profile")
                .font(.system(size: 13, weight: .semibold))

            ProfileNameField(text: $name)

            ProfileAppearanceFields(symbol: $symbol, tint: $tint, glass: $glass, colorStrength: $colorStrength, blur: $blur)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Create") {
                    onCreate(trimmedName, symbol, tint, glass, colorStrength, blur)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 252)
    }
}

/// A profile's name. `text` includes the letter still being composed (Korean, Japanese…),
/// which SwiftUI's field leaves out: clicking Create or outside the form would lose it.
struct ProfileNameField: NSViewRepresentable {
    @Binding var text: String
    var weight: NSFont.Weight = .regular

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSTextField {
        let field = ComposingTextField(string: text)
        (field.cell as? ComposingTextField.Cell)?.editor.onComposingChange = { [weak field, coordinator = context.coordinator] in
            if let editor = field?.currentEditor() { coordinator.text.wrappedValue = editor.string }
        }
        field.font = .systemFont(ofSize: 13, weight: weight)
        field.placeholderString = "Name"
        field.setAccessibilityLabel("Name")
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        // Never while a letter is being composed (that would cut it off).
        let isComposing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !isComposing, field.stringValue != text { field.stringValue = text }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.currentEditor()?.string ?? field.stringValue
        }
    }
}

/// Icon, color and glass transparency pickers shared by both forms.
struct ProfileAppearanceFields: View {
    @Binding var symbol: String
    @Binding var tint: ProfileTint
    @Binding var glass: Double
    @Binding var colorStrength: Double
    @Binding var blur: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 6), spacing: 6) {
                ForEach(Profile.symbols, id: \.self) { item in
                    Button {
                        symbol = item
                    } label: {
                        Image(systemName: item)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .foregroundStyle(item == symbol ? tint.color : Color.secondary)
                            .background(Circle().fill(item == symbol ? tint.color.opacity(0.2) : Color.primary.opacity(0.05)))
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                }
            }

            ProfileTintPicker(tint: $tint)

            AppearanceSlider(title: "Transparency", low: "Opaque", high: "Clear", value: $glass, tint: tint.color)
            AppearanceSlider(title: "Blur", low: "Sharp", high: "Frosted", value: $blur, tint: tint.color)
            AppearanceSlider(title: "Color", low: "Light", high: "Strong", value: $colorStrength, tint: tint.color, mark: 0.5)
        }
    }
}

/// The colors a profile can have (its form, and Welcome).
struct ProfileTintPicker: View {
    @Binding var tint: ProfileTint
    var columns = 6
    var spacing: CGFloat = 6

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: spacing), count: columns), spacing: 8) {
            ForEach(ProfileTint.pickerOrder, id: \.self) { item in
                Button {
                    tint = item
                } label: {
                    Circle()
                        .fill(item.color)
                        .frame(width: 20, height: 20)
                        .overlay {
                            Circle().strokeBorder(.white, lineWidth: item == tint ? 2 : 0)
                        }
                        .overlay {
                            // White alone is lost on light glass.
                            Circle().inset(by: -1).stroke(.primary.opacity(item == tint ? 0.6 : 0), lineWidth: 1.5)
                        }
                        .frame(width: 30, height: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.rawValue.capitalized)
                .accessibilityAddTraits(item == tint ? .isSelected : [])
            }
        }
    }
}

/// One appearance slider with its name and the words at each end, lined up with the others.
private struct AppearanceSlider: View {
    let title: String
    let low: String
    let high: String
    @Binding var value: Double
    let tint: Color
    var mark: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(low)
                    .frame(width: 44, alignment: .leading)
                GlassSlider(value: $value, tint: tint, mark: mark)
                Text(high)
                    .frame(width: 44, alignment: .trailing)
            }
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
        }
    }
}

/// A plain slider that stays visible on glass: a white knob over a track filled with the tint.
/// The system slider draws its knob in glass, which nearly vanishes inside a dark popover.
struct GlassSlider: View {
    @Binding var value: Double
    var tint: Color
    /// Optional tick for a reference value (e.g. the default).
    var mark: Double?

    private let knob: CGFloat = 16

    var body: some View {
        GeometryReader { proxy in
            let travel = max(proxy.size.width - knob, 1)
            let x = travel * value
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.15))
                    .frame(height: 4)
                if let mark {
                    Capsule()
                        .fill(Color.primary.opacity(0.35))
                        .frame(width: 2, height: 8)
                        .offset(x: travel * mark + knob / 2 - 1)
                }
                Capsule()
                    .fill(tint)
                    .frame(width: x + knob / 2, height: 4)
                Circle()
                    .fill(.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                    .offset(x: x)
            }
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    value = min(1, max(0, (drag.location.x - knob / 2) / travel))
                }
            )
        }
        .frame(height: 18)
    }
}
