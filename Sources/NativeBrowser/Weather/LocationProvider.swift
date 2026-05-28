import CoreLocation
import Foundation

/// Single-shot CoreLocation fetch with a persisted "last known" fallback.
///
/// CLLocationManager is a callback-based API that is not async-friendly out
/// of the box. We wrap it so a single async `requestOnce()` call:
///   • prompts the user the first time (NSLocationWhenInUseUsageDescription)
///   • returns the freshest fix when authorized
///   • returns `.denied` when the user refused
///   • times out gracefully so the caller doesn't hang the chip forever
///
/// We deliberately use kilometer accuracy — weather doesn't need anything
/// better than your city, and the lower accuracy lets CoreLocation answer
/// from cached results most of the time (faster + no GPS spin-up).
@MainActor
final class LocationProvider: NSObject {
    /// Sendable plain-Double coordinate so it can cross actor boundaries
    /// (CLLocationCoordinate2D is *not* Sendable under Swift 6 strict mode).
    struct Coordinate: Sendable, Equatable {
        let latitude: Double
        let longitude: Double
        var clLocation: CLLocation {
            CLLocation(latitude: latitude, longitude: longitude)
        }
    }

    enum Outcome: Sendable {
        case success(Coordinate)
        case denied
        case unavailable
    }

    static let shared = LocationProvider()

    private let manager = CLLocationManager()
    /// Only one in-flight request at a time. Subsequent callers get the same
    /// resolution — we just stash them and resume all together.
    private var pendingContinuations: [CheckedContinuation<Outcome, Never>] = []
    /// Timeout safety: if CoreLocation never calls back (it occasionally
    /// hangs after a sleep/wake cycle), don't leave the chip in "loading"
    /// forever. 15s is generous.
    private var timeoutTask: Task<Void, Never>?

    private static let userDefaultsKey = "NBLastKnownCoordinate"

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    /// Last coordinate we successfully fetched, persisted across launches.
    /// Useful as an immediate seed before CLLocationManager finishes its
    /// first fix — the chip can show *something* on startup.
    var lastKnown: Coordinate? {
        guard let dict = UserDefaults.standard.dictionary(forKey: Self.userDefaultsKey),
              let lat = dict["lat"] as? Double,
              let lon = dict["lon"] as? Double else { return nil }
        return Coordinate(latitude: lat, longitude: lon)
    }

    /// Kick off a one-shot location fetch. Awaiting callers all receive
    /// the same outcome. Safe to call concurrently — duplicates are coalesced.
    func requestOnce() async -> Outcome {
        // macOS CoreLocation: `.authorizedAlways` is the only granted state.
        // `.authorizedWhenInUse` exists in the SDK but is iOS-only; the
        // macOS equivalent of requestWhenInUseAuthorization() resolves to
        // `.authorizedAlways` regardless.
        let status = manager.authorizationStatus
        NSLog("[LocationProvider] requestOnce — current status raw=%d (0=ndet 1=restricted 2=denied 3=alwaysauth 4=wheninuse)",
              status.rawValue)
        switch status {
        case .denied, .restricted:
            NSLog("[LocationProvider] DENIED — reset via: tccutil reset Location dev.steve.nativebrowser")
            return .denied
        case .notDetermined, .authorizedAlways:
            break
        @unknown default:
            return .unavailable
        }
        return await withCheckedContinuation { continuation in
            pendingContinuations.append(continuation)
            // Only the first caller kicks the manager — subsequent callers
            // just join the existing wait.
            guard pendingContinuations.count == 1 else { return }
            startTimeout()
            if manager.authorizationStatus == .notDetermined {
                NSLog("[LocationProvider] calling requestWhenInUseAuthorization (will prompt)")
                manager.requestWhenInUseAuthorization()
                // delegate's authorization callback will re-trigger
                // requestLocation once the user responds.
            } else {
                NSLog("[LocationProvider] already authorized — calling requestLocation")
                manager.requestLocation()
            }
        }
    }

    private func startTimeout() {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.resolve(.unavailable) }
        }
    }

    /// Resume every pending continuation with the given outcome and clear
    /// the queue. Also persists the coordinate on success.
    private func resolve(_ outcome: Outcome) {
        timeoutTask?.cancel()
        timeoutTask = nil

        if case .success(let coord) = outcome {
            UserDefaults.standard.set(
                ["lat": coord.latitude, "lon": coord.longitude],
                forKey: Self.userDefaultsKey
            )
        }
        let waiters = pendingContinuations
        pendingContinuations.removeAll()
        for c in waiters { c.resume(returning: outcome) }
    }
}

extension LocationProvider: CLLocationManagerDelegate {
    // CLLocationManager invokes these on its own queue; bounce to MainActor.

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        let coord = Coordinate(latitude: last.coordinate.latitude,
                               longitude: last.coordinate.longitude)
        Task { @MainActor in self.resolve(.success(coord)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        NSLog("[LocationProvider] didFailWithError: %@", error.localizedDescription)
        Task { @MainActor in self.resolve(.unavailable) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // Fires after the user responds to the auth prompt (and on every
        // status change after that). Only the post-prompt transition matters
        // to us — chain into requestLocation if we still have a pending caller.
        Task { @MainActor in
            guard !self.pendingContinuations.isEmpty else { return }
            switch self.manager.authorizationStatus {
            case .authorizedAlways:
                self.manager.requestLocation()
            case .denied, .restricted:
                self.resolve(.denied)
            default:
                break  // still .notDetermined — keep waiting
            }
        }
    }
}
