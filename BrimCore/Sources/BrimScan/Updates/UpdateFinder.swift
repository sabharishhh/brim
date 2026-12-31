import BrimCore
import Foundation

/// Finds whether a newer version exists for every installed app. One source
/// per app, the app's own first: an App Store receipt means Apple's
/// catalogue, a Sparkle or electron-builder feed is where the app looks, and
/// Homebrew's public catalogue covers the rest. A source that does not
/// answer hands on to the next; an app nothing answers for is "not
/// checked", never "up to date".
public struct UpdateFinder: Sendable {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let fetch: Fetch
    private let catalogueDirectory: URL
    private let platform: UpdatePlatform
    private let region: String
    private let installedCasks: HomebrewCaskInventory

    public init(
        fetch: @escaping Fetch = UpdateFinder.network,
        catalogueDirectory: URL,
        platform: UpdatePlatform = .current,
        region: String = Locale.current.region?.identifier ?? "US",
        installedCasks: Set<String>? = nil,
        caskInventory: HomebrewCaskInventory? = nil
    ) {
        self.fetch = fetch
        self.catalogueDirectory = catalogueDirectory
        self.platform = platform
        self.region = region
        let inventory = caskInventory ??
            (installedCasks == [] ? HomebrewCaskInventory() : UpdateSourceScanner().installedCaskInventory())
        self.installedCasks = if let installedCasks {
            HomebrewCaskInventory(tokens: inventory.tokens.intersection(installedCasks),
                                  installations: inventory.installations.filter { installedCasks.contains($0.token) },
                                  completeness: inventory.completeness)
        } else {
            inventory
        }
    }

    public static let network: Fetch = { request in
        var request = request
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// What one source says about one application.
    enum Answer: Sendable {
        case update(AppUpdate)
        case current
        case noAnswer

        var isSilent: Bool {
            if case .noAnswer = self {
                return true
            }
            return false
        }
    }

    public func check(_ applications: [InstalledApplication], now: Date = Date()) async -> UpdateCheck {
        let catalogue = CatalogueCache(directory: catalogueDirectory, fetch: fetch)
        let identifiers = Set(applications.compactMap { $0.identity.bundleID?.lowercased() })
        let candidates = applications.compactMap { application in
            Self.candidate(application, among: identifiers)
        }
        let storeBundles = candidates.filter(\.hasReceipt).compactMap(\.bundleID)
        let listings = await storeListings(storeBundles)

        let answers = await (try? BoundedTasks.map(candidates, limit: 6) { candidate in
            await (candidate, answer(for: candidate, listings: listings, catalogue: catalogue))
        }) ?? []

        var updates: [AppUpdate] = []
        var unchecked: [UncheckedApp] = []
        for (candidate, answer) in answers {
            switch answer {
            case let .update(update): updates.append(update)
            case .current: break
            case .noAnswer:
                unchecked.append(UncheckedApp(
                    name: candidate.name, appURL: candidate.url,
                    reason: candidate.hasOwnSource ? "Its update source did not answer." : "No update source answered."
                ))
            }
        }
        return UpdateCheck(
            updates: updates.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            checked: answers.count - unchecked.count,
            unchecked: unchecked.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            checkedAt: now
        )
    }

    // MARK: - Which applications

    struct Candidate: Sendable {
        let application: InstalledApplication
        let name: String
        let url: URL
        let bundleID: String?
        let version: String
        let build: String?
        let info: [String: String]
        let hasReceipt: Bool
        let hasElectronFeed: Bool

        var hasOwnSource: Bool {
            hasReceipt || info["SUFeedURL"] != nil || hasElectronFeed
        }
    }

    /// Apps something can update. Not macOS's own, an app inside another, a web
    /// app shim, Setapp's catalogue, or a bundle with no version.
    static func candidate(_ application: InstalledApplication, among identifiers: Set<String>) -> Candidate? {
        guard !application.isSystemProtected, application.enclosingApp == nil else { return nil }
        let contents = application.url.appendingPathComponent("Contents")
        let plist = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")) as? [String: Any] ?? [:]
        let bundleID = plist["CFBundleIdentifier"] as? String
        let hasReceipt = FileManager.default
            .fileExists(atPath: contents.appendingPathComponent("_MASReceipt/receipt").path)
        guard let version = plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String,
              !version.isEmpty
        else { return nil }
        if let bundleID {
            let lowered = bundleID.lowercased()
            if lowered.hasPrefix("com.apple."), !hasReceipt {
                return nil
            }
            if lowered.hasSuffix("-setapp") {
                return nil
            }
            for dot in lowered.indices where lowered[dot] == "." {
                if identifiers.contains(String(lowered[..<dot])) {
                    return nil
                }
            }
        }
        var info: [String: String] = [:]
        for key in ["SUFeedURL", "SUPublicEDKey", "LSMinimumSystemVersion"] {
            if let value = plist[key] as? String, !value.isEmpty {
                info[key] = value
            }
        }
        return Candidate(
            application: application, name: application.name, url: application.url, bundleID: bundleID,
            version: version,
            build: plist["CFBundleVersion"] as? String, info: info, hasReceipt: hasReceipt,
            hasElectronFeed: FileManager.default.fileExists(
                atPath: contents.appendingPathComponent("Resources/app-update.yml").path
            )
        )
    }
}

extension UpdateFinder {
    // MARK: - Asking

