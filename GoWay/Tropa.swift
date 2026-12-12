import SwiftUI
import MapKit
import Network
import UniformTypeIdentifiers

struct Fix: Codable {
    let lat: Double
    let lon: Double
    let time: Date
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var location: CLLocation { .init(latitude: lat, longitude: lon) }
}

struct InternetSample: Codable, Identifiable {
    var id = UUID()
    let fix: Fix
    let milliseconds: Int?
    var successes: Int?
    var quality: InternetQuality {
        guard let milliseconds else { return .failed }
        if let successes, successes < 3 { return .slow }
        return milliseconds <= 1000 ? .fast : .slow
    }
    var label: String { milliseconds.map { "\($0) мс" } ?? "Запрос не прошёл" }
}

struct Walk: Identifiable, Codable {
    var id = UUID()
    var start = Date()
    var points: [Fix] = []
    var internet: [InternetSample]?
    var meters: Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.location.distance(from: $1.1.location) }
    }
}

enum InternetQuality: String, CaseIterable {
    case fast = "До 1 с"
    case slow = "Медленно / сбои"
    case failed = "Сбой запроса"
    case unknown = "Нет замера"

    var color: Color {
        switch self {
        case .fast: return .green
        case .slow: return .yellow
        case .failed: return .red
        case .unknown: return .gray
        }
    }
}

struct ColoredSection: Identifiable {
    let id: Int
    let quality: InternetQuality
    var coordinates: [CLLocationCoordinate2D]
}

extension Walk {
    var coloredSections: [ColoredSection] {
        let samples = internet ?? []
        var nearest = 0
        var sections: [ColoredSection] = []
        for (start, end) in zip(points, points.dropFirst()) {
            let duration = end.time.timeIntervalSince(start.time)
            let midpoint = start.time.addingTimeInterval(duration / 2)
            while nearest + 1 < samples.count,
                  abs(samples[nearest + 1].fix.time.timeIntervalSince(midpoint)) <= abs(samples[nearest].fix.time.timeIntervalSince(midpoint)) {
                nearest += 1
            }
            var quality = InternetQuality.unknown
            if duration <= 60, nearest < samples.count,
               abs(samples[nearest].fix.time.timeIntervalSince(midpoint)) <= (samples[nearest].successes == nil ? 35 : 18) {
                quality = samples[nearest].quality
            }
            if sections.last?.quality == quality {
                sections[sections.count - 1].coordinates.append(end.coordinate)
            } else {
                sections.append(ColoredSection(id: sections.count, quality: quality, coordinates: [start.coordinate, end.coordinate]))
            }
        }
        return sections
    }
}

class Recorder: NSObject, ObservableObject, CLLocationManagerDelegate {
    private var probe: NWConnection?
    private var lastProbe = Date.distantPast
    let gps = CLLocationManager()
    let folder = URL.documentsDirectory.appending(path: "Walks")
    @Published var walks: [Walk] = []
    @Published var active: Walk?
    @Published var message: String?
    @Published var waiting = false
    @Published var selected: UUID?
    var shown: Walk? { active ?? walks.first(where: { $0.id == selected }) }

