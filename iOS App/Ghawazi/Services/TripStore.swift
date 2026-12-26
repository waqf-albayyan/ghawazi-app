// Persists trips and resolves the currently-active trip (Trip mode). UserDefaults JSON book.
import Foundation

/// A `Codable` collection of trips with active-trip resolution. Pure value type so it persists as JSON
/// and tests need no storage. Offline-first; integer minor units live on `Trip`.
public struct TripBook: Codable, Sendable, Equatable {

    private var trips: [Trip] = []

    public init(_ trips: [Trip] = []) { self.trips = trips }

    /// All trips, newest start first.
    public var all: [Trip] { trips.sorted { $0.startDate > $1.startDate } }

    /// Add or replace a trip by id.
    public mutating func upsert(_ trip: Trip) {
        if let i = trips.firstIndex(where: { $0.id == trip.id }) { trips[i] = trip }
        else { trips.append(trip) }
    }

    public mutating func remove(id: UUID) { trips.removeAll { $0.id == id } }

    /// The trip active at `now` (its window contains `now`). When several overlap, the one that STARTED
    /// most recently wins — the trip you're actually on, not an older overlapping one.
    public func activeTrip(at now: Date = Date()) -> Trip? {
        trips.filter { $0.covers(now) }.max { $0.startDate < $1.startDate }
    }

    /// The trip whose window contains `date`, for tagging an ingested transaction to a trip. Same
    /// most-recent-start tie-break as `activeTrip`.
    public func trip(covering date: Date) -> Trip? {
        trips.filter { $0.covers(date) }.max { $0.startDate < $1.startDate }
    }
}

/// UserDefaults persistence for trips (mirrors `FXRateStore`).
public enum TripStore {
    public static let defaultsKey = "ghawazi.trips"

    public static func load(defaults: UserDefaults = .standard) -> TripBook {
        guard let data = defaults.data(forKey: defaultsKey),
              let book = try? JSONDecoder().decode(TripBook.self, from: data) else { return TripBook() }
        return book
    }

    public static func save(_ book: TripBook, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(book) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
