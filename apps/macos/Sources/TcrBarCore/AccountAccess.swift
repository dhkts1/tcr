import Foundation

/// What Anthropic's model selector says one account has access to: its verification programs
/// and the models it may pick. Mirrors `tcr_status_wire::AccountAccess`; see its doc-comment
/// for the request and the measurements behind each shape.
public struct AccountAccess: Decodable, Equatable, Sendable {
    /// The programs the account is in. `[]` is "none". `nil` is "Anthropic answered without
    /// saying", which must never render as "none".
    public let programs: [MemberProgram]?
    /// Model ids the account may pick (`claude-mythos-5-2`, ...).
    public let models: [String]

    public init(programs: [MemberProgram]?, models: [String]) {
        self.programs = programs
        self.models = models
    }

    private enum CodingKeys: String, CodingKey { case programs, models }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        programs = try c.decodeIfPresent([MemberProgram].self, forKey: .programs)
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? []
    }

    /// The name the endpoint gives the Cyber Verification Program
    /// (`tcr_status_wire::CYBER_VERIFICATION_PROGRAM`).
    public static let cyberVerificationProgram = "Cyber Verification Program"

    /// The Cyber Verification Program entry, when the account is in it.
    public var cyberVerification: MemberProgram? {
        programs?.first { $0.name == Self.cyberVerificationProgram }
    }

    /// The Mythos models the account may pick, in the selector's order.
    public var mythosModels: [String] {
        models.filter { $0.hasPrefix("claude-mythos") }
    }
}

/// One program an account is in: its name and the lines Claude Code prints under it.
public struct MemberProgram: Decodable, Equatable, Sendable {
    public let name: String
    public let lines: [String]

    public init(name: String, lines: [String]) {
        self.name = name
        self.lines = lines
    }

    private enum CodingKeys: String, CodingKey { case name, lines }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        lines = try c.decodeIfPresent([String].self, forKey: .lines) ?? []
    }

    /// The access level, the first sentence of the first line ("Defense Access"); `nil` when
    /// there is none. Same rule as `tcr_status_wire::MemberProgram::level`.
    public var level: String? {
        guard let first = lines.first, let dot = first.firstIndex(of: ".") else { return nil }
        let level = first[..<dot].trimmingCharacters(in: .whitespaces)
        return level.isEmpty ? nil : level
    }
}
