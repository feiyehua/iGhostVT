//
//  KeyboardSettingsSection.swift
//  iGhostVT
//

import SwiftUI

#if !targetEnvironment(macCatalyst)
    struct KeyboardSettingsSection: View {
        @AppStorage(TypingPointerSuppression.key) private var suppressPointerWhileTyping = false

        var body: some View {
            Section {
                NavigationLink {
                    KeyboardBarSettingsView()
                } label: {
                    Text("Accessory Keys")
                }
                NavigationLink {
                    ShortcutsSettingsView()
                } label: {
                    Text("Shortcuts")
                }
                Toggle("Ignore Pointer While Typing", isOn: $suppressPointerWhileTyping)
            } header: {
                Text("Keyboard")
                    .font(DS.Font.caption)
            }
        }
    }
#endif
