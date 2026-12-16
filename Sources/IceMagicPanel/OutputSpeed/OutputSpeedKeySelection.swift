import Foundation

/// Public key metadata only; never stores API secrets or changes billing.
struct OutputSpeedKeySelection {
    static let preferenceKey = "icemagic.outputSpeed.keyName"
    static let idPreferenceKey = "icemagic.outputSpeed.keyID"
    static let defaultName = "BOM超业务专用"
    private(set) var name: String
    private(set) var keyID: String?
    private(set) var revision = 0

    init(defaults: UserDefaults = .standard) {
        name = Self.cleaned(defaults.string(forKey: Self.preferenceKey) ?? "") ?? Self.defaultName
        keyID = defaults.string(forKey: Self.idPreferenceKey)
    }

    @discardableResult
    mutating func select(_ name: String, defaults: UserDefaults = .standard) -> Bool {
        guard let name = Self.cleaned(name), name != self.name || keyID != nil else { return false }
        self.name = name
        keyID = nil
        defaults.removeObject(forKey: Self.idPreferenceKey)
        revision &+= 1
        defaults.set(name, forKey: Self.preferenceKey)
        return true
    }

    mutating func bind(id: String, name: String, defaults: UserDefaults = .standard) {
        guard !id.isEmpty, let name = Self.cleaned(name) else { return }
        keyID = id
        self.name = name
        defaults.set(name, forKey: Self.preferenceKey)
        defaults.set(id, forKey: Self.idPreferenceKey)
        // Binding/rename does not change selection identity or invalidate its request.
    }

    static func cleaned(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }
}
