import CoreLocation
import Foundation

/// Where the recording was made. source: "gps" (CoreLocation, Wi-Fi based) or "ip" (fallback, may be wrong under VPN).
struct PlaceInfo: Codable {
    var lat: Double
    var lon: Double
    var city: String?
    var region: String?
    var country: String?
    var countryCode: String?
    var timezone: String?
    var accuracyM: Double?
    var source: String

    var title: String {
        [city, country].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

struct WeatherInfo: Codable {
    var tempC: Double?
    var feelsC: Double?
    var humidity: Double?
    var windKmh: Double?
    var cloudPct: Double?
    var precipMm: Double?
    var code: Int?
    var text: String
    var isDay: Bool?
    var sunrise: String?
    var sunset: String?
    var fetchedAt: String

    var short: String {
        guard let t = tempC else { return text }
        return String(format: "%+.0f°C · %@", t, text)
    }
}

/// Location (CoreLocation → IP fallback) + weather (Open-Meteo, free, no key). Cached for 15 min.
final class ContextService: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var place: PlaceInfo?
    @Published var weather: WeatherInfo?

    private let lm = CLLocationManager()
    private var lastRefresh: Date?

    override init() {
        super.init()
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func refresh(force: Bool = false) {
        if !force, let t = lastRefresh, Date().timeIntervalSince(t) < 900, place != nil { return }
        lastRefresh = Date()
        switch lm.authorizationStatus {
        case .notDetermined: lm.requestWhenInUseAuthorization()  // continues in didChangeAuthorization
        case .denied, .restricted: ipFallback()
        default: lm.requestLocation()
        }
        // If GPS is silent (no Wi-Fi, permission dialog ignored) use IP after 12 s
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            if self?.place == nil { self?.ipFallback() }
        }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        switch m.authorizationStatus {
        case .notDetermined: break
        case .denied, .restricted: ipFallback()
        default: m.requestLocation()
        }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last else { return }
        CLGeocoder().reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "en_US")) {
            [weak self] marks, _ in
            let p = marks?.first
            let info = PlaceInfo(
                lat: loc.coordinate.latitude, lon: loc.coordinate.longitude,
                city: p?.locality ?? p?.subAdministrativeArea, region: p?.administrativeArea,
                country: p?.country, countryCode: p?.isoCountryCode,
                timezone: p?.timeZone?.identifier ?? TimeZone.current.identifier,
                accuracyM: loc.horizontalAccuracy, source: "gps")
            DispatchQueue.main.async {
                self?.place = info
                self?.fetchWeather(info)
            }
        }
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        ipFallback()
    }

    private func ipFallback() {
        if place?.source == "gps" { return }
        getJSON("https://ipwho.is/") { [weak self] o in
            guard let o, o["success"] as? Bool == true,
                let lat = o["latitude"] as? Double, let lon = o["longitude"] as? Double
            else { return }
            let tz = (o["timezone"] as? [String: Any])?["id"] as? String
            let info = PlaceInfo(
                lat: lat, lon: lon, city: o["city"] as? String, region: o["region"] as? String,
                country: o["country"] as? String, countryCode: o["country_code"] as? String,
                timezone: tz, accuracyM: nil, source: "ip")
            DispatchQueue.main.async {
                guard self?.place?.source != "gps" else { return }
                self?.place = info
                self?.fetchWeather(info)
            }
        }
    }

    private func fetchWeather(_ p: PlaceInfo) {
        let url =
            "https://api.open-meteo.com/v1/forecast?latitude=\(p.lat)&longitude=\(p.lon)"
            + "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,"
            + "wind_speed_10m,cloud_cover,precipitation,is_day&daily=sunrise,sunset"
            + "&timezone=auto&forecast_days=1"
        getJSON(url) { [weak self] o in
            guard let c = o?["current"] as? [String: Any] else { return }
            let d = o?["daily"] as? [String: Any]
            let code = c["weather_code"] as? Int
            let w = WeatherInfo(
                tempC: c["temperature_2m"] as? Double, feelsC: c["apparent_temperature"] as? Double,
                humidity: c["relative_humidity_2m"] as? Double,
                windKmh: c["wind_speed_10m"] as? Double,
                cloudPct: c["cloud_cover"] as? Double, precipMm: c["precipitation"] as? Double,
                code: code, text: Self.wmo(code), isDay: (c["is_day"] as? Int).map { $0 == 1 },
                sunrise: ((d?["sunrise"] as? [String])?.first).map { String($0.suffix(5)) },
                sunset: ((d?["sunset"] as? [String])?.first).map { String($0.suffix(5)) },
                fetchedAt: ISO8601DateFormatter().string(from: Date()))
            DispatchQueue.main.async { self?.weather = w }
        }
    }

    private func getJSON(_ url: String, _ done: @escaping ([String: Any]?) -> Void) {
        guard let u = URL(string: url) else { return done(nil) }
        var req = URLRequest(url: u, timeoutInterval: 10)
        req.setValue("VideoDiary/0.1", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            done(data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        }.resume()
    }

    /// WMO weather code → Russian text
    static func wmo(_ c: Int?) -> String {
        switch c ?? -1 {
        case 0: return T("ясно", "clear")
        case 1: return T("преимущественно ясно", "mostly clear")
        case 2: return T("переменная облачность", "partly cloudy")
        case 3: return T("пасмурно", "overcast")
        case 45, 48: return T("туман", "fog")
        case 51, 53, 55, 56, 57: return T("морось", "drizzle")
        case 61, 63, 65, 66, 67: return T("дождь", "rain")
        case 71, 73, 75, 77: return T("снег", "snow")
        case 80, 81, 82: return T("ливень", "showers")
        case 85, 86: return T("снегопад", "snowfall")
        case 95, 96, 99: return T("гроза", "thunderstorm")
        default: return "—"
        }
    }

    /// ASCII-only slug for file names: "Nha Trang" → "NhaTrang", "Хошимин" → "Khoshimin".
    static func slug(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "" }
        let latin =
            s.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? s
        return latin.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.filter { $0.isASCII } }
            .filter { !$0.isEmpty }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined()
    }
}
