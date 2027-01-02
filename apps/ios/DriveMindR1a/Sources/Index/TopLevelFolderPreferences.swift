import Foundation

/// Persists which top-level folders are included in indexing, keyed by the drive root bookmark.
enum TopLevelFolderPreferences {
    private static let keyPrefix = "drivemind.index.includedTopLevel."

    static func bookmarkFingerprint(_ data: Data) -> String {
        // Stable across launches (unlike Hasher). Short prefix is enough as a UserDefaults key.
        let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined()
        return "\(hex)_\(data.count)"
    }

    static func storageKey(forBookmarkData data: Data) -> String {
        keyPrefix + bookmarkFingerprint(data)
    }

    static func storageKey(forDriveID driveID: String) -> String {
        keyPrefix + "drive." + driveID
    }

    /// Returns the persisted include map. Missing keys mean "included" (default checked).
    static func includedMap(forBookmarkData data: Data?) -> [String: Bool] {
        let key: String
        if let data {
            key = storageKey(forBookmarkData: data)
        } else {
            key = storageKey(forDriveID: "primary")
        }
        return UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:]
    }

    static func setIncluded(_ included: Bool, folder: String, bookmarkData: Data?) {
        let key: String
        if let bookmarkData {
            key = storageKey(forBookmarkData: bookmarkData)
        } else {
            key = storageKey(forDriveID: "primary")
        }
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:]
        map[folder] = included
        UserDefaults.standard.set(map, forKey: key)
    }

    static func setIncludedMap(_ map: [String: Bool], bookmarkData: Data?) {
        let key: String
        if let bookmarkData {
            key = storageKey(forBookmarkData: bookmarkData)
        } else {
            key = storageKey(forDriveID: "primary")
        }
        UserDefaults.standard.set(map, forKey: key)
    }

    /// Folders explicitly marked excluded. Unmentioned folders are included.
    static func excludedFolders(from map: [String: Bool], knownFolders: [String]) -> Set<String> {
        var excluded = Set<String>()
        for folder in knownFolders {
            if map[folder] == false {
                excluded.insert(folder)
            }
        }
        // Also honor exclusions for folders not currently listed (stale prefs).
        for (name, included) in map where !included {
            excluded.insert(name)
        }
        return excluded
    }

    static func isIncluded(_ folder: String, map: [String: Bool]) -> Bool {
        map[folder] ?? true
    }
}
