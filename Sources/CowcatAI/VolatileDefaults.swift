import Foundation

/// A throwaway `UserDefaults` for tests.
///
/// `UserDefaults(suiteName:)` writes a real plist into `~/Library/Preferences`,
/// and `removePersistentDomain(forName:)` does not reliably remove it: cfprefsd
/// recreates the file, so every self-test run left another domain behind in the
/// user's preferences (`cowcat_ai.discovery.test`, `cowcat_ai.wake.test`,
/// `cowcat.ai-sensitive-test-<uuid>`). This subclass keeps the same API with the
/// storage in memory: no file, no cleanup step, nothing to leak.
final class VolatileDefaults: UserDefaults {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        return storage[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock(); defer { lock.unlock() }
        if let value {
            storage[defaultName] = value
        } else {
            storage.removeValue(forKey: defaultName)
        }
    }

    override func removeObject(forKey defaultName: String) {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        switch storage[defaultName] {
        case let flag as Bool: return flag
        case let number as NSNumber: return number.boolValue
        case let text as String: return (text as NSString).boolValue
        default: return false
        }
    }

    override func integer(forKey defaultName: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        switch storage[defaultName] {
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text) ?? 0
        default: return 0
        }
    }

    override func double(forKey defaultName: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        switch storage[defaultName] {
        case let number as NSNumber: return number.doubleValue
        case let text as String: return Double(text) ?? 0
        default: return 0
        }
    }

    override func string(forKey defaultName: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[defaultName] as? String
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        return storage[defaultName] as? [String]
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
