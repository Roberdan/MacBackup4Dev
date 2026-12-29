import Foundation
import NetFS
import Network

/// A NAS shared folder holding the encrypted store (4.4). Hard links cannot be made on an SMB
/// share, but they work inside the sparsebundle stored on it (what Time Machine does), so the
/// engine is unchanged: the share only plays the part of the backup disk.
///
/// The password is never handled by the app: the first connection goes through macOS's own
/// login window ("Ricorda nel Portachiavi"), and later connections without a window find it
/// in the Keychain through macOS's network authentication agent. Nothing goes in arguments.
/// When a connection without a window fails, a backup started from the menu app opens that
/// login window again (`NAS.mayAskForLogin`); a scheduled backup cannot show one and says so.
struct NetworkShare: Equatable, Hashable {
    let host: String
    let share: String
    let user: String

    /// `smb://[user@]host/share`, the form saved in the configuration.
    init?(url text: String) {
        guard let components = URLComponents(string: text), components.scheme?.lowercased() == "smb",
              let host = components.percentEncodedHost, !host.isEmpty else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count == 1, let share = parts.first?.removingPercentEncoding, !share.isEmpty else { return nil }
        self.init(host: host.removingPercentEncoding ?? host, share: share,
                  user: components.percentEncodedUser?.removingPercentEncoding ?? "")
    }

    init(host: String, share: String, user: String) {
        self.host = host
        self.share = share
        self.user = user
    }

    /// From what `statfs` reports for a mounted SMB share: `//user@host/share`
    /// (the user part and `;domain` are optional, the parts may be percent-encoded).
    init?(mountedFrom text: String) {
        guard text.hasPrefix("//") else { return nil }
        let rest = text.dropFirst(2)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var authority = String(rest[..<slash])
        let share = String(rest[rest.index(after: slash)...])
        var user = ""
        if let at = authority.lastIndex(of: "@") {
            user = String(authority[..<at])
            authority = String(authority[authority.index(after: at)...])
            if let semicolon = user.firstIndex(of: ";") { user = String(user[user.index(after: semicolon)...]) }
            if let colon = user.firstIndex(of: ":") { user = String(user[..<colon]) }
        }
        let decodedShare = share.removingPercentEncoding ?? share
        guard !authority.isEmpty, !decodedShare.isEmpty, !decodedShare.contains("/") else { return nil }
        self.init(host: authority.removingPercentEncoding ?? authority, share: decodedShare,
                  user: user.removingPercentEncoding ?? user)
    }

    var url: String {
        let host = NetworkShare.encode(host, .urlHostAllowed)
        let user = self.user.isEmpty ? "" : NetworkShare.encode(self.user, .urlUserAllowed) + "@"
        return "smb://\(user)\(host)/\(NetworkShare.encode(share, .urlPathAllowed))"
    }

    /// Bonjour names have spaces ("Franci MacBook Pro14"): every part is percent-encoded.
    static func encode(_ text: String, _ allowed: CharacterSet) -> String {
        var set = allowed
        set.remove(charactersIn: "/@:;?#")
        return text.addingPercentEncoding(withAllowedCharacters: set) ?? text
    }

    /// The server alone, for macOS's connection window: `smb://host`.
    static func serverURL(_ host: String) -> String {
        if host.contains("://") { return host }
        return "smb://" + encode(host, .urlHostAllowed)
    }

    /// Shown to the user: "MacBackup su UNAS-Pro".
    var label: String { "\(share) su \(NetworkShare.displayHost(host))" }

    static func displayHost(_ host: String) -> String {
        var name = host
        for suffix in ["._smb._tcp.local.", "._smb._tcp.local", ".local.", ".local"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        return name
    }

    /// Same share whatever the spelling of the host (Bonjour name, `.local`, letter case).
    func sameShare(as other: NetworkShare) -> Bool {
        share.caseInsensitiveCompare(other.share) == .orderedSame
            && NetworkShare.displayHost(host).caseInsensitiveCompare(NetworkShare.displayHost(other.host)) == .orderedSame
    }
}

/// Everything that touches the network or the system's mount table: one boundary, replaced
/// in tests (no NAS on CI, and never the user's real shares).
struct NASBoundary {
    /// Mounted SMB shares and where they are mounted.
    var mounted: () -> [(share: NetworkShare, mountPoint: URL)]
    /// Whether the NAS answers on the SMB port within the timeout.
    var reachable: (_ host: String, _ timeout: TimeInterval) -> Bool
    /// Mounts without any window; the password comes from the Keychain. Returns the mount point.
    /// Throws `NAS.Failure.alreadyConnected` when macOS says the folder is already mounted.
    var mountSilently: (_ share: NetworkShare, _ timeout: TimeInterval) throws -> URL
    /// Mounts through macOS's own login window (user name, password, "remember in Keychain").
    var mountWithLogin: (_ share: NetworkShare, _ timeout: TimeInterval) throws -> URL
    var unmount: (_ mountPoint: URL) -> Bool

