import Foundation

/// User preferences for local indexing behavior (Settings → Local Index).
enum IndexSettings {
    private static let metadataOnlyJSONKey = "drivemind.index.metadataOnlyForJSON"
    private static let jsonTextSizeCapKey = "drivemind.index.jsonTextSizeCapBytes"

    /// When true, Phase 2 skips full-text extraction for `.json` files (metadata still indexed).
    /// Defaults to `true` so giant JSON backup dumps do not stall Chat text search.
    static var metadataOnlyForJSON: Bool {
        get {
            if UserDefaults.standard.object(forKey: metadataOnlyJSONKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: metadataOnlyJSONKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: metadataOnlyJSONKey)
        }
    }

    /// Optional size cap (bytes) for raw JSON text extraction when `metadataOnlyForJSON` is false.
    /// `0` means no extra cap beyond the global index text byte cap.
    static var jsonTextSizeCapBytes: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: jsonTextSizeCapKey)
            return max(0, stored)
        }
        set {
            UserDefaults.standard.set(max(0, newValue), forKey: jsonTextSizeCapKey)
        }
    }
}
