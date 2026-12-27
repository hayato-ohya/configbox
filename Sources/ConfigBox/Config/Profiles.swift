import Foundation

/// Metadata for one saved configuration profile.
struct ProfileInfo: Codable, Identifiable, Equatable, Hashable {
    var id: UUID
    var name: String
    /// When `true`, this profile is stored at the legacy `config.json` path so existing tools,
    /// scripts, and older ConfigBox builds continue to work seamlessly.
    var isDefault: Bool = false

    init(id: UUID = UUID(), name: String, isDefault: Bool = false) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    }
}

/// Contents of `profiles.json` next to `config.json`.
struct ProfileManifest: Codable, Equatable {
    var activeID: UUID
    var profiles: [ProfileInfo]

    /// Stable ID used when no `profiles.json` exists yet (before the user creates a second profile).
    static let initialDefaultID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    static func defaultManifest(name: String = L("Default")) -> ProfileManifest {
        let info = ProfileInfo(id: initialDefaultID, name: name, isDefault: true)
        return ProfileManifest(activeID: info.id, profiles: [info])
    }
}

enum ProfileError: LocalizedError {
    case emptyName
    case notFound
    case cannotDeleteLastProfile

    var errorDescription: String? {
        switch self {
        case .emptyName: L("Profile name cannot be empty.")
        case .notFound: L("The selected profile could not be found.")
        case .cannotDeleteLastProfile: L("You must keep at least one profile.")
        }
    }
}