    static let system = NASBoundary(
        mounted: { NAS.systemMountedShares() },
        reachable: { NAS.systemReachable(host: $0, timeout: $1) },
        mountSilently: { try NAS.systemMount($0, timeout: $1, login: false) },
        mountWithLogin: { try NAS.systemMount($0, timeout: $1, login: true) },
        unmount: { Shell.run("/usr/sbin/diskutil", ["unmount", $0.path], timeout: 60).ok })
}

enum NAS {
    enum Failure: LocalizedError, Equatable {
        case unreachable(String)
        case mountFailed(String, String)
        /// The connection without a window failed and this process cannot show the login window.
        case loginNeeded(String, String)
        case loginCancelled(String)
        /// macOS says the folder is mounted, but not where the configuration expects it.
        case alreadyConnected(String)
        case wrongMountPoint(String, String)
        var errorDescription: String? {
            switch self {
            case .unreachable(let host):
                return "NAS non raggiungibile (\(NetworkShare.displayHost(host))): riprovo quando torni sulla rete di casa"
            case .mountFailed(let label, let why):
                return "Non riesco a collegare \(label) (\(why))"
            case .loginNeeded(let label, let why):
                return "Non riesco a collegare \(label) senza chiedere nome utente e password (\(why)). Avvia un backup dal menu dell'app: macOS li chiede; scegli «Ricorda nel Portachiavi» per i backup notturni"
            case .loginCancelled(let label):
                return "Collegamento a \(label) annullato: nome utente e password non inseriti"
            case .alreadyConnected(let label):
                return "\(label) risulta già collegata, ma non dove la aspetto: scollegala dal Finder e riprovo"
            case .wrongMountPoint(let expected, let actual):
                return "La cartella del NAS è collegata in \(actual) invece di \(expected): scollegala dal Finder e riprovo"
            }
        }
        var isUnreachable: Bool {
            if case .unreachable = self { return true }
            return false
        }
    }

    static var boundary = NASBoundary.system

    /// True in the menu app, where macOS's login window can appear; false in the scheduled CLI.
    static var mayAskForLogin = false
    /// Seconds the person has to type the NAS user name and password.
    static let loginTimeout: TimeInterval = 300

    /// Seconds a mount may take; NetFS alone waits a minute for a NAS that does not answer.
    static let mountTimeout: TimeInterval = 45
    static let reachTimeout: TimeInterval = 3

    /// The NAS shared folder mounted at `folder`, if it is one (a disk gives nil).
    static func share(at folder: URL) -> NetworkShare? {
        boundary.mounted().first { $0.mountPoint.standardized.path == folder.standardized.path }?.share
    }

    /// The folder holding the encrypted store: where the configured share must be mounted.
    static func expectedFolder(_ config: Config) -> URL? {
        config.encryption.setup.map { URL(fileURLWithPath: $0.container).deletingLastPathComponent() }
    }

    /// The one rule saying which mounted SMB folder is the configured share (scar 2026-12-29):
    /// macOS records the address it really connected to, often the NAS's IP address, while the
    /// configuration keeps the Bonjour name chosen in the window (`UNAS-Pro-4._smb._tcp.local`
    /// against `10.10.10.116`). The same folder name mounted where the configuration expects it
    /// is the share whatever the address; elsewhere the address must match as well.
    static func entry(of share: NetworkShare, expected: URL?,
                      in mounted: [(share: NetworkShare, mountPoint: URL)]) -> (share: NetworkShare, mountPoint: URL)? {
        if let expected, let hit = mounted.first(where: {
            $0.mountPoint.standardized.path == expected.standardized.path
                && $0.share.share.caseInsensitiveCompare(share.share) == .orderedSame
        }) { return hit }
        return mounted.first { $0.share.sameShare(as: share) }
    }

