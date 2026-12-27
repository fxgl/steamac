import SwiftUI

/// The Mac compatibility badge of a game in Settings > Games: one answer at a glance, built only from
/// ratings the project already collects, never from Steam or other sources.
///
/// Sources: the player's own rating on this Mac (game-stats.json: works offline and with sharing off)
/// and, only after the player clicked Get Recommendation or Retry (GameRecommendations), the
/// community ratings the statistics service returned for Macs that are not better than this one
/// (`ratings` of GET /v1/games/<appid> with the My Mac filters). Nothing is fetched for the badge on
/// its own. The rule (manual/settings.md, "Mac compatibility badge"):
///  1. This Mac's rating is "Starts, but unplayable" or "Does not start": red, whatever others say.
///  2. Any community rating (the service keeps one per install and game): the statistics page's
///     verdict (docs/assets/games.js `verdict()`), so the launcher and the page never disagree: the
///     rating most players gave, ties going to the earlier of well, issues, unplayable, no_start;
///     unplayable and no_start are both red.
///  3. This Mac's rating is "Runs well" or "Playable with issues": green or yellow.
///  4. Otherwise: not rated yet. Sessions alone never colour the badge: a window appearing is not
///     evidence that a game plays (an error dialog opens one too), nor its absence that it cannot start.
struct MacCompatibility: Equatable {
    enum Tier: Equatable { case runsWell, knownIssues, unplayable, notRated }

    /// Rating counts per game from the statistics service, each from a different install.
    struct Ratings: Decodable, Equatable {
        var well = 0, issues = 0, unplayable = 0, noStart = 0
        var total: Int { well + issues + unplayable + noStart }

        enum CodingKeys: String, CodingKey { case well, issues, unplayable, noStart = "no_start" }

        init(well: Int = 0, issues: Int = 0, unplayable: Int = 0, noStart: Int = 0) {
            (self.well, self.issues, self.unplayable, self.noStart) = (well, issues, unplayable, noStart)
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            well = try c.decodeIfPresent(Int.self, forKey: .well) ?? 0
            issues = try c.decodeIfPresent(Int.self, forKey: .issues) ?? 0
            unplayable = try c.decodeIfPresent(Int.self, forKey: .unplayable) ?? 0
            noStart = try c.decodeIfPresent(Int.self, forKey: .noStart) ?? 0
        }
    }

    let tier: Tier
    /// The tooltip: which ratings the badge comes from.
    let reason: String

    /// The rule above. `community` is nil until the player asked the service (and after the Games tab reopens).
    static func tier(local: GameRating?, community: Ratings?) -> Tier {
        if local == .unplayable || local == .noStart { return .unplayable }
        if let c = community, c.total > 0 {
            // games.js verdict(): a later rating wins only with strictly more players.
            var verdict = (GameRating.well, c.well)
            for (rating, count) in [(GameRating.issues, c.issues), (.unplayable, c.unplayable), (.noStart, c.noStart)]
            where count > verdict.1 { verdict = (rating, count) }
            switch verdict.0 {
            case .well: return .runsWell
            case .issues: return .knownIssues
            case .unplayable, .noStart: return .unplayable
            }
        }
        switch local {
        case .well: return .runsWell
        case .issues: return .knownIssues
        default: return .notRated
        }
    }

    init(local: GameRating?, sessions: Int, community: Ratings?) {
        tier = MacCompatibility.tier(local: local, community: community)
        var lines: [String] = []
        if let local {
            lines.append(String(localized: "Your rating on this Mac: \(local.title).", comment: "Mac compatibility badge tooltip"))
        } else if sessions > 0 {
            lines.append(String(localized: "You have played this game on this Mac but not rated it yet.", comment: "Mac compatibility badge tooltip"))
        } else {
            lines.append(String(localized: "This game has no rating on this Mac yet.", comment: "Mac compatibility badge tooltip"))
        }
        if let c = community {
            if c.total > 0 {
                lines.append(String(localized: "Ratings from Macs like yours or smaller, \(c.total) in all: runs well \(c.well), playable with issues \(c.issues), unplayable \(c.unplayable), does not start \(c.noStart).",
                                    comment: "Mac compatibility badge tooltip; total ratings, then the count of each rating"))
            } else {
                lines.append(String(localized: "No ratings from Macs like yours or smaller yet.", comment: "Mac compatibility badge tooltip"))
            }
        } else {
            lines.append(String(localized: "Get Recommendation also fetches ratings from Macs like yours or smaller.", comment: "Mac compatibility badge tooltip"))
        }
        reason = lines.joined(separator: "\n")
    }

