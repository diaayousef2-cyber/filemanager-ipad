import Foundation
import FileManagerCore

/// How the browser names itself to websites: exactly as Safari on this iPad does. A web view alone ends its
/// name after "(KHTML, like Gecko)", which sites cannot place; Google, for one, then serves its basic, older
/// pages (its old video results among them), and some sites call the browser unsupported.
enum BrowserIdentity {
    /// Safari's version is the system's, as "26.2" (or "26.0").
    static let version: String = {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return "\(system.majorVersion).\(system.minorVersion)"
    }()

    /// Added after WebKit's own part in the desktop version, as in Safari on a Mac.
    static let desktopName = "Version/\(version) Safari/605.1.15"
    /// The whole desktop name, for requests the app makes itself (downloads).
    static let desktopAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) " + desktopName

    /// Safari on iPhone, for websites that keep their best mobile version for phones.
    static let phoneAgent: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(version.majorVersion)_\(version.minorVersion) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(Self.version) Mobile/15E148 Safari/604.1"
    }()

    /// The name to send for resolved options: nil keeps WebKit's own (desktop, with Safari's part added).
    static func agent(for options: BrowserResolvedOptions) -> String? {
        switch options.agent {
        case .automatic: options.websiteMode == .mobile ? mobileAgent : nil
        case .safariMac: desktopAgent
        case .safariPad: mobileAgent
        case .safariPhone: phoneAgent
        case .custom: options.customAgent
        default: options.agent.fixedName
        }
    }

    /// The whole name of the mobile version, as Safari on iPad sends it.
    static let mobileAgent: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let system = version.patchVersion > 0 ? "\(version.majorVersion)_\(version.minorVersion)_\(version.patchVersion)" : "\(version.majorVersion)_\(version.minorVersion)"
        return "Mozilla/5.0 (iPad; CPU OS \(system) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(Self.version) Mobile/15E148 Safari/604.1"
    }()
}