    static func mountPoint(of share: NetworkShare, expected: URL? = nil) -> URL? {
        entry(of: share, expected: expected, in: boundary.mounted())?.mountPoint
    }

    /// Makes sure the configured share is mounted where the configuration expects it.
    /// Returns true when this call mounted it (the caller then unmounts it when done).
    /// Without a window first; then, in the menu app, through macOS's login window.
    @discardableResult
    static func ensureMounted(_ share: NetworkShare, expected: URL? = nil) throws -> Bool {
        if let point = mountPoint(of: share, expected: expected) {
            try check(point, expected: expected)
            return false
        }
        guard boundary.reachable(share.host, reachTimeout) else { throw Failure.unreachable(share.host) }
        let point: URL
        do {
            point = try boundary.mountSilently(share, mountTimeout)
        } catch Failure.alreadyConnected {
            // Mounted meanwhile, or by another address of the NAS: find it by the same rule.
            if let found = mountPoint(of: share, expected: expected) { try check(found, expected: expected); return false }
            throw Failure.alreadyConnected(share.label)
        } catch let failure as Failure {
            guard case .mountFailed(_, let why) = failure else { throw failure }
            Log.warn("NAS: \(share.label) non collegata senza finestra (\(why))")
            guard mayAskForLogin else { throw Failure.loginNeeded(share.label, why) }
            Log.info("NAS: chiedo nome utente e password con la finestra di macOS")
            point = try boundary.mountWithLogin(share, loginTimeout)
        }
        Log.info("NAS: \(share.label) collegata in \(point.path)")
        do { try check(point, expected: expected) } catch { _ = boundary.unmount(point); throw error }
        markMountedByApp(NAS.share(at: point) ?? share)
        return true
    }

    private static func check(_ point: URL, expected: URL?) throws {
        guard let expected, expected.standardized.path != point.standardized.path else { return }
        throw Failure.wrongMountPoint(expected.path, point.path)
    }

    /// A share this app connected (for a backup, a restore or the "Disco di backup" window) is
    /// disconnected after the next backup; one the user connected in the Finder is left alone.
    /// The marker holds the address as the mount table shows it: when the folder is later
    /// mounted again by another address (the Finder, the NAS's own app), it is no longer ours.
    static var markerPath: String { EncryptedStore.stateDirectory + "/nas-mounted-by-app" }