    var title: String {
        switch tier {
        case .runsWell: return GameRating.well.title
        case .knownIssues: return String(localized: "Known issues", comment: "Mac compatibility badge")
        case .unplayable: return String(localized: "Unplayable / won't start", comment: "Mac compatibility badge")
        case .notRated: return String(localized: "Not rated yet", comment: "Mac compatibility badge")
        }
    }

    /// --selftest-settings: the tier rule.
    static func selfCheck() -> [String] {
        typealias R = Ratings
        let cases: [(GameRating?, R?, Tier, String)] = [
            (nil, nil, .notRated, "nothing known"),
            (.well, nil, .runsWell, "own rating only"),
            (.issues, nil, .knownIssues, "own rating only"),
            (.unplayable, nil, .unplayable, "own rating only"),
            (.noStart, R(well: 9), .unplayable, "own no_start overrides the community"),
            (.unplayable, R(well: 9), .unplayable, "own unplayable overrides the community"),
            (.well, R(well: 1, issues: 3), .knownIssues, "community wins over an own good rating"),
            (nil, R(well: 1), .runsWell, "one community rating counts, as on the statistics page"),
            (.issues, R(), .knownIssues, "no community ratings: own rating"),
            (nil, R(well: 9, issues: 3), .runsWell, "community majority"),
            (nil, R(well: 2, issues: 2), .runsWell, "tie goes to the earlier rating, as games.js verdict()"),
            (nil, R(well: 8, issues: 8, unplayable: 4, noStart: 4), .runsWell, "unplayable and no_start are not added up"),
            (nil, R(well: 1, unplayable: 3, noStart: 2), .unplayable, "unplayable majority"),
            (nil, R(issues: 1, noStart: 2), .unplayable, "no_start majority is red too"),
            (nil, R(), .notRated, "no reports"),
        ]
        var failures: [String] = []
        for (local, community, want, what) in cases where tier(local: local, community: community) != want {
            failures.append("mac compatibility: \(what): \(local?.rawValue ?? "-") \(String(describing: community)) gave \(tier(local: local, community: community))")
        }
        let data = Data(#"{"appid":42,"installs":3,"ratings":{"well":2,"issues":1,"unplayable":0,"no_start":0},"recommended":null}"#.utf8)
        if (try? JSONDecoder().decode(GameRecommendation.Response.self, from: data))?.ratings != R(well: 2, issues: 1) {
            failures.append("mac compatibility: ratings decoding")
        }
        if MacCompatibility(local: nil, sessions: 0, community: R(well: 9, issues: 3)).reason.split(separator: "\n").count != 2 {
            failures.append("mac compatibility: tooltip names both sources")
        }
        return failures
    }
}

/// The badge itself, styled like Steam Deck compatibility labels: icon and verdict in a tinted capsule.
struct MacCompatibilityBadge: View {
    let compatibility: MacCompatibility

    private var symbol: String {
        switch compatibility.tier {
        case .runsWell: return "checkmark.circle.fill"
        case .knownIssues: return "exclamationmark.circle.fill"
        case .unplayable: return "xmark.octagon.fill"
        case .notRated: return "questionmark.circle"
        }
    }

    private var color: Color {
        switch compatibility.tier {
        case .runsWell: return .green
        case .knownIssues: return .yellow
        case .unplayable: return .red
        case .notRated: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(verbatim: compatibility.title)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(compatibility.tier == .notRated ? Color.clear : color.opacity(0.18)))
        .overlay(Capsule().strokeBorder(color.opacity(compatibility.tier == .notRated ? 0.6 : 0.35), lineWidth: 1))
        .fixedSize()
        .help(compatibility.reason)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(compatibility.title)
        .accessibilityHint(compatibility.reason)
    }
}