    private func answer(
        for candidate: Candidate,
        listings: [String: AppStoreCatalog.Listing]?,
        catalogue: CatalogueCache
    ) async -> Answer {
        if candidate.hasReceipt {
            return await appStore(candidate, listings: listings)
        }
        let cask = UpdateSourceScanner.matchingCask(for: candidate.application, among: installedCasks)
        if let cask, case let answer = await homebrew(candidate, cask: cask, catalogue: catalogue), !answer.isSilent {
            return answer
        }
        let primary = await sparkle(candidate)
        let answer = primary.isSilent ? await electron(candidate) : primary
        if !answer.isSilent {
            // A cask from a third-party tap is not in the public catalogue, so the
            // app's own feed says what is new and Homebrew still installs it.
            guard let cask, case let .update(update) = answer else { return answer }
            return .update(update.handled(by: .homebrew, cask: cask))
        }
        return cask == nil ? await catalogueAnswer(candidate, catalogue: catalogue) : .noAnswer
    }

    private func storeListings(_ bundleIDs: [String]) async -> [String: AppStoreCatalog.Listing]? {
        guard !bundleIDs.isEmpty,
              let url = AppStoreCatalog.lookupURL(bundleIDs: bundleIDs, region: region),
              let (data, response) = try? await fetch(URLRequest(url: url)),
              response.statusCode == 200
        else { return bundleIDs.isEmpty ? [:] : nil }
        return AppStoreCatalog.listings(from: data)
    }

    private func appStore(_ candidate: Candidate, listings: [String: AppStoreCatalog.Listing]?) async -> Answer {
        guard let bundleID = candidate.bundleID, let listing = listings?[bundleID.lowercased()] else {
            return .noAnswer
        }
        guard VersionOrder.isNewer(listing.version, than: candidate.version) else { return .current }
        // A shared listing's version may be the iPhone's, so the Mac page decides;
        // an unreadable page means not checked, never an update the App Store will
        // not offer.
        var latest = listing.version
        if listing.isShared {
            guard let url = AppStoreCatalog.macPageURL(trackID: listing.trackID, region: region),
                  let (data, response) = try? await fetch(URLRequest(url: url)), response.statusCode == 200,
                  let mac = AppStoreCatalog.macVersion(fromPage: String(decoding: data, as: Unicode.UTF8.self))
            else { return .noAnswer }
            guard VersionOrder.isNewer(mac, than: candidate.version) else { return .current }
            latest = mac
        }
        return .update(AppUpdate(
            bundleID: bundleID, name: candidate.name, appURL: candidate.url,
            installedVersion: candidate.version, latestVersion: latest,
            origin: .appStore(trackID: listing.trackID), route: .appStore,
            releaseNotes: latest == listing.version ? listing.notes : nil,
            releasedAt: latest == listing.version ? listing.released : nil,
            pageURL: URL(string: "macappstore://apps.apple.com/app/id\(listing.trackID)")
        ))
    }

    private func sparkle(_ candidate: Candidate) async -> Answer {
        guard let feed = candidate.info["SUFeedURL"] ?? Self.feedFromPreferences(candidate.bundleID),
              let url = URL(string: feed.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))),
              url.scheme == "https",
              let (data, response) = try? await fetch(URLRequest(url: url)), response.statusCode == 200
        else { return .noAnswer }
        guard let item = SparkleAppcast.best(in: SparkleAppcast.items(in: data), for: platform),
              let display = item.displayVersion
        else { return .noAnswer }
        let newer: Bool
        if let build = item.version, let installed = candidate.build {
            newer = VersionOrder.isNewer(build, than: installed)
        } else {
            guard let release = item.shortVersion else { return .noAnswer }
            newer = VersionOrder.isNewer(release, than: candidate.version)
        }
        guard newer, let bundleID = candidate.bundleID else { return .current }

