#if os(macOS)
import Foundation

// The precompiled calls in the MCP SDK cannot see the app's DateOrder
// overloads. Bind them locally at link time to the same implementations
// as Foundation, avoiding missing symbols on early macOS 27.2 betas.
// Keep these public for the linker and in a module with a stable name
// across dev and production builds. Remove with scripts/mcp-date.* once
// the SDK stops using these comparisons.
extension Date {
    public static func <= (lhs: Date, rhs: Date) -> Bool {
        lhs.timeIntervalSinceReferenceDate <= rhs.timeIntervalSinceReferenceDate
    }

    public static func >= (lhs: Date, rhs: Date) -> Bool {
        lhs.timeIntervalSinceReferenceDate >= rhs.timeIntervalSinceReferenceDate
    }
}
#endif
