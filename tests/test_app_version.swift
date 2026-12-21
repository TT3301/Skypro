import Foundation

@main
struct TestAppVersion {
    private static func checkLabel(_ input: String, _ expected: String) {
        let actual = AppVersion.normalized(input)
        precondition(actual.utf8.elementsEqual(expected.utf8),
                     "normalized(\(input.debugDescription)) gave \(actual.debugDescription), expected \(expected.debugDescription)")
    }

    private static func checkNewer(_ remote: String, _ local: String, _ expected: Bool) {
        let actual = AppVersion.isNewer(remote, than: local)
        precondition(actual == expected,
                     "isNewer(\(remote.debugDescription), than: \(local.debugDescription)) gave \(actual), expected \(expected)")
    }

    // Reference the original Swift Character and Int semantics, normalizing just once.
    private static func referenceParts(_ input: String) -> [Int] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let skip = trimmed.first == "v" || trimmed.first == "V" ? 1 : 0
        let label = String(trimmed.dropFirst(skip).prefix { $0 != "-" })
        checkLabel(input, label)
        var parts = label.split(separator: ".").map { Int($0) ?? 0 }
        // Components are nonnegative. Removing trailing zeros is equivalent to zero padding.
        while parts.last == 0 { parts.removeLast() }
        return parts
    }

    private struct Samples {
        // Fixed seed and generator so that a failure is reproducible.
        private var state: UInt64 = 0x96ac_01da

        mutating func index(_ count: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(count))
        }

        mutating func tag() -> String {
            let starts = ["", "v", "V", "\r\nv", " vv", "\u{2003}", "\u{b}V"]
            let parts = ["", "0", "1", "002", "+4", " 6", "8 ", "x", "9\0", "４",
                         "\u{301}3", "+", "9223372036854775807", "9223372036854775808"]
            let ends = ["", "-beta.5", "+meta", "\t", "\u{a0}", "-\u{301}7", "\u{c}"]
            var tag = starts[index(starts.count)]
            for i in 0..<index(9) {
                if i != 0 { tag += "." }
                tag += index(3) == 0 ? String(index(1000)) : parts[index(parts.count)]
            }
            return tag + ends[index(ends.count)]
        }
    }

    static func main() {
        checkLabel("\r\nV3.09.0-rc.1 \t", "3.09.0")
        checkLabel("v 2.0 -build", " 2.0 ")
        checkLabel("vv12", "v12")
        checkLabel("\u{3000}v2.4\u{2028}", "2.4")
        checkLabel("v\u{301}1-rc", "v\u{301}1")
        checkLabel("9-\u{301}1", "9-\u{301}1")
        checkLabel("V-suffix", "")
        checkLabel("", "")

        checkNewer("v1.10-rc", "1.9.99", true)
        checkNewer("1.2", "1.2.0.0", false)
        checkNewer("1.2.0.0", "1.2", false)
        checkNewer("0.0", "", false)
        checkNewer("vv2", "1", false)
        checkNewer("v 2", "1", false)
        checkNewer("2 -suffix", "1", false)
        checkNewer(".1...+07.", "1.6.99", true)
        checkNewer("1.9+meta", "1.1", false)
        checkNewer("1.２.4", "1.1", false)
        checkNewer("1.\u{301}2.3", "1", false)
        checkNewer("9\0.3", "8", false)
        checkNewer("9223372036854775807", "9223372036854775806", true)
        checkNewer("9223372036854775808.2", "0.2", false)
        checkNewer(String(repeating: "0", count: 200) + "3", "2", true)
        let prefix = String(repeating: "1.", count: 1024)
        checkNewer(prefix + "1", prefix + "2", false)
        checkNewer(prefix + "2", prefix + "1", true)

        var samples = Samples()
        for _ in 0..<5000 {
            let a = samples.tag()
            let b = samples.tag()
            let x = referenceParts(a)
            let y = referenceParts(b)
            checkNewer(a, b, y.lexicographicallyPrecedes(x))
            checkNewer(b, a, x.lexicographicallyPrecedes(y))
        }
        print("[PASS] AppVersion normalization and comparison including 5,000 randomized pairs")
    }
}