    static func markMountedByApp(_ share: NetworkShare?) {
        guard let share else { return }
        try? FileManager.default.createDirectory(atPath: (markerPath as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? share.url.write(toFile: markerPath, atomically: true, encoding: .utf8)
    }

    static func mountedByApp(_ share: NetworkShare, expected: URL? = nil) -> Bool {
        guard let text = try? String(contentsOfFile: markerPath, encoding: .utf8),
              let marked = NetworkShare(url: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let current = entry(of: share, expected: expected, in: boundary.mounted())?.share else { return false }
        return marked.host.caseInsensitiveCompare(current.host) == .orderedSame
            && marked.share.caseInsensitiveCompare(current.share) == .orderedSame
    }

    static func clearMountedByApp() { try? FileManager.default.removeItem(atPath: markerPath) }

    @discardableResult
    static func unmount(_ share: NetworkShare, expected: URL? = nil) -> Bool {
        guard let point = mountPoint(of: share, expected: expected) else { return true }
        if boundary.unmount(point) { Log.info("NAS: \(share.label) scollegata"); return true }
        Log.warn("NAS: \(share.label) non scollegata (in uso?)")
        return false
    }

    /// Closes the store and disconnects the share when this app connected it.
    static func release(_ config: Config) {
        guard let setup = config.encryption.setup, let share = config.encryption.networkShare,
              mountedByApp(share, expected: expectedFolder(config)) else { return }
        if EncryptedStore.close(setup), unmount(share, expected: expectedFolder(config)) { clearMountedByApp() }
    }

    // MARK: - System implementation

    static func systemMountedShares() -> [(share: NetworkShare, mountPoint: URL)] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        var out: [(NetworkShare, URL)] = []
        for i in 0..<Int(count) {
            var entry = buffer[i]
            let type = withUnsafePointer(to: &entry.f_fstypename) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            guard type == "smbfs" else { continue }
            let from = withUnsafePointer(to: &entry.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let on = withUnsafePointer(to: &entry.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            if let share = NetworkShare(mountedFrom: from) { out.append((share, URL(fileURLWithPath: on))) }
        }
        return out
    }

    /// TCP to the SMB port: answers in milliseconds at home, fails fast elsewhere.
    /// A Bonjour name (`UNAS-Pro._smb._tcp.local`) is reached as that service.
    static func systemReachable(host: String, timeout: TimeInterval) -> Bool {
        let endpoint: NWEndpoint
        let bonjour = "._smb._tcp.local"
        let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
        if trimmed.lowercased().hasSuffix(bonjour) {
            endpoint = .service(name: String(trimmed.dropLast(bonjour.count)), type: "_smb._tcp", domain: "local.", interface: nil)
        } else {
            endpoint = .hostPort(host: NWEndpoint.Host(trimmed), port: 445)
        }
        let connection = NWConnection(to: endpoint, using: .tcp)
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: box.ok = true; done.signal()
            case .failed, .cancelled: done.signal()
            default: break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .utility))
        _ = done.wait(timeout: .now() + timeout)
        connection.cancel()
        return box.ok
    }

    /// `login: false` never shows a window (the password must be in the Keychain); `login: true`
    /// lets macOS ask for user name and password, the user name already filled in.
    static func systemMount(_ share: NetworkShare, timeout: TimeInterval, login: Bool) throws -> URL {
        guard let url = URL(string: share.url) else { throw Failure.mountFailed(share.label, "indirizzo non valido") }
        final class Box: @unchecked Sendable { var status: Int32 = ETIMEDOUT; var points: [String] = [] }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let open = NSMutableDictionary()
            open["UIOption"] = login ? "AllowUI" : "NoUI"
            let mount = NSMutableDictionary()
            mount["SoftMount"] = true
            var points: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(url as CFURL, nil, share.user.isEmpty ? nil : share.user as CFString, nil,
                                           open as CFMutableDictionary, mount as CFMutableDictionary, &points)
            box.status = status
            box.points = (points?.takeRetainedValue() as? [String]) ?? []
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            throw Failure.mountFailed(share.label, login ? "nessuna risposta dalla finestra di accesso" : "il NAS non risponde")
        }
        // Already mounted (the Finder, another address of the NAS): `ensureMounted` finds it.
        if box.status == EEXIST { throw Failure.alreadyConnected(share.label) }
        if login, box.status == ECANCELED || box.status == -128 /* userCanceledErr */ {
            throw Failure.loginCancelled(share.label)
        }
        guard box.status == 0, let first = box.points.first else {
            let text = box.status > 0 ? String(cString: strerror(box.status)) : "errore \(box.status)"
            throw Failure.mountFailed(share.label, "\(text), codice \(box.status)")
        }
        return URL(fileURLWithPath: first)
    }

    /// Opens macOS's own window for this NAS: name and password (with "remember in Keychain"),
    /// then the list of its shared folders. `done` gets the mounted folder, or nil.
    static func connectInteractively(host: String, done: @escaping (URL?, String?) -> Void) {
        guard let url = URL(string: NetworkShare.serverURL(host)) else { done(nil, "indirizzo non valido"); return }
        let open = NSMutableDictionary()
        open["UIOption"] = "AllowUI"
        let mount = NSMutableDictionary()
        mount["SoftMount"] = true
        var request: AsyncRequestID?
        let status = NetFSMountURLAsync(url as CFURL, nil, nil, nil, open as CFMutableDictionary,
                                        mount as CFMutableDictionary, &request, DispatchQueue.main) { status, _, points in
            let list = (points as? [String]) ?? []
            if status == 0, let first = list.first { done(URL(fileURLWithPath: first), nil) }
            else if status == ECANCELED || status == -128 /* userCanceledErr */ { done(nil, nil) }
            else { done(nil, String(cString: strerror(status))) }
        }
        if status != 0 { done(nil, String(cString: strerror(status))) }
    }
}

/// NAS that announce file sharing on the local network (Bonjour `_smb._tcp`): UniFi UNAS,
/// Synology, other Macs. Names only; connecting goes through `NAS.connectInteractively`.
final class NASBrowser: ObservableObject {
    @Published private(set) var names: [String] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: "local."), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> String? in
                if case let .service(name, _, _, _) = result.endpoint { return name }
                return nil
            }
            let names = Array(Set(found)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            DispatchQueue.main.async { [weak self, names] in self?.names = names }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() { browser?.cancel(); browser = nil }

    /// The address NetFS and the reachability check both understand for a Bonjour name.
    static func host(forService name: String) -> String { name + "._smb._tcp.local" }
}
