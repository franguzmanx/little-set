// One rule for "what may this Mac do now". It is a pure function: same inputs, same answer, no network.
// Failure always falls back to Free. It never falls back to "off".
// Little Set is sold once (interval "once"): a purchase never runs out, whatever the clock says and however long the Mac is offline.
// A subscription (interval "month" or "year") keeps the token life plus the offline grace, so one can come back later.
import Foundation

public enum EffectivePlan: Sendable, Equatable {
    /// Not signed in. Free allowance applies. No account is needed for Free.
    case anonymousFree
    case free(email: String?)
    /// Bought, or a subscription that is confirmed or inside its offline grace.
    case pro(email: String?, confidence: ProConfidence)
    /// A subscription token ran out and so did the offline grace. Behaves as Free until the Mac reconnects. A purchase never lapses.
    case lapsed(email: String?)

    public var isUnlimited: Bool {
        if case .pro = self { return true }
        return false
    }

    public var email: String? {
        switch self {
        case .anonymousFree: nil
        case .free(let e), .pro(let e, _), .lapsed(let e): e
        }
    }
}

public enum ProConfidence: Sendable, Equatable {
    /// Bought once. Unlimited on this Mac for good: no expiry, no grace, offline for years or with a wrong clock.
    case purchased
    /// Token is inside its normal life.
    case verified(until: Date)
    /// Token expired and the Mac could not renew it. Pro still works until `until`.
    case offlineGrace(until: Date)
}

public enum PlanResolver {
    /// The `interval` of a one-time purchase.
    public static let purchaseInterval = "once"

    /// Subscriptions only. Token life is set by the website (proposal: 7 days). Grace is set here (proposal: 30 days).
    /// Longest offline stretch with a subscription intact: token life plus grace, counted from the last successful renewal.
    public static let defaultOfflineGrace: TimeInterval = 30 * 24 * 3600

    public static func resolve(
        claims: EntitlementClaims?,
        now: Date,
        offlineGrace: TimeInterval = defaultOfflineGrace
    ) -> EffectivePlan {
        guard let claims else { return .anonymousFree }
        switch claims.plan {
        case .free:
            return .free(email: claims.email)
        case .pro:
            if claims.interval == purchaseInterval {
                return .pro(email: claims.email, confidence: .purchased)
            }
            if now < claims.expiresAt {
                return .pro(email: claims.email, confidence: .verified(until: claims.expiresAt))
            }
            let graceEnd = claims.expiresAt.addingTimeInterval(offlineGrace)
            if now < graceEnd {
                return .pro(email: claims.email, confidence: .offlineGrace(until: graceEnd))
            }
            return .lapsed(email: claims.email)
        }
    }

    /// The app asks for a new token when the old one is older than this and the Mac is online and idle.
    public static func shouldRenew(claims: EntitlementClaims?, now: Date, minimumAge: TimeInterval = 24 * 3600) -> Bool {
        guard let claims else { return false }
        return now.timeIntervalSince(claims.issuedAt) >= minimumAge
    }
}