        var download: UpdateDownload?
        var route = UpdateRoute.website
        let enclosure = item.enclosureURL.flatMap(URL.init(string:))
        if !item.informational, let enclosure, enclosure.scheme == "https" {
            // An app shipping Sparkle's public key expects every update signed with
            // it, and a feed that leaves the signature out is refused, as Sparkle
            // would.
            let key = candidate.info["SUPublicEDKey"]
            if key != nil, item.edSignature == nil {
                return .noAnswer
            }
            let integrity: UpdateDownload.Integrity =
                if let signature = item.edSignature, let key {
                    .edDSA(signature: signature, publicKey: key)
                } else {
                    .none
                }
            download = UpdateDownload(url: enclosure, bytes: item.enclosureLength, integrity: integrity)
            let packaged = ["package", "interactive-package"].contains(item.installationType ?? "") || download?
                .isPackage == true
            route = packaged ? .installer : .replace
        }
        return .update(AppUpdate(
            bundleID: bundleID, name: candidate.name, appURL: candidate.url,
            installedVersion: candidate.version, latestVersion: display, latestBuild: item.version,
            origin: .sparkle(feed: feed), route: route, download: download,
            releaseNotes: item.notes.map(Self.plainText),
            releaseNotesURL: item.releaseNotesLink.flatMap(URL.init(string:)),
            releasedAt: item.date, pageURL: item.link.flatMap(URL.init(string:))
        ))
    }

    private func electron(_ candidate: Candidate) async -> Answer {
        guard candidate.hasElectronFeed,
              let text = try? String(
                  contentsOf: candidate.url.appendingPathComponent("Contents/Resources/app-update.yml"),
                  encoding: .utf8
              ),
              let feed = ElectronFeed.feed(fromConfiguration: text),
              let (data, response) = try? await fetch(URLRequest(url: feed.manifest)), response.statusCode == 200,
              let manifest = ElectronFeed.manifest(from: String(decoding: data, as: Unicode.UTF8.self))
        else { return .noAnswer }
        guard VersionOrder.isNewer(manifest.version, than: candidate.version) else { return .current }
        guard let bundleID = candidate.bundleID,
              let file = ElectronFeed.file(in: manifest, for: platform),
              let url = feed.files(file.url, manifest.version)
        else { return .noAnswer }
        return .update(AppUpdate(
            bundleID: bundleID, name: candidate.name, appURL: candidate.url,
            installedVersion: candidate.version, latestVersion: manifest.version,
            origin: .electron(feed: feed.manifest.absoluteString), route: .replace,
            download: UpdateDownload(url: url, bytes: file.size,
                                     integrity: file.sha512.map { .sha512($0) } ?? .none),
            releasedAt: manifest.releaseDate
        ))
    }

    private func catalogueAnswer(_ candidate: Candidate, catalogue: CatalogueCache) async -> Answer {
        guard let cask = await catalogue.match(fileName: candidate.url.lastPathComponent,
                                               bundleID: candidate.bundleID)
        else { return .noAnswer }
        return update(candidate, from: cask, origin: .catalog(cask: cask.token))
    }

    private func homebrew(_ candidate: Candidate, cask token: String, catalogue: CatalogueCache) async -> Answer {
        guard let cask = await catalogue.cask(token: token) else {
            return .noAnswer
        }
        return update(candidate, from: cask, origin: .homebrew(cask: token))
    }

    private func update(_ candidate: Candidate, from cask: CatalogCask, origin: UpdateOrigin) -> Answer {
        // Only strictly newer: the catalogue sometimes trails the developer.
        guard VersionOrder.isNewer(cask.displayVersion, than: candidate.version) else { return .current }
        guard let bundleID = candidate.bundleID, platform.canRun(minimum: cask.minimumSystem),
              let url = URL(string: cask.url)
        else { return .current }
        let route: UpdateRoute =
            if case .homebrew = origin {
                .homebrew
            } else if cask.installsPackage {
                .installer
            } else {
                .replace
            }
        return .update(AppUpdate(
            bundleID: bundleID, name: candidate.name, appURL: candidate.url,
            installedVersion: candidate.version, latestVersion: cask.displayVersion,
            origin: origin, route: route,
            download: UpdateDownload(url: url, bytes: nil, integrity: cask.sha256.map { .sha256($0) } ?? .none),
            pageURL: cask.homepage.flatMap(URL.init(string:))
        ))
    }

    /// Sparkle 1 saved a feed set in code to the application's defaults.
    static func feedFromPreferences(_ bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        return CFPreferencesCopyAppValue("SUFeedURL" as CFString, bundleID as CFString) as? String
    }

    /// Release notes in feeds are HTML. The details show them as text.
    static func plainText(_ html: String) -> String {
        guard html.contains("<"), let data = html.data(using: .utf8),
              let attributed = try? NSAttributedString(
                  data: data,
                  options: [.documentType: NSAttributedString.DocumentType.html,
                            .characterEncoding: String.Encoding.utf8.rawValue],
                  documentAttributes: nil
              )
        else { return html }
        return attributed.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
