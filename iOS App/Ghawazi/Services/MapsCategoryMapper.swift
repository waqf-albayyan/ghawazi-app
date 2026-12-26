// Google Maps place-type → Ghawazi category enrichment. Offline mapping is the privacy-first default;
// the online place-type lookup is opt-in and routes through a server proxy so the API key stays server-side.
import Foundation

/// Maps a Google Places "type" (e.g. `restaurant`, `supermarket`, `gas_station`) to a Ghawazi category.
///
/// This is the **offline** half (v0.13.7): a bundled static table, no network, no privacy cost — so it is
/// the safe default and works on the free tier. Getting a *merchant's* type still needs an online lookup
/// (`CloudMapsClient`, opt-in); but the type→category mapping itself stays on device, which means a user's
/// location/merchants are never sent just to categorize. Keyed by Google type → a category **English name**,
/// resolved against the live catalog at call time so it never drifts from the category id constants.
public struct MapsCategoryMapper: Sendable {

    private let categories: [Category]
    public init(categories: [Category]) { self.categories = categories }

    /// The category for a Google place, or `nil`. `primaryType` always wins when it maps; otherwise the
    /// broader `types` list is scanned, but a specific mapped type is preferred over a known-generic one
    /// (`store`, `food_store`, `market`) so Google's arbitrary `types` ordering can't pick a coarse
    /// category (e.g. `["store", "electronics_store"]` must not resolve via the generic `store` first).
    public func category(primaryType: String?, types: [String] = []) -> UUID? {
        // primaryType is authoritative: return it when it maps.
        if let primaryType, let id = Self.categoryID(for: primaryType, in: categories) {
            return id
        }
        // Among the fallback types, prefer the first *specific* mapped type; only if none is specific
        // do we accept a generic one — and then the first mapped generic wins.
        var genericMatch: UUID?
        for type in types {
            guard let id = Self.categoryID(for: type, in: categories) else { continue }
            if Self.genericTypes.contains(type.lowercased()) {
                if genericMatch == nil { genericMatch = id }
            } else {
                return id
            }
        }
        return genericMatch
    }

    /// Resolves a single Google type to a catalog category id, honoring the live catalog.
    private static func categoryID(for type: String, in categories: [Category]) -> UUID? {
        guard let nameEn = typeToCategory[type.lowercased()],
              let category = categories.first(where: { $0.nameEn == nameEn }) else { return nil }
        return category.id
    }

    /// Broad "container" types Google sometimes lists before a more specific one; deferred so a specific
    /// mapped type in the same `types` list is preferred over them.
    private static let genericTypes: Set<String> = ["store", "food_store", "market"]

    /// Google Places type → Ghawazi category (English name). Covers the common consumer types; extend
    /// freely. Unmapped types (e.g. `point_of_interest`, `establishment`) intentionally fall through.
    static let typeToCategory: [String: String] = [
        // Food & Drink
        "restaurant": "Food & Drink", "cafe": "Food & Drink", "coffee_shop": "Food & Drink",
        "bakery": "Food & Drink", "bar": "Food & Drink", "meal_takeaway": "Food & Drink",
        "meal_delivery": "Food & Drink", "fast_food_restaurant": "Food & Drink", "ice_cream_shop": "Food & Drink",
        // Grocery
        "supermarket": "Grocery", "grocery_store": "Grocery", "convenience_store": "Grocery",
        "food_store": "Grocery", "market": "Grocery",
        // Transportation
        "gas_station": "Transportation", "transit_station": "Transportation", "bus_station": "Transportation",
        "subway_station": "Transportation", "taxi_stand": "Transportation", "parking": "Transportation",
        "electric_vehicle_charging_station": "Transportation", "car_repair": "Transportation",
        // Travel
        "airport": "Travel", "lodging": "Travel", "hotel": "Travel", "travel_agency": "Travel",
        "resort_hotel": "Travel", "motel": "Travel",
        // Medical
        "pharmacy": "Medical", "drugstore": "Medical", "hospital": "Medical", "doctor": "Medical",
        "dentist": "Medical", "clinic": "Medical", "physiotherapist": "Medical",
        // Shopping
        "clothing_store": "Shopping", "shoe_store": "Shopping", "department_store": "Shopping",
        "shopping_mall": "Shopping", "electronics_store": "Shopping", "furniture_store": "Shopping",
        "store": "Shopping", "book_store": "Shopping", "jewelry_store": "Shopping", "home_goods_store": "Shopping",
        "hardware_store": "Shopping", "pet_store": "Shopping",
        // Entertainment
        "movie_theater": "Entertainment", "amusement_park": "Entertainment", "night_club": "Entertainment",
        "tourist_attraction": "Entertainment", "zoo": "Entertainment", "museum": "Entertainment",
        "bowling_alley": "Entertainment", "casino": "Entertainment",
        // Fitness
        "gym": "Fitness", "fitness_center": "Fitness", "sports_complex": "Fitness", "stadium": "Fitness",
        // Education
        "school": "Education", "university": "Education", "primary_school": "Education",
        "secondary_school": "Education", "library": "Education",
        // Housing
        "real_estate_agency": "Housing",
        // ATM / cash
        "atm": "ATM",
    ]
}

