import Combine
import Foundation

enum AppLanguageSetting: String, CaseIterable {
    case auto = "auto"
    case zh   = "zh"
    case en   = "en"
}

enum ResolvedLanguage {
    case zh
    case en
}

@MainActor
final class L10n: ObservableObject {
    static let shared = L10n()
    private static let defaultsKey = "SDLanguageSetting"

    @Published private(set) var setting: AppLanguageSetting
    @Published private(set) var lang: ResolvedLanguage

    var onChanged: (() -> Void)?

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? AppLanguageSetting.auto.rawValue
        let initial = AppLanguageSetting(rawValue: saved) ?? .auto
        self.setting = initial
        self.lang = Self.resolve(initial)
    }

    static func detectSystemLanguage() -> ResolvedLanguage {
        for code in Locale.preferredLanguages {
            let lower = code.lowercased()
            if lower.hasPrefix("zh") {
                return .zh
            }
            if lower.hasPrefix("en") {
                return .en
            }
        }
        return .en
    }

    private static func resolve(_ setting: AppLanguageSetting) -> ResolvedLanguage {
        switch setting {
        case .auto: return detectSystemLanguage()
        case .zh:   return .zh
        case .en:   return .en
        }
    }

    func setLanguage(_ next: AppLanguageSetting) {
        let resolved = Self.resolve(next)
        let changed = (setting != next) || (lang != resolved)
        guard changed else { return }
        setting = next
        lang = resolved
        UserDefaults.standard.set(next.rawValue, forKey: Self.defaultsKey)
        onChanged?()
    }

    func s(_ zh: String, _ en: String) -> String {
        lang == .zh ? zh : en
    }

    var systemAutoLabel: String {
        let sys = Self.detectSystemLanguage() == .zh ? "中文" : "English"
        return s("跟随系统 (\(sys))", "System (\(sys))")
    }
}

// MARK: - Lightweight Semantic Version Comparator

enum AppVersion {
    static var current: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.0.4"
    }

    static func normalized(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        return s
    }

    private static func parts(_ raw: String) -> [Int] {
        normalized(raw)
            .split(separator: ".")
            .map { Int($0) ?? 0 }
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = parts(remote)
        let l = parts(local)
        let count = max(r.count, l.count)
        guard count > 0 else { return false }
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}
