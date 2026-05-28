import Foundation
import CoreLocation

/// In-memory + on-disk cache for the newtab weather chip.
///
/// **Data source: wttr.in** (free, no API key). Originally targeted Apple
/// WeatherKit, but `com.apple.developer.weatherkit` is a restricted
/// entitlement and without an embedded provisioning profile AMFI SIGKILLs
/// the process at exec. Switching back to WeatherKit later: re-add the
/// entitlement to App.entitlements, generate a macOS App Development
/// profile with WeatherKit capability, drop it at
/// Contents/embedded.provisionprofile, and put the WeatherKit code path
/// back in fetchNow() (git history has the version).
///
/// Layers from fastest to slowest:
///   1. memoryCache  — set on every successful fetch / disk load
///   2. ~/Library/Application Support/NativeBrowser/weather.json — survives restarts
///   3. wttr.in live fetch
///
/// TTL: 30 minutes. Stale snapshots are still served (the chip never shows
/// a blank state if we have *any* snapshot) — a background refresh kicks
/// in the next time `refreshIfNeeded()` is called.
@MainActor
final class WeatherStore {
    /// What the newtab chip consumes via app://newtab/weather.json.
    struct Snapshot: Codable, Sendable {
        let tempC: Double
        /// Emoji glyph, derived from wttr.in's weatherCode. Emoji travels
        /// through HTML/CEF cleanly (SF Symbols don't), keeps the snapshot
        /// small, and renders correctly regardless of the user's font stack.
        let icon: String
        /// Reverse-geocoded city name (zh-CN when possible). Best-effort —
        /// CLGeocoder is rate-limited (~50 req/min/app); on rate-limit or
        /// failure this falls back to wttr.in's English area name, then "".
        /// Frontend treats "" as "hide the city label".
        let location: String
        let updatedAt: Date
    }

    static let shared = WeatherStore()

    private static let cacheFile: URL = {
        let support = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support
            .appendingPathComponent("NativeBrowser", isDirectory: true)
            .appendingPathComponent("weather.json")
    }()

    private static let ttl: TimeInterval = 30 * 60  // 30 minutes

    private var memoryCache: Snapshot?
    /// Single in-flight network fetch — additional callers piggyback so
    /// rapid chip clicks don't hammer wttr.in.
    private var inFlight: Task<Snapshot?, Never>?

    private init() {}