    override init() {
        super.init()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                do { walks.append(try JSONDecoder().decode(Walk.self, from: Data(contentsOf: file))) }
                catch { message = "Один из сохранённых маршрутов не удалось прочитать." }
            }
            walks.sort { $0.start > $1.start }
        } catch { message = error.localizedDescription }
        gps.delegate = self
        gps.activityType = .fitness
        gps.desiredAccuracy = kCLLocationAccuracyBest
        gps.distanceFilter = 5
        gps.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        switch gps.authorizationStatus {
        case .notDetermined:
            waiting = true
            gps.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            waiting = false
            lastProbe = .distantPast
            active = Walk()
            gps.allowsBackgroundLocationUpdates = true
            gps.showsBackgroundLocationIndicator = true
            gps.startUpdatingLocation()
        default:
            waiting = false
            message = "Разрешите доступ к геопозиции для GoWay в настройках iPhone."
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if waiting && manager.authorizationStatus != .notDetermined { start() }
        if active != nil && [.denied, .restricted].contains(manager.authorizationStatus) {
            stop()
            message = "Запись остановлена: доступ к геопозиции закрыт."
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard var walk = active else { return }
        let before = walk.points.count
        for location in locations where (0...65).contains(location.horizontalAccuracy) && location.timestamp >= walk.start {
            if let last = walk.points.last, location.timestamp <= last.time { continue }
            walk.points.append(Fix(lat: location.coordinate.latitude, lon: location.coordinate.longitude, time: location.timestamp))
        }
        if walk.points.count > before {
            active = walk
            save(walk)
            if let fix = walk.points.last, abs(fix.time.timeIntervalSinceNow) < 15 {
                measureInternet(at: fix, walkID: walk.id)
            }
        }
    }

    private func measureInternet(at fix: Fix, walkID: UUID) {
        guard probe == nil, Date().timeIntervalSince(lastProbe) >= 30 else { return }
        lastProbe = Date()
        var readings: [Int] = []
        var attempts = 0
        func next() {
            guard active?.id == walkID else { return }
            attempts += 1
            requestLatency { latency in
                if let latency { readings.append(latency) }
                if attempts < 3 {
                    next()
                    return
                }
                guard var walk = self.active, walk.id == walkID else { return }
                let sorted = readings.sorted()
                let median = sorted.isEmpty ? nil : (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
                let sample = InternetSample(fix: fix, milliseconds: median, successes: sorted.count)
                if walk.internet == nil { walk.internet = [] }
                walk.internet?.append(sample)
                self.active = walk
                self.save(walk)
            }
        }
        next()
    }

    private func requestLatency(completion: @escaping (Int?) -> Void) {
        let parameters = NWParameters.tls
        parameters.requiredInterfaceType = .cellular
        let connection = NWConnection(host: "speed.cloudflare.com", port: 443, using: parameters)
        probe = connection
        var started = 0.0

        func finish(success: Bool) {
            guard probe === connection else { return }
            probe = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            completion(success ? Int(elapsed * 1000) : nil)
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                started = ProcessInfo.processInfo.systemUptime
                let request = "GET /__down?bytes=0 HTTP/1.1\r\nHost: speed.cloudflare.com\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                    if error != nil { finish(success: false); return }
                    connection.receive(minimumIncompleteLength: 16, maximumLength: 1024) { data, _, _, _ in
                        let status = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first
                        finish(success: status == "200")
                    }
                })
            case .failed: finish(success: false)
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { finish(success: false) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code != .locationUnknown { message = error.localizedDescription }
    }

    func save(_ walk: Walk) {
        do {
            let file = folder.appending(path: walk.id.uuidString + ".json")
            try JSONEncoder().encode(walk).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { message = "Не удалось сохранить маршрут: " + error.localizedDescription }
    }

    func stop() {
        probe?.stateUpdateHandler = nil
        probe?.cancel()
        probe = nil
        gps.stopUpdatingLocation()
        gps.allowsBackgroundLocationUpdates = false
        if let walk = active, !walk.points.isEmpty {
            save(walk)
            walks.insert(walk, at: 0)
            selected = walk.id
        } else { message = "GPS ещё не определил положение. Маршрут пуст." }
        active = nil
    }
}

@main
struct GoWayApp: App {
    var body: some Scene { WindowGroup { TrailMap() } }
}

private struct FootResponse: Decodable {
    struct Path: Decodable {
        struct Geometry: Decodable { let coordinates: [[Double]] }
        let geometry: Geometry
        let distance: Double
    }
    let code: String
    let routes: [Path]?
}

struct CatalogTrail: Identifiable {
    let name: String
    let area: String
    let km: Double
    let returnsToStart: Bool
    let source: URL
    let coordinate: CLLocationCoordinate2D
    var id: String { name }
    var file: URL { Bundle.main.bundleURL.appendingPathComponent("TrailCatalog").appendingPathComponent(name).appendingPathExtension("gpx") }

    static let all: [CatalogTrail] = [
        CatalogTrail(name: "Кок-Жайляу и водопад Батарейка", area: "Малое Алматинское ущелье", km: 6.5, returnsToStart: false,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/urochishche-kok-zhaylau/kok-zhaylau-i-vodopad-batareyka/")!,
                     coordinate: .init(latitude: 43.140268, longitude: 77.007784)),
        CatalogTrail(name: "Народная тропа на Кок-Жайляу", area: "Со стороны Бутаковки", km: 7.7, returnsToStart: false,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/predgorya-na-zapad/narodnaya-tropa-na-kok-zhaylau/")!,
                     coordinate: .init(latitude: 43.143512, longitude: 76.999915)),
        CatalogTrail(name: "Алма-Арасан", area: "Проходное ущелье", km: 7.8, returnsToStart: true,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/bolshoe-almatinskoe-ushchele-bau/prokhodnoe-ushchele/urochishche-alma-arasan/alma-arasan/")!,
                     coordinate: .init(latitude: 43.081961, longitude: 76.907715)),
        CatalogTrail(name: "Нижний Бутаковский водопад", area: "Бутаковское ущелье", km: 8.1, returnsToStart: false,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/butakovskoe-ushchele/nizhny-butakovsky-vodopad/")!,
                     coordinate: .init(latitude: 43.172156, longitude: 77.114029)),
        CatalogTrail(name: "Фурмановка и Панорама", area: "Через ущелье Кимасар", km: 8.1, returnsToStart: false,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/ushchele-kimasar/furmanovka-panorama-standart/")!,
                     coordinate: .init(latitude: 43.142290, longitude: 77.116790)),
        CatalogTrail(name: "Верхний Бутаковский водопад", area: "Бутаковское ущелье", km: 9.6, returnsToStart: false,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/butakovskoe-ushchele/verkhny-butakovsky-vodopad/")!,
                     coordinate: .init(latitude: 43.156091, longitude: 77.121344)),
        CatalogTrail(name: "Водопады Горельника и Орлиное гнездо", area: "Ущелье Горельник", km: 10.2, returnsToStart: true,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/ushchele-gorelnik/vodopady-gorelnika-orlinoe-gnezdo/")!,
                     coordinate: .init(latitude: 43.119477, longitude: 77.052329)),
        CatalogTrail(name: "Кок-Жайляу со стороны Казачки", area: "Ущелье Терисбутак", km: 10.2, returnsToStart: true,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/bolshoe-almatinskoe-ushchele-bau/ushchele-terisbutak-kazachka/kok-zhaylyau-s-kazachki/")!,
                     coordinate: .init(latitude: 43.142045, longitude: 77.003890)),
        CatalogTrail(name: "Кимасаровские качели", area: "Ущелье Кимасар", km: 10.6, returnsToStart: true,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/ushchele-kimasar/kimasarovskie-kacheli/")!,
                     coordinate: .init(latitude: 43.159578, longitude: 77.103632)),
        CatalogTrail(name: "Три Брата", area: "Скалы над Кок-Жайляу", km: 13.1, returnsToStart: true,
                     source: URL(string: "https://demal.kz/route/zailiyskiy-alatau/maloe-almatinskoe-ushchele/urochishche-kok-zhaylau/tri-brata/")!,
                     coordinate: .init(latitude: 43.126778, longitude: 77.013660))
    ]
}

struct ImportedPath {
    let name: String
    let lines: [MKPolyline]
    var startCoordinate: CLLocationCoordinate2D? {
        guard let first = lines.first, first.pointCount > 0 else { return nil }
        return first.points()[0].coordinate
    }

    var bounds: MKMapRect {
        lines.reduce(MKMapRect.null) { $0.union($1.boundingMapRect) }
    }
}

final class GPXReader: NSObject, XMLParserDelegate {
    private var path: [String] = []
    private var points: [CLLocationCoordinate2D] = []
    private var lines: [MKPolyline] = []

    static func read(_ url: URL) throws -> ImportedPath {
        let reader = GPXReader()
        guard let parser = XMLParser(contentsOf: url) else { throw CocoaError(.fileReadUnknown) }
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.lines.isEmpty else {
            throw NSError(domain: "GPX", code: 1, userInfo: [NSLocalizedDescriptionKey: "Нужен GPX с линией трека или маршрута и хотя бы двумя точками."])
        }
        return ImportedPath(name: url.deletingPathExtension().lastPathComponent, lines: reader.lines)
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        path.append(element)
        guard path == ["gpx", "trk", "trkseg", "trkpt"] || path == ["gpx", "rte", "rtept"] else { return }
        guard let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init),
              (-90...90).contains(lat), (-180...180).contains(lon) else { parser.abortParsing(); return }
        points.append(.init(latitude: lat, longitude: lon))
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if path == ["gpx", "trk", "trkseg"] || path == ["gpx", "rte"] {
            if points.count >= 2 { lines.append(MKPolyline(coordinates: points, count: points.count)) }
            points.removeAll(keepingCapacity: true)
        }
        path.removeLast()
    }
}

final class MapState: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var imported: ImportedPath?
    @Published var pickingFile = false
    @Published var files: [URL] = []
    let library = URL.documentsDirectory.appending(path: "ImportedGPX")
    var hasPlan: Bool { imported != nil || destination != nil }

    func refreshLibrary() {
        files = ((try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "gpx" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private let locator = CLLocationManager()
    private var locating = false
    private var fallback: URLSessionDataTask?
    private var generation = UUID()
    @Published var footLine: MKPolyline?
    @Published var footDistance = 0.0

    override init() {
        super.init()
        locator.delegate = self
        locator.desiredAccuracy = kCLLocationAccuracyBest
    }

    @Published var camera: MapCameraPosition = .rect(Destination.overview)
    @Published var preview: Destination?
    @Published var trailPreview: CatalogTrail?
    @Published var history = false
    @Published var showingCredits = true
    @Published var choosing = false
    @Published var destination: Destination?
    @Published var route: MKRoute?
    @Published var routeStatus = ""
    @Published var stepIndex = 0
    private var pending: MKDirections?

    func clearRoute() {
        generation = UUID()
        locating = false
        locator.stopUpdatingLocation()
        fallback?.cancel()
        fallback = nil
        footLine = nil
        pending?.cancel()
        pending = nil
        route = nil
        stepIndex = 0
        routeStatus = ""
    }

    var targetCoordinate: CLLocationCoordinate2D? {
        imported?.startCoordinate ?? destination?.coordinate
    }

    func plan(to place: Destination) {
        destination = place
        planFromCurrentLocation()
    }

    func planFromCurrentLocation() {
        clearRoute()
        guard targetCoordinate != nil else { return }
        routeStatus = "Определяем начало маршрута…"
        locating = true
        locate()
    }

    private func locate() {
        switch locator.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: locator.requestLocation()
        case .notDetermined: locator.requestWhenInUseAuthorization()
        default:
            locating = false
            routeStatus = "Не удалось определить старт. Разрешите GoWay доступ к геопозиции в настройках iPhone."
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if locating && manager.authorizationStatus != .notDetermined { locate() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard locating else { return }
        locating = false
        routeStatus = "Не удалось определить старт. Проверьте доступ к геопозиции и повторите на открытом месте."
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard locating, let target = targetCoordinate else { return }
        locating = false
        guard let fix = locations.last, (0...250).contains(fix.horizontalAccuracy),
              abs(fix.timestamp.timeIntervalSinceNow) < 120 else {
            routeStatus = "Не удалось точно определить старт. Включите точную геопозицию и повторите."
            return
        }
        if imported != nil && fix.horizontalAccuracy <= 30 &&
            fix.distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude)) <= 25 {
            routeStatus = "Вы у старта GPX"
            return
        }
        let start = fix.coordinate
        routeStatus = "Строим пеший маршрут…"
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: target))
        request.transportType = .walking
        let directions = MKDirections(request: request)
        pending = directions
        directions.calculate { [weak self] response, _ in
            guard let self, self.pending === directions else { return }
            self.pending = nil
            guard let route = response?.routes.first, route.polyline.pointCount > 1 else {
                self.requestFootRoute(from: start, to: target)
                return
            }
            self.route = route
            self.stepIndex = route.steps.firstIndex { !$0.instructions.isEmpty } ?? 0
            let bounds = route.polyline.boundingMapRect.union(self.imported?.bounds ?? .null)
            self.camera = .rect(bounds.insetBy(dx: -max(300, bounds.width * 0.15), dy: -max(300, bounds.height * 0.15)))
        }
    }

    private func requestFootRoute(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) {
        routeStatus = "Ищем пеший путь по OpenStreetMap…"
        let pair = "\(start.longitude),\(start.latitude);\(end.longitude),\(end.latitude)"
        let url = URL(string: "https://routing.openstreetmap.de/routed-foot/route/v1/driving/\(pair)?geometries=geojson&overview=full&radiuses=150;200")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("GoWay-iOS/1.0", forHTTPHeaderField: "User-Agent")
        let token = generation
        fallback = URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                guard self.generation == token else { return }
                self.fallback = nil
                guard error == nil, let data,
                      let result = try? JSONDecoder().decode(FootResponse.self, from: data) else {
                    self.routeStatus = "Не удалось получить ответ сервиса маршрутов. Проверьте интернет и повторите."
                    return
                }
                guard result.code == "Ok", let path = result.routes?.first else {
                    self.routeStatus = ["NoRoute", "NoSegment"].contains(result.code)
                        ? "Не удалось найти соединённые пешие тропы между стартом и целью."
                        : "Не удалось получить маршрут от сервиса. Попробуйте позже."
                    return
                }
                let points = path.geometry.coordinates.compactMap { pair -> CLLocationCoordinate2D? in
                    guard pair.count >= 2 else { return nil }
                    return CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0])
                }
                guard points.count >= 2 else {
                    self.routeStatus = "Не удалось получить линию пешего пути."
                    return
                }
                let line = MKPolyline(coordinates: points, count: points.count)
                self.footDistance = path.distance
                self.footLine = line
                let bounds = line.boundingMapRect.union(self.imported?.bounds ?? .null)
                self.camera = .rect(bounds.insetBy(dx: -max(300, bounds.width * 0.15), dy: -max(300, bounds.height * 0.15)))
            }
        }
        fallback?.resume()
    }

    func advance(at fix: Fix) {
        guard let steps = route?.steps, steps.indices.contains(stepIndex) else { return }
        let line = steps[stepIndex].polyline
        guard line.pointCount > 0 else { return }
        let end = line.points()[line.pointCount - 1].coordinate
        if fix.location.distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude)) < 25,
           let next = steps.indices.first(where: { $0 > stepIndex && !steps[$0].instructions.isEmpty }) {
            stepIndex = next
        }
    }
}