/// Online place-type lookup via the `maps-categorize` edge function (the key stays server-side). Opt-in
/// and premium-gated by the caller. Returns the Google place type(s) for a merchant name; the device maps
/// the type to a category offline (`MapsCategoryMapper`).
public struct CloudMapsClient: Sendable {

    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let session: URLSession

    /// SH-049 / SH-057: default to the dedicated edge session (`EdgeFunctionSession.make()`) rather than
    /// `URLSession.shared`. The lookup carries the bearer JWT + the merchant name; `.shared` is unpinned,
    /// has no tight timeout, and rides a persistent on-disk `URLCache` + shared cookie store — so a 200
    /// could be cached to disk outside the file-protected container and a trusted-root MITM could read
    /// the egress. The ephemeral session has no shared cache/cookies and a tight PERF-27 timeout; inject
    /// a pin-capable session (`EdgeFunctionSession.make(pinningDelegate:)`) from `AppEnvironment` for
    /// production so the call is also TLS-pinned (SEC-31).
    public init(config: SupabaseConfig, accessToken: @escaping @Sendable () -> String?, session: URLSession = EdgeFunctionSession.make()) {
        self.config = config
        self.accessToken = accessToken
        self.session = session
    }

    public var isAvailable: Bool { accessToken() != nil }

    /// The place type(s) for `merchant`, or `nil`. `regionCode` biases results (e.g. "OM").
    public func placeType(for merchant: String, regionCode: String? = "OM") async -> (primaryType: String?, types: [String])? {
        struct Body: Encodable { let query: String; let regionCode: String?; let languageCode: String? }
        struct Reply: Decodable { let primaryType: String?; let types: [String]? }

        let trimmed = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let token = accessToken() else { return nil }

        var request = URLRequest(url: CloudAIClient.functionURL(config, name: "maps-categorize"))
        request.httpMethod = "POST"
        // SH-058: don't cache or attach cookies on this opt-in egress call (defense-in-depth; also the
        // only protection if a future caller routes it through a shared session).
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(Body(query: trimmed, regionCode: regionCode, languageCode: "en"))

        // SH-056: only decode a 2xx whose body declares JSON — a captive-portal HTML 200 must not be read
        // as a place-type reply. A missing Content-Type is tolerated; any failure returns nil (the caller
        // falls back to the offline mapping), so this never breaks the deterministic path.
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              Self.isJSONResponse(http),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return (reply.primaryType, reply.types ?? [])
    }

    /// SH-056: whether a 2xx declares a JSON body. A present `Content-Type` must be `*/json` (or
    /// `*+json`); an absent header is tolerated so a lean edge response isn't wrongly rejected.
    static func isJSONResponse(_ http: HTTPURLResponse) -> Bool {
        guard let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() else { return true }
        return contentType.contains("application/json") || contentType.contains("+json")
    }
}

/// Combines the online lookup with the offline mapping: merchant → place type (online) → category (offline).
/// Opt-in; returns `nil` when disabled, unavailable, or no mapping is found. Never overrides a category the
/// deterministic path already produced — the caller applies it only to fill an absent/low-confidence one.
public struct MapsCategoryEnricher: Sendable {

    private let client: CloudMapsClient
    private let mapper: MapsCategoryMapper
    /// D-09 — the on-device "what leaves my phone" ledger. Recorded at THIS choke point, right after a
    /// successful online place-type lookup, so "what leaves my phone" reflects merchant-name lookups sent
    /// to the Maps proxy in the actual production path (previously `.mapsLookup` was only ever recorded
    /// from a `#Preview`, never a real call site). `nil` (default) records nothing.
    private let egressLedger: DataEgressLedger?

    public init(client: CloudMapsClient, mapper: MapsCategoryMapper, egressLedger: DataEgressLedger? = nil) {
        self.client = client
        self.mapper = mapper
        self.egressLedger = egressLedger
    }

    public func category(forMerchant merchant: String, enabled: Bool, regionCode: String? = "OM") async -> UUID? {
        guard enabled, client.isAvailable, let place = await client.placeType(for: merchant, regionCode: regionCode) else {
            return nil
        }
        // D-09 — only recorded on a completed, successful lookup (matches the `guard` above), never on a
        // disabled/unavailable/failed attempt where nothing actually left the device.
        egressLedger?.record(.mapsLookup, detail: "Merchant name", destination: "Ghawazi Maps proxy")
        return mapper.category(primaryType: place.primaryType, types: place.types)
    }
}
