import Combine
import Foundation

@main
struct LocalizationTests {
    @MainActor
    static func main() {
        let suite = "Skypro.LocalizationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        var preferences = ["fr", "ZH-Hant", "en"]
        var reads = 0
        func notify() {
            center.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        }

        defaults.set("invalid", forKey: "SDLanguageSetting")
        weak var observed: L10n?
        do {
            let model = L10n(defaults: defaults, notifications: center) {
                reads += 1
                return preferences
            }
            observed = model
            var changes = 0
            model.onChanged = { changes += 1 }
            var labelsDuringChange: [String] = []
            let subscription = model.$lang.dropFirst().sink { _ in
                labelsDuringChange.append(model.systemAutoLabel)
            }
            defer { subscription.cancel() }

            precondition(model.setting == .auto && model.lang == .zh)
            for _ in 0..<1000 { precondition(model.systemAutoLabel == "跟随系统 (中文)") }
            precondition(reads == 1)

            preferences = ["EN-GB", "zh"]
            notify()
            precondition(model.setting == .auto && model.lang == .en)
            precondition(labelsDuringChange == ["跟随系统 (中文)"])
            precondition(model.systemAutoLabel == "System (English)" && changes == 1)
            notify()
            precondition(changes == 1 && reads == 3)

            model.setLanguage(.zh)
            model.setLanguage(.zh)
            precondition(labelsDuringChange.last == "System (English)")
            precondition(model.systemAutoLabel == "跟随系统 (English)" && changes == 2)

            var redraws = 0
            let observer = model.objectWillChange.sink { redraws += 1 }
            preferences = ["zh-CN"]
            notify()
            observer.cancel()
            precondition(redraws == 1 && changes == 2)
            precondition(model.setting == .zh && model.lang == .zh)
            precondition(defaults.string(forKey: "SDLanguageSetting") == "zh")
            precondition(model.systemAutoLabel == "跟随系统 (中文)")

            model.setLanguage(.en)
            precondition(model.systemAutoLabel == "System (中文)")
            model.setLanguage(.auto)
            precondition(model.lang == .zh && model.systemAutoLabel == "跟随系统 (中文)")
            preferences = []
            model.setLanguage(.auto)
            precondition(model.lang == .en && changes == 5)
            precondition(defaults.string(forKey: "SDLanguageSetting") == "auto")
        }
        precondition(observed == nil)
        let before = reads
        notify()
        precondition(reads == before)

        // Direct detectSystemLanguage edge cases (ASCII fast path + non-ASCII grapheme fallback)
        let languageCases: [([String], ResolvedLanguage)] = [
            ([], .en),
            (["fr", "ZH-HK", "en"], .zh),
            (["en-us", "zh"], .en),
            (["zh\u{301}", "en"], .en),
            (["EN\u{301}", "zh"], .zh),
            (["e", "z", "中文", "zh"], .zh),
            (["ja-JP", "de-DE"], .en),
        ]
        for (codes, expected) in languageCases {
            precondition(L10n.detectSystemLanguage(in: codes) == expected,
                         "detectSystemLanguage(\(codes)) != \(expected)")
        }
        print("[PASS] Language cache, locale notifications, manual selection and synchronous reads")
    }
}
