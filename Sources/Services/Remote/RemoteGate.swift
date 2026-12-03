import Foundation

/// Who the remote door lets in (docs/remote.md section 3): the name the request was sent to, the tailnet identity
/// `tailscale serve` put on it, the origin of the page that sent it, and the device's cookie. The device's part is
/// `RemoteDevices`; this is the rest, and it reads nothing but the request.
public struct RemoteGate: Equatable, Sendable {
    /// The door's name as a browser shows it: the Mac's name in the tailnet, with a port when `tailscale serve`
    /// publishes on one other than 443. Lower case.
    public let authority: String
    /// The person's login in the tailnet. Lower case.
    public let login: String

    public enum Refusal: String, Equatable, Sendable { case host, login, origin, device }

    public static let cookieName = "__Host-sprava-device"

    /// Nil when the name is not a host name with an optional port, or the login is empty or not plain ASCII: a door
    /// set up with either would let in nobody or anybody.
    public init?(authority: String, login: String) {
        let authority = authority.lowercased(), login = login.lowercased()
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.first, !host.isEmpty, host.utf8.count <= 253, host.contains("."),
              !host.hasPrefix("."), !host.hasSuffix("."), !host.hasPrefix("-"),
              host.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d || $0 == 0x2e }),
              parts.count == 1 || (!parts[1].isEmpty && parts[1].utf8.count <= 5 && parts[1].utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }),
              !login.isEmpty, login.utf8.count <= 320, login.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else { return nil }
        self.authority = authority
        self.login = login
    }

    /// Checks 1 and 2, for every request: it was sent to this door's name, and through the person's own tailnet
    /// identity. `tailscale serve` removes an identity header a client sent and writes its own; traffic with no
    /// identity (a tagged device, Funnel) has none, and someone the Mac was shared with has their own, not this one.
    /// A login in any form but plain ASCII is not compared: it is refused.
    public func arrival(_ request: RemoteRequest) -> Refusal? {
        guard request.header("host")?.lowercased() == authority else { return .host }
        guard let offered = request.header("tailscale-user-login"), offered.lowercased() == login else { return .login }
        return nil
    }

    /// Check 4, for every request that reads or changes a binder: the page that sent it is this door's own. A cookie
    /// does not tell this page from another service of the same Mac or tailnet; the origin does.
    public func sameOrigin(_ request: RemoteRequest) -> Bool {
        request.header("origin")?.lowercased() == "https://" + authority
    }

    /// The device's cookie on a request, when it carries exactly one of that name.
    public static func cookie(of request: RemoteRequest) -> String? {
        let found = (request.header("cookie") ?? "").split(separator: ";").compactMap { pair -> String? in
            let pair = pair.trimmingCharacters(in: .whitespaces)
            guard pair.hasPrefix(cookieName + "=") else { return nil }
            return String(pair.dropFirst(cookieName.count + 1))
        }
        return found.count == 1 && !found[0].isEmpty ? found[0] : nil
    }

    /// The header that gives a device its cookie: for this host only, never read by a script, never sent from
    /// another site, and kept for a year, well past which the person can sign the device in again.
    public static func setCookie(_ value: String) -> String {
        "\(cookieName)=\(value); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=31536000"
    }
}