struct Destination: Identifiable {
    let name: String
    let detail: String
    let icon: String
    let coordinate: CLLocationCoordinate2D
    var id: String { name }

    static var overview: MKMapRect {
        let coordinates = almaty.map(\.coordinate) + CatalogTrail.all.map(\.coordinate)
        let bounds = coordinates.reduce(MKMapRect.null) { rect, coordinate in
            let point = MKMapPoint(coordinate)
            return rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
        }
        return bounds.insetBy(dx: -bounds.width * 0.18, dy: -bounds.height * 0.18)
    }

    static let almaty = [
        Destination(
            name: "Горельник · тёплый источник", detail: "Цель у входа в ущелье Горельник, между Медеу и Шымбулаком. Здесь из-под земли выходит тёплая вода.",
            icon: "drop", coordinate: .init(latitude: 43.141389, longitude: 77.066389)
        ),
        Destination(
            name: "Нижний водопад Горельника", detail: "Выше по ущелью вода падает со скал на боковом притоке Горельника. Метка у нижнего водопада, на высоте около 2 435 м.",
            icon: "water.waves", coordinate: .init(latitude: 43.121111, longitude: 77.053056)
        ),
        Destination(
            name: "Кок-Жайляу", detail: "Горные луга между Малым и Большим Алматинскими ущельями. Цель прогулки — открытое плато с видом на горные склоны.",
            icon: "mountain.2", coordinate: .init(latitude: 43.152778, longitude: 77.022222)
        ),
        Destination(
            name: "Медеу", detail: "Высокогорный каток в долине Малой Алматинки. Удобный ориентир для прогулки в нижней части ущелья.",
            icon: "mountain.2", coordinate: .init(latitude: 43.1575, longitude: 77.0585)
        ),
        Destination(
            name: "Шымбулак", detail: "Горный курорт выше Медеу. Метка у базы курорта, откуда канатная дорога поднимается к Талгарскому перевалу.",
            icon: "tram", coordinate: .init(latitude: 43.1284, longitude: 77.0806)
        ),
        Destination(
            name: "Большое Алматинское озеро", detail: "Высокогорное озеро в Большом Алматинском ущелье. С берега открывается вид на водную чашу в окружении вершин.",
            icon: "water.waves", coordinate: .init(latitude: 43.051437, longitude: 76.984917)
        )
    ]
}