    /// Returns whatever we have right now (memory → disk → nil). Pure read,
    /// never triggers a network fetch.
    func currentSnapshot() -> Snapshot? {
        if let cached = memoryCache { return cached }
        guard let data = try? Data(contentsOf: Self.cacheFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let snap = try? decoder.decode(Snapshot.self, from: data) else { return nil }
        memoryCache = snap
        return snap
    }

    /// Fetch fresh data only if the cache is older than `ttl`. Returns the
    /// best snapshot available (fresh if fetched, stale if fetch failed).
    @discardableResult
    func refreshIfNeeded() async -> Snapshot? {
        if let snap = currentSnapshot(),
           Date().timeIntervalSince(snap.updatedAt) < Self.ttl {
            return snap
        }
        return await forceRefresh() ?? currentSnapshot()
    }

    /// Refresh only if CoreLocation is already authorized. Used on app
    /// launch / newtab open to keep the cache fresh *without* surprising
    /// the user with an auth prompt. The user must explicitly click the
    /// chip (→ forceRefresh) to grant location the first time.
    func passiveRefreshIfAuthorized() async {
        // macOS only exposes `.authorizedAlways` for granted location —
        // `.authorizedWhenInUse` is iOS-only. See LocationProvider for
        // the same caveat on the request side.
        let status = CLLocationManager().authorizationStatus
        guard status == .authorizedAlways else { return }
        _ = await refreshIfNeeded()
    }

    /// Unconditional refresh. Coalesces concurrent callers onto one
    /// network request — multiple "weather chip clicked" interactions
    /// won't trigger multiple HTTP calls.
    @discardableResult
    func forceRefresh() async -> Snapshot? {
        if let inFlight {
            return await inFlight.value
        }
        let task = Task { [weak self] in
            let result = await self?.fetchNow()
            await MainActor.run { self?.inFlight = nil }
            return result
        }
        inFlight = task
        return await task.value
    }

    // MARK: - Internals

    private func fetchNow() async -> Snapshot? {
        // 1) Get a location (prompts if needed).
        let outcome = await LocationProvider.shared.requestOnce()
        let coord: LocationProvider.Coordinate
        switch outcome {
        case .success(let c):
            coord = c
        case .denied, .unavailable:
            // No fresh location → fall back to last-known if we have one,
            // so the user gets at least the previous city's weather rather
            // than a "授权位置 →" prompt forever after they revoke once.
            guard let last = LocationProvider.shared.lastKnown else { return nil }
            coord = last
        }

        // 2) Fetch from wttr.in. j1 = full JSON, lang=zh-cn translates
        // weatherDesc → lang_zh-cn[0].value but place names stay English
        // (we get nicer Chinese names from CLGeocoder right after).
        let urlString = String(
            format: "https://wttr.in/%.4f,%.4f?format=j1&lang=zh-cn",
            coord.latitude, coord.longitude
        )
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 12
        // wttr.in serves text/html for browsers; a curl-ish UA tells it
        // "send the raw JSON / format=j1 output" without HTML wrapping.
        request.setValue("NativeBrowser/0.1", forHTTPHeaderField: "User-Agent")

        let data: Data
        do {
            let (d, _) = try await URLSession.shared.data(for: request)
            data = d
        } catch {
            NSLog("[WeatherStore] wttr.in fetch failed: %@",
                  String(describing: error))
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let currentArr = json["current_condition"] as? [[String: Any]],
              let current = currentArr.first else {
            NSLog("[WeatherStore] wttr.in parse failed (received %d bytes)", data.count)
            return nil
        }

        // 3) Pull temperature + condition code.
        let tempStr = (current["temp_C"] as? String) ?? "0"
        let temp = Double(tempStr) ?? 0
        let codeStr = (current["weatherCode"] as? String) ?? "0"
        let code = Int(codeStr) ?? 0

        // 4) Place name: prefer CLGeocoder's localized name (renders 杭州
        // in zh-CN); fall back to wttr.in's nearest_area English name; "" otherwise.
        let location = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        let geocodedName = (try? await Self.reverseGeocode(location)) ?? ""
        let wttrName: String = {
            guard let arr = json["nearest_area"] as? [[String: Any]],
                  let first = arr.first,
                  let names = first["areaName"] as? [[String: String]],
                  let v = names.first?["value"] else { return "" }
            return v
        }()
        let name = !geocodedName.isEmpty ? geocodedName : wttrName

        let snap = Snapshot(
            tempC: temp,
            icon: Self.emoji(forWttrCode: code),
            location: name,
            updatedAt: Date()
        )
        persist(snap)
        return snap
    }

    private func persist(_ snap: Snapshot) {
        memoryCache = snap
        do {
            try FileManager.default.createDirectory(
                at: Self.cacheFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            let data = try encoder.encode(snap)
            try data.write(to: Self.cacheFile, options: .atomic)
        } catch {
            NSLog("[WeatherStore] persist failed: %@",
                  String(describing: error))
        }
    }

    /// Reverse-geocode lat/lon → display-friendly city name in the user's
    /// preferred locale. Best-effort: CLGeocoder is heavily rate-limited
    /// (~50 reqs/min/app) and any failure here returns "" so the chip
    /// silently falls back to wttr.in's English area name.
    private static func reverseGeocode(_ location: CLLocation) async throws -> String {
        let geocoder = CLGeocoder()
        let placemarks = try await geocoder.reverseGeocodeLocation(location)
        guard let p = placemarks.first else { return "" }
        // China: 'locality' is the city ("杭州"). Some places only have
        // subAdministrativeArea (e.g. county). administrativeArea (province)
        // as the last resort.
        return p.locality
            ?? p.subAdministrativeArea
            ?? p.administrativeArea
            ?? ""
    }

    /// wttr.in's weatherCode → emoji. The codes are a fixed set from
    /// WorldWeatherOnline; full list at https://github.com/chubin/wttr.in/blob/master/lib/constants.py
    /// Unknown codes fall back to a generic partly-cloudy glyph so the
    /// chip never goes blank.
    private static func emoji(forWttrCode code: Int) -> String {
        switch code {
        case 113:                                                  return "☀️"
        case 116:                                                  return "⛅"
        case 119, 122:                                             return "☁️"
        case 143, 248, 260:                                        return "🌫"
        case 200, 386, 389, 392, 395:                              return "⛈"
        // Rain variants (drizzle / light / heavy / freezing)
        case 176, 263, 266, 281, 284, 293, 296, 299, 302,
             305, 308, 311, 314, 353, 356, 359, 362, 365:          return "🌧"
        // Snow / sleet / blizzard
        case 179, 227, 230, 320, 323, 326, 329, 332, 335,
             338, 350, 368, 371, 374, 377:                         return "❄️"
        default:                                                   return "🌤"
        }
    }
}
