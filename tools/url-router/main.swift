import AppKit
import Foundation

enum RouteTarget: String {
    case gfe
    case gfeMsteams = "gfe-msteams"
    case local
    case msteams
}

struct HostRule {
    let target: RouteTarget
    let wildcard: Bool
    let hostPattern: String
    let pathPrefix: String?

    func matches(url: URL, host: String) -> Bool {
        let h = host.lowercased()
        let hostMatch = wildcard ? h.hasSuffix("." + hostPattern) : (h == hostPattern)
        guard hostMatch else { return false }

        guard let prefix = pathPrefix else { return true }
        let path = url.path.lowercased()
        if path == prefix || path.hasPrefix(prefix + "/") {
            return true
        }
        // Teams /dl/launcher wraps deep links in ?url=%2F_%23%2Fl%2Fmeetup-join%2F...
        if path.hasPrefix("/dl/launcher"),
           let q = url.query?.removingPercentEncoding?.lowercased(),
           q.contains(prefix + "/") || q.hasSuffix(prefix) {
            return true
        }
        return false
    }
}

func loadRules(from path: String) -> [HostRule] {
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
        return []
    }
    var rules: [HostRule] = []
    for rawLine in content.components(separatedBy: .newlines) {
        let stripped = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? ""
        var line = stripped.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if line.isEmpty { continue }

        var target: RouteTarget = .gfe
        if let arrow = line.range(of: "->") {
            let rhs = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            guard let parsed = RouteTarget(rawValue: rhs) else { continue }
            target = parsed
            line = String(line[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("!") {
            target = .local
            line.removeFirst()
            line = line.trimmingCharacters(in: .whitespaces)
        }
        if line.isEmpty { continue }

        let hostPart: String
        let pathPrefix: String?
        if let slashIdx = line.firstIndex(of: "/") {
            hostPart = String(line[..<slashIdx])
            var p = String(line[slashIdx...])
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            pathPrefix = p
        } else {
            hostPart = line
            pathPrefix = nil
        }

        if hostPart.hasPrefix("*.") {
            let suffix = String(hostPart.dropFirst(2))
            if !suffix.isEmpty {
                rules.append(HostRule(target: target, wildcard: true, hostPattern: suffix, pathPrefix: pathPrefix))
            }
        } else if !hostPart.isEmpty {
            rules.append(HostRule(target: target, wildcard: false, hostPattern: hostPart, pathPrefix: pathPrefix))
        }
    }
    return rules
}

func route(url: URL, rules: [HostRule]) -> RouteTarget {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = url.host?.lowercased(), !host.isEmpty else {
        return .local
    }
    for rule in rules {
        if rule.matches(url: url, host: host) {
            return rule.target
        }
    }
    return .local
}

/// Converts a Teams meeting https:// URL (including /dl/launcher wrappers) into msteams://
func rewriteToMSTeams(_ url: URL) -> URL {
    let host = url.host ?? "teams.microsoft.com"
    if url.path.lowercased().hasPrefix("/dl/launcher"),
       let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
       let wrapped = comps.queryItems?.first(where: { $0.name.lowercased() == "url" })?.value {
        var inner = wrapped
        if inner.hasPrefix("/_#") { inner = String(inner.dropFirst(3)) }
        else if inner.hasPrefix("#") { inner = String(inner.dropFirst(1)) }
        if !inner.hasPrefix("/") { inner = "/" + inner }
        if let direct = URL(string: "msteams://\(host)\(inner)") {
            return direct
        }
    }
    var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
    comps?.scheme = "msteams"
    return comps?.url ?? url
}

final class RouterAppDelegate: NSObject, NSApplicationDelegate {
    private let home = FileManager.default.homeDirectoryForCurrentUser.path
    private let queue = DispatchQueue(label: "com.ericboehs.url-router.dispatch", attributes: .concurrent)
    private let group = DispatchGroup()
    private var receivedURLs = false
    private var shutdownWork: DispatchWorkItem?

    private var configPath: String {
        ProcessInfo.processInfo.environment["URL_ROUTER_CONFIG"]
            ?? "\(home)/.config/url-router/gfe-hosts.txt"
    }

    private var gfeOpenerPath: String {
        ProcessInfo.processInfo.environment["URL_ROUTER_GFE_CMD"]
            ?? "\(home)/bin/open-on-gfe"
    }

    private var localBrowserURL: URL {
        if let custom = ProcessInfo.processInfo.environment["URL_ROUTER_LOCAL_BROWSER"] {
            return URL(fileURLWithPath: custom)
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
            ?? URL(fileURLWithPath: "/Applications/Safari.app")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Wait up to 2.5s on cold launch in case macOS delivers the GetURL AppleEvent
        // slightly after launch finishes; once a URL arrives, application(_:open:) takes over.
        if !receivedURLs {
            scheduleShutdown(delay: 2.5)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receivedURLs = true
        let rules = loadRules(from: configPath)
        var localURLs: [URL] = []

        for url in urls {
            switch route(url: url, rules: rules) {
            case .gfe:
                openOnGFE(url)
            case .gfeMsteams:
                openOnGFE(rewriteToMSTeams(url))
            case .msteams:
                openInMSTeams(url)
            case .local:
                localURLs.append(url)
            }
        }

        if !localURLs.isEmpty {
            openLocally(localURLs)
        }

        scheduleShutdown(delay: 0.4)
    }

    private func openOnGFE(_ url: URL) {
        group.enter()
        queue.async { [gfeOpenerPath] in
            defer { self.group.leave() }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: gfeOpenerPath)
            proc.arguments = [url.absoluteString]
            proc.environment = ProcessInfo.processInfo.environment
            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                fputs("url-router: failed to launch \(gfeOpenerPath): \(error)\n", stderr)
            }
        }
    }

    private func openInMSTeams(_ url: URL) {
        let targetURL = rewriteToMSTeams(url)
        group.enter()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if let teamsApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.teams2") {
            NSWorkspace.shared.open([targetURL], withApplicationAt: teamsApp, configuration: config) { _, err in
                if let err = err {
                    fputs("url-router: failed to open in Teams: \(err)\n", stderr)
                }
                self.group.leave()
            }
        } else {
            NSWorkspace.shared.open(targetURL, configuration: config) { _, err in
                if let err = err {
                    fputs("url-router: failed to open msteams URL: \(err)\n", stderr)
                }
                self.group.leave()
            }
        }
    }

    private func openLocally(_ urls: [URL]) {
        group.enter()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: localBrowserURL, configuration: config) { _, err in
            if let err = err {
                fputs("url-router: failed to open locally: \(err)\n", stderr)
            }
            self.group.leave()
        }
    }

    private func scheduleShutdown(delay: TimeInterval) {
        shutdownWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.group.notify(queue: .main) {
                NSApp.terminate(nil)
            }
        }
        shutdownWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

// CLI test mode: `url-router --match [--config PATH] <url>`
//                `url-router --rewrite-msteams <url>`
let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--rewrite-msteams", args.count == 2, let url = URL(string: args[1]) {
    print(rewriteToMSTeams(url).absoluteString)
    exit(0)
}
if args.first == "--match" {
    var configPath = ProcessInfo.processInfo.environment["URL_ROUTER_CONFIG"]
        ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/.config/url-router/gfe-hosts.txt"
    var urlArg: String?
    var i = 1
    while i < args.count {
        if args[i] == "--config", i + 1 < args.count {
            configPath = args[i + 1]
            i += 2
        } else {
            urlArg = args[i]
            i += 1
        }
    }
    guard let raw = urlArg, let url = URL(string: raw) else {
        fputs("Usage: url-router --match [--config PATH] <url>\n", stderr)
        exit(2)
    }
    let rules = loadRules(from: configPath)
    print(route(url: url, rules: rules).rawValue)
    exit(0)
}

let app = NSApplication.shared
let delegate = RouterAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
