import Foundation

// The macOS 27.2 SDK back-deploys Foundation's `Date` `<=` and `>=`, so
// the app weak-imports them behind a macOS 27.2 check. Early 27.2 betas
// pass that check but don't export them, and the call jumps to address 0.
// App Review rejected the Mac app for that crash on launch. Concrete
// `Date` comparisons in this module pick these overloads instead.
// scripts/check_date_weak_imports.sh keeps the imports out.
extension Date {
    nonisolated static func <= (lhs: Date, rhs: Date) -> Bool {
        lhs.timeIntervalSinceReferenceDate <= rhs.timeIntervalSinceReferenceDate
    }

    nonisolated static func >= (lhs: Date, rhs: Date) -> Bool {
        lhs.timeIntervalSinceReferenceDate >= rhs.timeIntervalSinceReferenceDate
    }
}
