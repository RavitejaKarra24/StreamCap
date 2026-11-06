import Foundation

/// Typed wrapper over `UserDefaults` for everything the control panel remembers
/// between launches. Every read falls back to a caller-supplied default, so a
/// missing or corrupt value degrades to first-launch behaviour instead of failing.
struct Preferences {
    enum Key: String {
        case mode
        case captureTargetKind
        case captureQuality
        case videoCodec
        case fps
        case countdownDuration
        case showsCursor
        case capturesSystemAudio
        case capturesMicrophone
        case reducesMicNoise
        case cancelsEcho
        case systemGain
        case micGain
        case cameraShape
        case cameraLayout
        case tileSize
        case mirrorCamera
        case selectedDisplayID
        case selectedMicID
        case selectedCameraID
        case hidesWindowWhileRecording
        case stopsWhenDiskIsLow
        case tileOriginX
        case tileOriginY
        case regionDisplayID
        case regionX
        case regionY
        case regionWidth
        case regionHeight
        case polishEnabled
        case polishAutoZoom
        case polishZoomStrength
        case polishClickHighlights
        case polishMotionBlur
        case polishBackground
        case polishPadding
        case polishShadow
        case polishSpeed
        case hotKeyToggleRecording
        case hotKeyTogglePause
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Reads

    func bool(_ key: Key, default fallback: Bool) -> Bool {
        defaults.object(forKey: key.rawValue) as? Bool ?? fallback
    }

    func int(_ key: Key, default fallback: Int) -> Int {
        defaults.object(forKey: key.rawValue) as? Int ?? fallback
    }

    func double(_ key: Key, default fallback: Double) -> Double {
        defaults.object(forKey: key.rawValue) as? Double ?? fallback
    }

    func optionalDouble(_ key: Key) -> Double? {
        defaults.object(forKey: key.rawValue) as? Double
    }

    func string(_ key: Key) -> String? {
        defaults.string(forKey: key.rawValue)
    }

    func decode<T: RawRepresentable>(_ key: Key, default fallback: T) -> T where T.RawValue == String {
        guard let raw = defaults.string(forKey: key.rawValue) else { return fallback }
        return T(rawValue: raw) ?? fallback
    }

    func decode<T: RawRepresentable>(_ key: Key, default fallback: T) -> T where T.RawValue == Int {
        guard let raw = defaults.object(forKey: key.rawValue) as? Int else { return fallback }
        return T(rawValue: raw) ?? fallback
    }

    // MARK: - Writes

    func set(_ value: Bool, for key: Key) {
        defaults.set(value, forKey: key.rawValue)
    }

    func set(_ value: Int, for key: Key) {
        defaults.set(value, forKey: key.rawValue)
    }

    func set(_ value: Double, for key: Key) {
        defaults.set(value, forKey: key.rawValue)
    }

    func set(_ value: String?, for key: Key) {
        if let value {
            defaults.set(value, forKey: key.rawValue)
        } else {
            defaults.removeObject(forKey: key.rawValue)
        }
    }

    func set<T: RawRepresentable>(_ value: T, for key: Key) where T.RawValue == String {
        defaults.set(value.rawValue, forKey: key.rawValue)
    }

    func set<T: RawRepresentable>(_ value: T, for key: Key) where T.RawValue == Int {
        defaults.set(value.rawValue, forKey: key.rawValue)
    }
}
