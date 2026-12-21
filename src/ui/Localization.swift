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
    private(set) var systemAutoLabel: String

    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private let preferredLanguages: () -> [String]
    private var systemLanguage: ResolvedLanguage
    private var localeObserver: NSObjectProtocol?
    var onChanged: (() -> Void)?

    init(defaults: UserDefaults = .standard,
         notifications: NotificationCenter = .default,
         preferredLanguages: @escaping () -> [String] = { Locale.preferredLanguages }) {
        self.defaults = defaults
        self.notifications = notifications
        self.preferredLanguages = preferredLanguages
        let saved = defaults.string(forKey: Self.defaultsKey) ?? AppLanguageSetting.auto.rawValue
        let initial = AppLanguageSetting(rawValue: saved) ?? .auto
        let system = Self.detectSystemLanguage(in: preferredLanguages())
        self.systemLanguage = system
        self.setting = initial
        let resolved = Self.resolve(initial, system: system)
        self.lang = resolved
        self.systemAutoLabel = Self.autoLabel(in: resolved, system: system)
        localeObserver = notifications.addObserver(forName: NSLocale.currentLocaleDidChangeNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemLanguageChanged() }
        }
    }

    deinit {
        if let localeObserver { notifications.removeObserver(localeObserver) }
    }

    static func detectSystemLanguage(in languages: [String] = Locale.preferredLanguages) -> ResolvedLanguage {
        for code in languages {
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

    private static func resolve(_ setting: AppLanguageSetting, system: ResolvedLanguage) -> ResolvedLanguage {
        switch setting {
        case .auto: return system
        case .zh:   return .zh
        case .en:   return .en
        }
    }

    private func systemLanguageChanged() {
        let system = Self.detectSystemLanguage(in: preferredLanguages())
        guard system != systemLanguage else { return }
        let followsSystem = setting == .auto
        if followsSystem { lang = system }
        else { objectWillChange.send() } // Only the Auto label changes.
        systemLanguage = system
        systemAutoLabel = Self.autoLabel(in: lang, system: system)
        if followsSystem { onChanged?() }
    }

    func setLanguage(_ next: AppLanguageSetting) {
        if next == setting {
            if next == .auto { systemLanguageChanged() }
            return
        }
        let system = next == .auto ? Self.detectSystemLanguage(in: preferredLanguages()) : systemLanguage
        let resolved = Self.resolve(next, system: system)
        setting = next
        if lang != resolved { lang = resolved }
        systemLanguage = system
        systemAutoLabel = Self.autoLabel(in: resolved, system: system)
        defaults.set(next.rawValue, forKey: Self.defaultsKey)
        onChanged?()
    }

    func s(_ zh: String, _ en: String) -> String {
        lang == .zh ? zh : en
    }

    // Rebuild only on a language change. Synchronous @Published subscribers
    // may read the old label during willSet but cannot write it back.
    private static func autoLabel(in language: ResolvedLanguage, system: ResolvedLanguage) -> String {
        let name = system == .zh ? "中文" : "English"
        return language == .zh ? "跟随系统 (\(name))" : "System (\(name))"
    }
}

// MARK: - Lightweight Semantic Version Comparator

enum AppVersion {
    static var current: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.0.4"
    }

    // Only borrow UTF-8 storage inside withUTF8. Non-ASCII tags need Swift's
    // Character boundaries (for example a dash with a combining mark).
    private typealias Bytes = Slice<UnsafeBufferPointer<UInt8>>

    private static func asciiLabel(_ buffer: UnsafeBufferPointer<UInt8>) -> Bytes? {
        guard buffer.allSatisfy({ $0 < 128 }) else { return nil }
        func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
        var label = buffer[...]
        while let first = label.first, isSpace(first) { label.removeFirst() }
        while let last = label.last, isSpace(last) { label.removeLast() }
        if label.first == UInt8(ascii: "v") || label.first == UInt8(ascii: "V") {
            label.removeFirst()
        }
        return label.prefix { $0 != UInt8(ascii: "-") }
    }

    static func normalized(_ raw: String) -> String {
        var copy = raw
        let ascii = copy.withUTF8 { buffer -> String? in
            guard let label = asciiLabel(buffer) else { return nil }
            if label.count == buffer.count { return raw }
            return String(decoding: label, as: UTF8.self)
        }
        if let ascii { return ascii }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        return s
    }

    // Mirror split(separator: ".").map { Int($0) ?? 0 } without materializing
    // an array. Consume the entire component even on overflow or invalid text.
    private static func nextNumber(_ label: inout Bytes) -> Int? {
        let dot = UInt8(ascii: ".")
        while label.first == dot { label.removeFirst() }
        guard !label.isEmpty else { return nil }
        if label.first == UInt8(ascii: "+") { label.removeFirst() }
        var value = 0
        var invalid = false
        while let byte = label.first, byte != dot {
            label.removeFirst()
            let digit = Int(byte) - Int(UInt8(ascii: "0"))
            let (scaled, overflow) = value.multipliedReportingOverflow(by: 10)
            let (sum, carry) = scaled.addingReportingOverflow(digit)
            if !(0...9).contains(digit) || overflow || carry { invalid = true }
            value = sum
        }
        return invalid ? 0 : value
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        var a = remote, b = local
        let result: Bool? = a.withUTF8 { left in
            b.withUTF8 { right in
                guard var r = asciiLabel(left), var l = asciiLabel(right) else { return nil }
                while !r.isEmpty || !l.isEmpty {
                    let rv = nextNumber(&r) ?? 0
                    let lv = nextNumber(&l) ?? 0
                    if rv != lv { return rv > lv }
                }
                return false
            }
        }
        if let result { return result }

        func parts(_ raw: String) -> [Int] {
            var numbers = normalized(raw).split(separator: ".").map { Int($0) ?? 0 }
            while numbers.last == 0 { numbers.removeLast() }
            return numbers
        }
        return parts(local).lexicographicallyPrecedes(parts(remote))
    }
}