struct TrailDrawing: MapContent {
    let lines: [MKPolyline]
    let endpoints: Bool
    private let ink = Color(red: 0.05, green: 0.38, blue: 0.39)

    var body: some MapContent {
        ForEach(lines.indices, id: \.self) { index in
            MapPolyline(lines[index]).stroke(.white.opacity(0.94), style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
            MapPolyline(lines[index]).stroke(ink, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
        if endpoints, let first = lines.first, let last = lines.last, first.pointCount > 0, last.pointCount > 0 {
            let start = first.points()[0]
            let finish = last.points()[last.pointCount - 1]
            let together = start.distance(to: finish) < 5
            Marker(together ? "Старт и финиш" : "Старт", systemImage: "figure.hiking", coordinate: start.coordinate).tint(ink)
            if !together {
                Marker("Финиш", systemImage: "flag.checkered", coordinate: finish.coordinate).tint(.indigo)
            }
        }
    }
}

private struct PreviewPoint {
    let distance: Double
    let point: MKMapPoint
}

private final class PreviewState: ObservableObject {
    @Published var track: ImportedPath?
    @Published var camera: MapCameraPosition = .automatic
    @Published var progress = 0.0
    @Published var error: String?
    private var samples: [PreviewPoint] = []
    var length: Double { samples.last?.distance ?? 0 }

    func load(_ track: ImportedPath) {
        var distance = 0.0
        samples = []
        for line in track.lines {
            let points = line.points()
            for i in 0..<line.pointCount {
                if i > 0 { distance += points[i - 1].distance(to: points[i]) }
                samples.append(PreviewPoint(distance: distance, point: points[i]))
            }
        }
        self.track = track
        fit()
    }

    func fit() {
        guard let bounds = track?.bounds else { return }
        camera = .rect(bounds.insetBy(dx: -max(350, bounds.width * 0.22), dy: -max(350, bounds.height * 0.22)))
    }

    var cursor: CLLocationCoordinate2D? {
        guard let first = samples.first else { return nil }
        let target = progress * length
        var lower = 0
        var upper = samples.count - 1
        while lower < upper {
            let mid = (lower + upper) / 2
            if samples[mid].distance < target { lower = mid + 1 } else { upper = mid }
        }
        guard lower > 0 else { return first.point.coordinate }
        let a = samples[lower - 1], b = samples[lower]
        guard b.distance > a.distance else { return b.point.coordinate }
        let t = (target - a.distance) / (b.distance - a.distance)
        return MKMapPoint(x: a.point.x + t * (b.point.x - a.point.x), y: a.point.y + t * (b.point.y - a.point.y)).coordinate
    }
}

private struct TrailPreviewCard: View {
    let trail: CatalogTrail
    let open: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = PreviewState()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if let track = model.track {
                    Map(position: $model.camera) {
                        TrailDrawing(lines: track.lines, endpoints: true)
                        if let cursor = model.cursor, model.progress > 0 && model.progress < 1 {
                            Annotation("На маршруте", coordinate: cursor) {
                                Circle().fill(.orange).frame(width: 15, height: 15)
                                    .overlay { Circle().stroke(.white, lineWidth: 3) }.shadow(radius: 2)
                            }.annotationTitles(.hidden)
                        }
                    }
                    .mapStyle(.standard(elevation: .realistic, pointsOfInterest: .excludingAll))
                    .overlay(alignment: .bottomTrailing) {
                        Button { model.fit() } label: { Image(systemName: "viewfinder").padding(9) }
                            .background(.regularMaterial, in: Circle()).padding(8)
                            .accessibilityLabel("Показать весь маршрут")
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    HStack {
                        Text("От старта")
                        Spacer()
                        Text(String(format: "%.1f / %.1f км", model.progress * model.length / 1000, model.length / 1000))
                            .monospacedDigit()
                    }.font(.subheadline)
                    Slider(value: $model.progress).tint(.teal).accessibilityLabel("Положение на маршруте")
                } else if let error = model.error {
                    Text(error)
                } else { ProgressView() }
                Text(trail.area).font(.subheadline).foregroundStyle(.secondary)
                Label(trail.returnsToStart ? "Возвращение к старту" : "В одну сторону", systemImage: trail.returnsToStart ? "arrow.uturn.backward" : "arrow.right")
                Link("Описание на Demal.kz", destination: trail.source).font(.caption)
                Button(action: open) { Label("Открыть трек", systemImage: "map").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(.teal).controlSize(.large)
            }
            .padding().navigationTitle(trail.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Закрыть") { dismiss() } }
            .task {
                do {
                    let track = try await Task.detached { try GPXReader.read(trail.file) }.value
                    model.load(track)
                } catch { model.error = error.localizedDescription }
            }
        }.presentationDetents([.large]).presentationDragIndicator(.visible)
    }
}

struct TrailMap: View {
    @StateObject private var recorder = Recorder()
    @StateObject private var state = MapState()

    private func openGPX(_ url: URL, importing: Bool) {
        Task { @MainActor in
            do {
                let library = state.library
                let track = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let path = try GPXReader.read(url)
                    guard importing else { return path }
                    let fm = FileManager.default
                    try fm.createDirectory(at: library, withIntermediateDirectories: true)
                    var target = library.appendingPathComponent(path.name).appendingPathExtension("gpx")
                    var version = 2
                    while fm.fileExists(atPath: target.path) {
                        target = library.appendingPathComponent("\(path.name) (\(version))").appendingPathExtension("gpx")
                        version += 1
                    }
                    try Data(contentsOf: url).write(to: target, options: .atomic)
                    return ImportedPath(name: target.deletingPathExtension().lastPathComponent, lines: path.lines)
                }.value
                state.clearRoute()
                state.destination = nil
                recorder.selected = nil
                state.imported = track
                state.planFromCurrentLocation()
                let bounds = track.bounds
                state.camera = .rect(bounds.insetBy(dx: -max(250, bounds.width * 0.15), dy: -max(250, bounds.height * 0.15)))
                state.refreshLibrary()
                state.choosing = false
            } catch {
                state.choosing = false
                recorder.message = error.localizedDescription
            }
        }
    }

    private var actionTitle: String {
        if recorder.active != nil { return "Завершить" }
        return !state.hasPlan ? "Выбор маршрутов" : "Начать запись"
    }

    private func selectDestination(_ place: Destination) {
        recorder.selected = nil
        state.imported = nil
        state.preview = nil
        state.choosing = false
        state.plan(to: place)
        state.camera = .region(MKCoordinateRegion(center: place.coordinate, latitudinalMeters: 2400, longitudinalMeters: 2400))
    }

    var body: some View {
        Map(position: $state.camera) {
            UserAnnotation()
            if let track = state.imported {
                TrailDrawing(lines: track.lines, endpoints: true)
            }
            if let place = state.destination {
                Marker(place.name, systemImage: place.icon, coordinate: place.coordinate).tint(.teal)
            }
            if !state.hasPlan && recorder.shown == nil {
                ForEach(CatalogTrail.all) { trail in
                    Annotation(trail.name, coordinate: trail.coordinate) {
                        Button { state.trailPreview = trail } label: {
                            Image(systemName: "figure.hiking")
                                .foregroundStyle(.white).padding(8)
                                .background(.indigo, in: Circle())
                        }.buttonStyle(.plain).accessibilityLabel(trail.name)
                    }
                }
                ForEach(Destination.almaty) { place in
                    Annotation(place.name, coordinate: place.coordinate) {
                        Button {
                            state.preview = place
                        } label: {
                            Image(systemName: place.icon)
                                .font(.headline)
                                .frame(width: 32, height: 32)
                                .foregroundStyle(.white)
                                .background(.teal, in: Circle())
                                .overlay { Circle().stroke(.white, lineWidth: 2) }
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(place.name)
                    }
                }
            }
            if let line = state.footLine { MapPolyline(line).stroke(.cyan, style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: state.imported == nil ? [] : [9, 6])) }
            if let route = state.route {
                MapPolyline(route.polyline).stroke(.cyan, style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: state.imported == nil ? [] : [9, 6]))
            }
            if let walk = recorder.shown, let first = walk.points.first {
                Marker("Начало записи", coordinate: first.coordinate).tint(.green)
                ForEach(walk.coloredSections) { section in
                    MapPolyline(coordinates: section.coordinates).stroke(section.quality.color, lineWidth: 6)
                }
            }
        }
        .mapStyle(.hybrid(elevation: .realistic))
        .safeAreaInset(edge: .top) {
            if state.showingCredits {
                VStack(spacing: 3) {
                    Text("GoWay").font(.headline)
                    Text("Made by Андрей и Леонард").font(.subheadline)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .allowsHitTesting(false)
                .task {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    withAnimation { state.showingCredits = false }
                }
            }
        }
        .mapControls { MapUserLocationButton(); MapCompass(); MapScaleView() }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(recorder.active == nil ? (state.imported?.name ?? state.destination?.name ?? "GoWay") : "Идёт запись").font(.title.bold())
                    Spacer()
                    Button("История") { state.history = true }
                        .disabled(recorder.walks.isEmpty || recorder.active != nil)
                }
                if let target = state.targetCoordinate {
                    if let route = state.route {
                        Label((state.imported == nil ? "Пешком до цели · " : "До старта GPX · ") + route.distance.formatted(.number.scale(0.001).precision(.fractionLength(1))) + " км по маршруту", systemImage: "figure.walk")
                        if route.steps.indices.contains(state.stepIndex) {
                            Text(route.steps[state.stepIndex].instructions).font(.subheadline)
                        }
                    } else if state.footLine != nil {
                        Label(String(format: state.imported == nil ? "По пешему пути · %.1f км" : "До старта GPX · %.1f км", state.footDistance / 1000), systemImage: "figure.walk")
                        HStack {
                            Link("© OpenStreetMap", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                            Link("Исправить карту", destination: URL(string: "https://www.openstreetmap.org/fixthemap")!)
                        }.font(.caption)
                    } else {
                        Text(state.routeStatus).font(.subheadline)
                        if state.routeStatus.hasPrefix("Не удалось") {
                            HStack {
                                Button("Повторить") { state.planFromCurrentLocation() }
                                if let url = URL(string: "https://www.google.com/maps/dir/?api=1&travelmode=walking&destination=\(target.latitude),\(target.longitude)") {
                                    Link("Google Карты", destination: url)
                                }
                            }
                        }
                    }
                }
                if let walk = recorder.shown {
                    if recorder.active == nil {
                        Text("Мобильный интернет").font(.subheadline.bold())
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading) {
                            ForEach(InternetQuality.allCases, id: \.self) { quality in
                                Label {
                                    Text(quality.rawValue)
                                } icon: {
                                    Capsule().fill(quality.color).frame(width: 18, height: 5)
                                }.font(.caption)
                            }
                        }
                    } else if let sample = walk.internet?.last {
                        Label(sample.label + " · ответов " + String(sample.successes ?? 0) + "/3 · " + sample.fix.time.formatted(date: .omitted, time: .standard), systemImage: "antenna.radiowaves.left.and.right")
                            .foregroundStyle(sample.quality.color)
                            .font(.subheadline)
                    }
                    Text(walk.points.isEmpty ? "Ищем сигнал GPS…" : String(format: "%.2f км", walk.meters / 1000))
                        .monospacedDigit()
                }
                if state.hasPlan && recorder.active == nil {
                    Button("Сменить направление") { state.choosing = true }
                }
                Button {
                    if !state.hasPlan && recorder.active == nil {
                        state.choosing = true
                    } else if recorder.active == nil {
                        state.camera = .userLocation(fallback: .automatic)
                        recorder.start()
                    } else {
                        recorder.stop()
                        state.clearRoute()
                        state.imported = nil
                        state.destination = nil
                    }
                } label: {
                    Label(actionTitle, systemImage: recorder.active != nil ? "stop.fill" : (!state.hasPlan ? "map" : "record.circle"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(recorder.waiting)
            }.padding().background(.regularMaterial)
        }
        .onChange(of: recorder.active?.points.last?.time) {
            if let fix = recorder.active?.points.last { state.advance(at: fix) }
        }
        .onAppear {
            if recorder.gps.authorizationStatus == .notDetermined {
                recorder.gps.requestWhenInUseAuthorization()
            }
        }
        .sheet(item: $state.trailPreview) { trail in
            TrailPreviewCard(trail: trail) {
                state.trailPreview = nil
                openGPX(trail.file, importing: false)
            }
        }
        .sheet(item: $state.preview) { place in
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    Text(place.name).font(.title2.bold())
                    Spacer()
                    Button { state.preview = nil } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2)
                    }.accessibilityLabel("Закрыть")
                }
                Text(place.detail)
                Button { selectDestination(place) } label: {
                    Label("Построить маршрут", systemImage: "figure.walk").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }.padding().presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $state.choosing) {
            NavigationStack {
                List {
                    ForEach(CatalogTrail.all) { trail in
                        Button(trail.name) { openGPX(trail.file, importing: false) }
                    }
                    ForEach(Destination.almaty) { place in
                        Button(place.name) { selectDestination(place) }
                    }
                    ForEach(state.files, id: \.self) { file in
                        Button(file.deletingPathExtension().lastPathComponent) {
                            openGPX(file, importing: false)
                        }
                    }
                }
                .buttonStyle(.plain)
                .listStyle(.plain)
                .onAppear { state.refreshLibrary() }
                .fileImporter(isPresented: $state.pickingFile, allowedContentTypes: [UTType(filenameExtension: "gpx") ?? .xml, .xml]) { result in
                    switch result {
                    case .success(let url): openGPX(url, importing: true)
                    case .failure(let error):
                        if (error as NSError).code != NSUserCancelledError {
                            state.choosing = false
                            recorder.message = error.localizedDescription
                        }
                    }
                }
                .navigationTitle("Маршруты")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { state.pickingFile = true } label: {
                            Label("Загрузить GPX", systemImage: "square.and.arrow.down")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Закрыть") { state.choosing = false }
                    }
                }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $state.history) {
            NavigationStack {
                List(recorder.walks) { walk in
                    Button {
                        recorder.selected = walk.id
                        state.clearRoute()
                        state.imported = nil
                        state.destination = nil
                        state.camera = .automatic
                        state.history = false
                    } label: {
                        HStack {
                            Text(walk.start.formatted(date: .abbreviated, time: .shortened))
                            Spacer()
                            Text(String(format: "%.2f км", walk.meters / 1000))
                        }
                    }
                }.navigationTitle("История записей")
            }.presentationDragIndicator(.visible)
        }
        .alert("GoWay", isPresented: Binding(get: { recorder.message != nil }, set: { if !$0 { recorder.message = nil } })) {
            Button("Закрыть") { recorder.message = nil }
        } message: { Text(recorder.message ?? "") }
    }
}
    