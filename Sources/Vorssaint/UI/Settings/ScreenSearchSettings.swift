// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// Screen Search's section on the Quick tools page.
struct ScreenSearchSettingsSection: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var permissions = Permissions.shared
    @ObservedObject private var service = ScreenSearchService.shared
    @AppStorage(DefaultsKey.screenSearchShortcutEnabled) private var shortcutEnabled = false
    @AppStorage(DefaultsKey.screenSearchTextProvider)
    private var textProvider = ScreenSearchTextProvider.fallback.rawValue
    @AppStorage(DefaultsKey.screenSearchImageProvider)
    private var imageProvider = ScreenSearchImageProvider.fallback.rawValue

    private var strings: ScreenSearchFeatureStrings { FeatureStrings.screenSearch(l10n.language) }

    var body: some View {
        Section {
            Button {
                ScreenSearchService.shared.start()
            } label: {
                Label(strings.searchNow, systemImage: AppFeature.screenSearch.symbolName)
            }
            Text(strings.settingsCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle(l10n.s.quickToolShortcutToggle, isOn: $shortcutEnabled)
                .onChange(of: shortcutEnabled) { _, _ in
                    ScreenSearchService.shared.syncWithPreferences()
                }
            ShortcutPreferenceRow(role: .screenSearch, isEnabled: shortcutEnabled) {
                ScreenSearchService.shared.syncWithPreferences()
            }
            if shortcutEnabled, service.shortcutRegistrationFailed {
                Text(l10n.s.shortcutUnavailable)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Picker(strings.textProvider, selection: Binding(
                get: { ScreenSearchTextProvider.sanitized(textProvider).rawValue },
                set: { textProvider = $0 })) {
                ForEach(ScreenSearchTextProvider.allCases) { provider in
                    Text(provider.displayName).tag(provider.rawValue)
                }
            }
            Picker(strings.imageProvider, selection: Binding(
                get: { ScreenSearchImageProvider.sanitized(imageProvider).rawValue },
                set: { imageProvider = $0 })) {
                ForEach(ScreenSearchImageProvider.allCases) { provider in
                    Text(provider.displayName).tag(provider.rawValue)
                }
            }
            Text(strings.imageProviderCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !permissions.screenRecording {
                PermissionRow(kind: .screenRecording)
            }
        } header: {
            Text(strings.title)
        }
        .settingsFormSectionAnchor(.screenSearch)
    }
}
