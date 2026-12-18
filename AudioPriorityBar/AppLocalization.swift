import AudioPriorityCore
import Foundation
import SwiftUI

/// Resolves app-owned translations from the compiled String Catalog without
/// modifying macOS's `AppleLanguages` preference.
///
/// Using `LocalizedStringResource` lets Xcode's `SWIFT_EMIT_LOC_STRINGS`
/// extract AppKit and model strings alongside SwiftUI views automatically.
enum AppLocalization {
    static let supportedCodes = ["en", "fr", "zh-Hans"]

    static func normalizeCode(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower == "fr" || lower.hasPrefix("fr-") || lower.hasPrefix("fr_") {
            return "fr"
        }
        if lower.hasPrefix("zh-hans")
            || lower.hasPrefix("zh_hans")
            || lower == "zh-cn"
            || lower == "zh_cn"
            || lower == "zh-sg"
            || lower == "zh_sg" {
            return "zh-Hans"
        }
        return "en"
    }

    static func resolvedCode(
        for language: AppLanguage,
        preferredLocalizations: [String] = Bundle.main.preferredLocalizations
    ) -> String {
        switch language {
        case .system:
            return preferredLocalizations.first.map(normalizeCode) ?? "en"
        case .en:
            return "en"
        case .fr:
            return "fr"
        case .zhHans:
            return "zh-Hans"
        }
    }

    static func locale(for language: AppLanguage, in root: Bundle = .main) -> Locale {
        Locale(identifier: resolvedCode(for: language, preferredLocalizations: root.preferredLocalizations))
    }

    static func text(
        _ resource: LocalizedStringResource,
        language: AppLanguage,
        in root: Bundle = .main
    ) -> String {
        let targetLocale = locale(for: language, in: root)
        if root === Bundle.main {
            var localized = resource
            localized.locale = targetLocale
            return String(localized: localized)
        }
        return String(localized: LocalizedStringResource(
            String.LocalizationValue(resource.key),
            table: resource.table,
            locale: targetLocale,
            bundle: .atURL(root.bundleURL)
        ))
    }

    static func relativeDate(
        _ date: Date,
        to now: Date = Date(),
        language: AppLanguage,
        in root: Bundle = .main
    ) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale(for: language, in: root)
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .named
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

/// Observes `model.appLanguage` inside `body` so retained `NSHostingView` and
/// `NSHostingController` roots re-render live when the user switches language.
struct LocalizedRoot<Content: View>: View {
    @Bindable var model: AppModel
    let content: () -> Content

    var body: some View {
        content()
            .environment(\.locale, model.effectiveLocale)
    }
}
