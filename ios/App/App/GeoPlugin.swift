import Foundation
import UIKit
import Capacitor
import CoreLocation
import MapKit
import UserNotifications

/// Gym arrival: the phone notices you walked into a gym you pinned, tells you,
/// and leaves a note for the web app so it can forge today's split day.
///
/// Two pieces, on purpose:
/// - `GeoHub` owns the CLLocationManager and lives for the whole process. iOS
///   relaunches a killed app in the background to deliver a region entry, and
///   at that point there is no web view and no plugin — only AppDelegate. So
///   AppDelegate starts the hub, the hub gets the event, posts the
///   notification, and stores the arrival in UserDefaults for JS to pick up.
/// - `GeoPlugin` is the thin bridge JS talks to.
///
/// Region monitoring is the cheap kind of location: the OS watches cell/Wi-Fi
/// fences for us, so no `location` background mode and no GPS kept running.
/// Everything stays on the device; the coordinates never go to a server.
final class GeoHub: NSObject, CLLocationManagerDelegate {
    static let shared = GeoHub()

    static let prefix = "fc.gym."
    static let minRadius: Double = 75
    static let maxRadius: Double = 400
    /* Walking out to the car for a water bottle shouldn't ping you twice. */
    static let debounce: TimeInterval = 4 * 3600

    private enum Key {
        static let lines    = "fatcamp.geo.lines"
        static let plan     = "fatcamp.geo.plan"
        static let regions  = "fatcamp.geo.regions"
        static let lastLine = "fatcamp.geo.lastLine"
        static let pending  = "fatcamp.geo.pending"
        static func last(_ id: String) -> String { "fatcamp.geo.last.\(id)" }
    }

    /// Used only when JS never handed us its own list (first launch after an
    /// update, say). Same voice as the app's lines.
    private static let fallbackLines = [
        "The bar doesn't care how your day went.",
        "You showed up. That's the hard rep.",
        "Lights on, phone down, first set.",
        "Nobody remembers the drive. They remember the PR.",
        "Warm up like you mean it.",
        "Same iron, better you.",
        "Earn the shower.",
        "Ten minutes in and you'll be glad.",
        "Today's sets won't log themselves.",
        "Walk in like you own a rack."
    ]

    private(set) var manager: CLLocationManager?
    private let defaults = UserDefaults.standard

    /// Set by GeoPlugin while the bridge is alive.
    var onArrival: (([String: Any]) -> Void)?

    /* Permission requests wait here until iOS answers (or clearly won't). */
    private var authWaiters: [(String) -> Void] = []
    private var wantAlways = false
    private var sawPrompt = false
    private var promptGen = 0
    /// fences started by monitor() whose inside/outside answer is still due
    private var stateAsked = Set<String>()
    private var activeObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?

    /// Idempotent. Must run on the main thread: the manager delivers its
    /// callbacks on the run loop of the thread that created it.
    func start() {
        if Thread.isMainThread == false {
            DispatchQueue.main.async { self.start() }
            return
        }
        guard manager == nil else { return }
        let m = CLLocationManager()
        m.delegate = self
        manager = m
    }

    // MARK: status

    var available: Bool {
        CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self)
    }

    var authString: String {
        guard let m = manager else { return "notDetermined" }
        switch m.authorizationStatus {
        case .notDetermined:       return "notDetermined"
        case .authorizedWhenInUse: return "whenInUse"
        case .authorizedAlways:    return "always"
        case .denied:              return "denied"
        case .restricted:          return "restricted"
        @unknown default:          return "notDetermined"
        }
    }

    /// Region monitoring does not run under "approximate location", so JS
    /// needs to know to tell the person to flip Precise on.
    var precise: Bool {
        guard let m = manager else { return false }
        return m.accuracyAuthorization == .fullAccuracy
    }

    var monitoringIds: [String] {
        guard let m = manager else { return [] }
        return m.monitoredRegions.map(\.identifier).filter { $0.hasPrefix(GeoHub.prefix) }.sorted()
    }

    // MARK: permission

    /// iOS's two-step: While Using first, then Always. The Always prompt is only
    /// shown once per install; after that the call does nothing and no delegate
    /// callback comes, so we watch whether the app actually lost focus to a
    /// prompt and settle on the current answer if it didn't.
    func requestPermission(always: Bool, done: @escaping (String) -> Void) {
        start()
        DispatchQueue.main.async {
            guard let m = self.manager else { done("notDetermined"); return }
            self.authWaiters.append(done)
            self.wantAlways = always
            switch m.authorizationStatus {
            case .notDetermined:
                self.watchForPrompt()
                m.requestWhenInUseAuthorization()
            case .authorizedWhenInUse where always:
                self.watchForPrompt()
                m.requestAlwaysAuthorization()
            default:
                self.settle()
            }
        }
    }

    private func watchForPrompt() {
        sawPrompt = false
        promptGen += 1
        let gen = promptGen
        let nc = NotificationCenter.default
        if resignObserver == nil {
            resignObserver = nc.addObserver(forName: UIApplication.willResignActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
                self?.sawPrompt = true
            }
        }
        if activeObserver == nil {
            /* Coming back from a prompt: the auth callback usually beats this,
               but if the person picked the answer they already had, there is no
               callback at all. */
            activeObserver = nc.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.sawPrompt else { return }
                /* If the auth callback starts step two (the Always sheet) inside
                   this window, promptGen moves on and this settle is stale: it
                   would resolve "whenInUse" with the Always sheet still up. */
                let gen = self.promptGen
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    guard self.promptGen == gen else { return }
                    self.settle()
                }
            }
        }
        /* No prompt took focus within a moment: iOS declined to ask. */
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.promptGen == gen, !self.sawPrompt else { return }
            self.settle()
        }
    }

    private func settle() {
        guard !authWaiters.isEmpty else { return }
        let a = authString
        let ws = authWaiters
        authWaiters = []
        wantAlways = false
        sawPrompt = false
        if let o = activeObserver { NotificationCenter.default.removeObserver(o); activeObserver = nil }
        if let o = resignObserver { NotificationCenter.default.removeObserver(o); resignObserver = nil }
        ws.forEach { $0(a) }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        guard !authWaiters.isEmpty else { return }
        switch m.authorizationStatus {
        case .notDetermined:
            return                                   // first callback fires on creation; still waiting
        case .authorizedWhenInUse where wantAlways:
            /* Step two. Asked right away the Always sheet follows the first one. */
            wantAlways = false
            watchForPrompt()
            m.requestAlwaysAuthorization()
        default:
            settle()
        }
    }

    // MARK: monitoring

    /// Makes the fences we own (`fc.gym.*`) match this list. Anything else a
    /// future feature monitors is left alone. Only fences that were removed or
    /// moved are stopped: JS calls this on every launch and resume, and
    /// restarting a fence resets iOS's idea of whether you're inside it, so
    /// opening the app in the gym's parking lot would swallow the arrival.
    @discardableResult
    func monitor(regions: [[String: Any]], lines: [String]?, plan: [String: Any]?) -> [String] {
        start()
        if let lines = lines {
            let clean = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            defaults.set(clean, forKey: Key.lines)
        }
        if let plan = plan, JSONSerialization.isValidJSONObject(plan),
           let data = try? JSONSerialization.data(withJSONObject: plan) {
            defaults.set(data, forKey: Key.plan)
        }

        guard let m = manager else { return [] }
        var current: [String: CLCircularRegion] = [:]
        for r in m.monitoredRegions where r.identifier.hasPrefix(GeoHub.prefix) {
            if let c = r as? CLCircularRegion { current[c.identifier] = c } else { m.stopMonitoring(for: r) }
        }

        var kept: [[String: Any]] = []
        var ids: [String] = []
        let osMax = m.maximumRegionMonitoringDistance
        /* iOS allows 20 regions per app in total. */
        for r in regions.prefix(20) {
            guard let id = r["id"] as? String, id.hasPrefix(GeoHub.prefix),
                  let lat = GeoHub.num(r["lat"]), let lon = GeoHub.num(r["lon"]),
                  CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            else { continue }
            var radius = min(max(GeoHub.num(r["radius"]) ?? 150, GeoHub.minRadius), GeoHub.maxRadius)
            if osMax > 0 { radius = min(radius, osMax) }
            let name = (r["name"] as? String) ?? ""
            if available {
                if let old = current.removeValue(forKey: id),
                   abs(old.center.latitude - lat) < 1e-6, abs(old.center.longitude - lon) < 1e-6,
                   abs(old.radius - radius) < 0.5 {
                    /* unchanged: leave it running so its inside/outside state holds */
                } else {
                    let region = CLCircularRegion(center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                                                  radius: radius, identifier: id)
                    region.notifyOnEntry = true
                    region.notifyOnExit = false
                    m.startMonitoring(for: region)
                    /* a new fence you're already inside never "enters"; ask where we are */
                    stateAsked.insert(id)
                    m.requestState(for: region)
                }
            }
            kept.append(["id": id, "lat": lat, "lon": lon, "radius": radius, "name": name])
            ids.append(id)
        }
        /* whatever's left in current was dropped or moved off the list */
        for (_, r) in current { m.stopMonitoring(for: r) }
        if let data = try? JSONSerialization.data(withJSONObject: kept) {
            defaults.set(data, forKey: Key.regions)
        }
        return ids
    }

    func locationManager(_ m: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        /* Usually too many regions or no permission; status() shows what took. */
        NSLog("[Geo] monitoring failed for \(region?.identifier ?? "?"): \(error.localizedDescription)")
    }

    func locationManager(_ m: CLLocationManager, didEnterRegion region: CLRegion) {
        guard region.identifier.hasPrefix(GeoHub.prefix) else { return }
        arrived(at: region.identifier)
    }

    /// Answers requestState for a fence just started. iOS also calls this on
    /// ordinary crossings, which didEnterRegion already handles, so only the
    /// ones we asked about count; the 4 h debounce covers any overlap.
    func locationManager(_ m: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        let id = region.identifier
        guard id.hasPrefix(GeoHub.prefix), stateAsked.remove(id) != nil else { return }
        if state == .inside { arrived(at: id) }
    }

    // MARK: arrival

    private func arrived(at id: String) {
        let now = Date()
        if let last = defaults.object(forKey: Key.last(id)) as? Double,
           now.timeIntervalSince1970 - last < GeoHub.debounce { return }
        defaults.set(now.timeIntervalSince1970, forKey: Key.last(id))

        /* A relaunch from killed gives us a few seconds; ask for a little more
           so the notification is posted before iOS suspends us again. */
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }

        let name = regionName(id)
        let line = nextLine()
        let day = GeoHub.dayKey(now)
        let planned = plannedDay(day, regionId: id)

        var arrival: [String: Any] = [
            "regionId": id,
            "name": name,
            "at": Int64(now.timeIntervalSince1970 * 1000),
            "day": day,
            "line": line
        ]
        arrival["planned"] = planned ?? NSNull()
        if let data = try? JSONSerialization.data(withJSONObject: arrival) {
            defaults.set(data, forKey: Key.pending)
        }

        let content = UNMutableNotificationContent()
        content.title = "Arrived at the gym"
        if let p = planned, let title = p["title"] as? String, !title.isEmpty {
            content.body = "\(title) day is ready — open Fatcamp and it's forged. \(line)"
        } else {
            content.body = line
        }
        content.sound = .default
        content.userInfo = ["fatcampArrival": id]
        /* Never a numeric id: the reminder code cancels by integer id and must
           not be able to touch these. */
        let req = UNNotificationRequest(identifier: "fc.arrive.\(Int64(now.timeIntervalSince1970 * 1000))",
                                        content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { _ in
            DispatchQueue.main.async {
                if bg != .invalid { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }
            }
        }

        DispatchQueue.main.async { self.onArrival?(arrival) }
    }

    /// A different line from last time, every time.
    private func nextLine() -> String {
        var lines = (defaults.array(forKey: Key.lines) as? [String]) ?? []
        if lines.isEmpty { lines = GeoHub.fallbackLines }
        guard lines.count > 1 else { return lines.first ?? "" }
        let prev = defaults.object(forKey: Key.lastLine) as? Int ?? -1
        var i = Int.random(in: 0..<lines.count)
        if i == prev { i = (i + 1 + Int.random(in: 0..<(lines.count - 1))) % lines.count }
        defaults.set(i, forKey: Key.lastLine)
        return lines[i]
    }

    /// Today's split day, but only if it was meant for this gym (or any gym).
    private func plannedDay(_ day: String, regionId: String) -> [String: Any]? {
        guard let data = defaults.data(forKey: Key.plan),
              let plan = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let d = plan[day] as? [String: Any] else { return nil }
        if let g = d["gym"] as? String, !g.isEmpty, g != regionId { return nil }
        return d
    }

    private func regionName(_ id: String) -> String {
        if let data = defaults.data(forKey: Key.regions),
           let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
           let row = rows.first(where: { ($0["id"] as? String) == id }),
           let n = row["name"] as? String, !n.isEmpty { return n }
        return id == "fc.gym.private" ? "your private gym" : "the gym"
    }

    /// Returns the waiting arrival and forgets it.
    func takePending() -> [String: Any]? {
        guard let data = defaults.data(forKey: Key.pending) else { return nil }
        defaults.removeObject(forKey: Key.pending)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: helpers

    static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    /// Local calendar day, the same YYYY-MM-DD the web app keys its week by.
    static func dayKey(_ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}

// MARK: - Bridge

@objc(GeoPlugin)
public class GeoPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "GeoPlugin"
    public let jsName = "Geo"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "status",            returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestPermission", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pickLocation",      returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "monitor",           returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "takePending",       returnType: CAPPluginReturnPromise)
    ]

    override public func load() {
        GeoHub.shared.start()
        GeoHub.shared.onArrival = { [weak self] a in
            self?.notifyListeners("arrival", data: a)
        }
    }

    @objc func status(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let h = GeoHub.shared
            h.start()
            call.resolve([
                "available": h.available,
                "auth": h.authString,
                "precise": h.precise,
                "monitoring": h.monitoringIds
            ])
        }
    }

    @objc func requestPermission(_ call: CAPPluginCall) {
        let always = call.getBool("always") ?? true
        GeoHub.shared.requestPermission(always: always) { auth in
            call.resolve(["auth": auth])
        }
    }

    @objc func monitor(_ call: CAPPluginCall) {
        let regions = (call.getArray("regions", JSObject.self) ?? []).map { r -> [String: Any] in
            var o: [String: Any] = [:]
            for (k, v) in r { o[k] = v }
            return o
        }
        let lines = call.getArray("lines", String.self)
        let plan: [String: Any]? = call.getObject("plan").map { p in
            var o: [String: Any] = [:]
            for (k, v) in p { o[k] = v }
            return o
        }
        DispatchQueue.main.async {
            let ids = GeoHub.shared.monitor(regions: regions, lines: lines, plan: plan)
            call.resolve(["monitoring": ids])
        }
    }

    @objc func takePending(_ call: CAPPluginCall) {
        call.resolve(["pending": GeoHub.shared.takePending() ?? NSNull()])
    }

    @objc func pickLocation(_ call: CAPPluginCall) {
        let lat = GeoHub.num(call.options["lat"])
        let lon = GeoHub.num(call.options["lon"])
        let radius = GeoHub.num(call.options["radius"]) ?? 150
        let name = call.getString("name") ?? ""
        DispatchQueue.main.async {
            guard let vc = self.bridge?.viewController else { call.reject("No view controller"); return }
            GeoHub.shared.start()
            var start: CLLocationCoordinate2D? = nil
            if let a = lat, let o = lon {
                let c = CLLocationCoordinate2D(latitude: a, longitude: o)
                if CLLocationCoordinate2DIsValid(c) && !(a == 0 && o == 0) { start = c }
            }
            let picker = GeoPickerController(start: start, radius: radius, name: name) { result in
                call.resolve(result)
            }
            let nav = UINavigationController(rootViewController: picker)
            nav.overrideUserInterfaceStyle = .dark
            nav.modalPresentationStyle = .pageSheet
            /* Panning the map must not pull the sheet down and lose the pin. */
            nav.isModalInPresentation = true
            vc.present(nav, animated: true)
        }
    }
}

// MARK: - Map picker

/// Search, tap or long-press to drop the pin, drag it to fine-tune, set how big
/// the fence is. Dark to sit on top of the app without a flash of white.
final class GeoPickerController: UIViewController, MKMapViewDelegate, UISearchResultsUpdating,
                                 UISearchBarDelegate, MKLocalSearchCompleterDelegate,
                                 UITableViewDataSource, UITableViewDelegate {
    private static let accent = UIColor(red: 0xE8/255, green: 0x50/255, blue: 0x3F/255, alpha: 1)
    private static let bg = UIColor(red: 0x17/255, green: 0x16/255, blue: 0x1A/255, alpha: 1)

    private let map = MKMapView()
    private let pin = MKPointAnnotation()
    private var circle: MKCircle?
    private let slider = UISlider()
    private let radiusLabel = UILabel()
    private let placeLabel = UILabel()
    private let hint = UILabel()
    private let results = UITableViewController(style: .plain)
    private var search: UISearchController!
    private let completer = MKLocalSearchCompleter()
    private var completions: [MKLocalSearchCompletion] = []
    private let geocoder = CLGeocoder()

    private var coord: CLLocationCoordinate2D?
    private var radius: Double
    private var name: String
    private var address = ""
    private var nameFromSearch = false
    private var dropAtUser = false
    private var finished = false
    private let done: ([String: Any]) -> Void

    init(start: CLLocationCoordinate2D?, radius: Double, name: String, done: @escaping ([String: Any]) -> Void) {
        self.coord = start
        self.radius = min(max(radius, GeoHub.minRadius), GeoHub.maxRadius)
        self.name = name
        self.nameFromSearch = !name.isEmpty
        self.done = done
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = GeoPickerController.bg
        title = "Pin your gym"

        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        let save = UIBarButtonItem(title: "Save", style: .done, target: self, action: #selector(saveTapped))
        navigationItem.rightBarButtonItem = save
        navigationController?.navigationBar.tintColor = GeoPickerController.accent
        let ap = UINavigationBarAppearance()
        ap.configureWithDefaultBackground()
        ap.backgroundColor = GeoPickerController.bg.withAlphaComponent(0.92)
        navigationItem.standardAppearance = ap
        navigationItem.scrollEdgeAppearance = ap

        // Search
        results.tableView.dataSource = self
        results.tableView.delegate = self
        results.tableView.backgroundColor = GeoPickerController.bg
        results.tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        search = UISearchController(searchResultsController: results)
        search.searchResultsUpdater = self
        search.searchBar.delegate = self
        search.searchBar.placeholder = "Search a gym or address"
        search.obscuresBackgroundDuringPresentation = true
        search.searchBar.tintColor = GeoPickerController.accent
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address]

        // Map
        map.translatesAutoresizingMaskIntoConstraints = false
        map.delegate = self
        map.pointOfInterestFilter = .includingAll
        map.tintColor = GeoPickerController.accent
        view.addSubview(map)
        map.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        lp.minimumPressDuration = 0.35
        map.addGestureRecognizer(lp)

        // Bottom panel
        let panel = UIView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.backgroundColor = GeoPickerController.bg.withAlphaComponent(0.94)
        panel.layer.cornerRadius = 18
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.addSubview(panel)

        placeLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        placeLabel.textColor = .white
        placeLabel.numberOfLines = 2
        hint.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        hint.textColor = UIColor.white.withAlphaComponent(0.55)
        hint.numberOfLines = 2
        radiusLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        radiusLabel.textColor = UIColor.white.withAlphaComponent(0.8)
        slider.minimumValue = Float(GeoHub.minRadius)
        slider.maximumValue = Float(GeoHub.maxRadius)
        slider.value = Float(radius)
        slider.minimumTrackTintColor = GeoPickerController.accent
        slider.addTarget(self, action: #selector(radiusChanged), for: .valueChanged)

        let me = UIButton(type: .system)
        me.setImage(UIImage(systemName: "location.fill"), for: .normal)
        me.tintColor = .white
        me.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        me.layer.cornerRadius = 20
        me.accessibilityLabel = "Use my location"
        me.addTarget(self, action: #selector(useMyLocation), for: .touchUpInside)

        let radiusRow = UIStackView(arrangedSubviews: [radiusLabel, slider])
        radiusRow.axis = .horizontal
        radiusRow.spacing = 12
        radiusRow.alignment = .center
        radiusLabel.setContentHuggingPriority(.required, for: .horizontal)
        radiusLabel.widthAnchor.constraint(equalToConstant: 64).isActive = true

        let textCol = UIStackView(arrangedSubviews: [placeLabel, hint])
        textCol.axis = .vertical
        textCol.spacing = 3
        let topRow = UIStackView(arrangedSubviews: [textCol, me])
        topRow.axis = .horizontal
        topRow.spacing = 12
        topRow.alignment = .center
        me.widthAnchor.constraint(equalToConstant: 40).isActive = true
        me.heightAnchor.constraint(equalToConstant: 40).isActive = true

        let stack = UIStackView(arrangedSubviews: [topRow, radiusRow])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)

        NSLayoutConstraint.activate([
            map.topAnchor.constraint(equalTo: view.topAnchor),
            map.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            map.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            map.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])

        pin.title = name.isEmpty ? nil : name
        if let c = coord {
            place(c, recenter: true, lookUp: name.isEmpty)
        } else {
            let auth = GeoHub.shared.manager?.authorizationStatus
            if auth == .authorizedWhenInUse || auth == .authorizedAlways {
                map.showsUserLocation = true
                map.setUserTrackingMode(.follow, animated: false)
            }
        }
        refreshLabels()
    }

    // MARK: pin + circle

    private func place(_ c: CLLocationCoordinate2D, recenter: Bool, lookUp: Bool) {
        coord = c
        pin.coordinate = c
        if map.annotations.contains(where: { $0 === pin }) == false { map.addAnnotation(pin) }
        drawCircle()
        if recenter {
            let span = max(radius * 7, 900)
            map.setRegion(MKCoordinateRegion(center: c, latitudinalMeters: span, longitudinalMeters: span), animated: true)
        }
        if lookUp { reverseGeocode(c) }
        refreshLabels()
    }

    private func drawCircle() {
        if let old = circle { map.removeOverlay(old) }
        guard let c = coord else { return }
        let n = MKCircle(center: c, radius: radius)
        circle = n
        map.addOverlay(n)
    }

    private func reverseGeocode(_ c: CLLocationCoordinate2D) {
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)) { [weak self] marks, _ in
            guard let self = self, let p = marks?.first else { return }
            self.address = GeoPickerController.addressLine(p)
            if !self.nameFromSearch {
                self.name = p.areasOfInterest?.first ?? p.name ?? self.address
            }
            self.pin.title = self.name.isEmpty ? nil : self.name
            self.refreshLabels()
        }
    }

    private static func addressLine(_ p: CLPlacemark) -> String {
        var parts: [String] = []
        let street = [p.subThoroughfare, p.thoroughfare].compactMap { $0 }.joined(separator: " ")
        if !street.isEmpty { parts.append(street) }
        if let l = p.locality { parts.append(l) }
        if let a = p.administrativeArea { parts.append(a) }
        return parts.joined(separator: ", ")
    }

    private func refreshLabels() {
        radiusLabel.text = "\(Int(radius.rounded())) m"
        if coord == nil {
            placeLabel.text = "No pin yet"
            hint.text = "SEARCH, OR TAP THE MAP WHERE THE GYM IS"
        } else {
            placeLabel.text = name.isEmpty ? "Dropped pin" : name
            hint.text = address.isEmpty ? "DRAG THE PIN TO FINE-TUNE" : address.uppercased()
        }
        navigationItem.rightBarButtonItem?.isEnabled = coord != nil
    }

    // MARK: gestures + controls

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        let pt = g.location(in: map)
        /* A tap on the pin itself is the start of a drag, not a new spot. */
        if let v = map.view(for: pin), v.frame.insetBy(dx: -8, dy: -8).contains(pt) { return }
        nameFromSearch = false
        place(map.convert(pt, toCoordinateFrom: map), recenter: false, lookUp: true)
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let pt = g.location(in: map)
        /* A long press on the pin is the pin's own drag; leave it to MapKit. */
        if let v = map.view(for: pin), v.frame.insetBy(dx: -8, dy: -8).contains(pt) { return }
        nameFromSearch = false
        place(map.convert(pt, toCoordinateFrom: map), recenter: false, lookUp: true)
    }

    @objc private func radiusChanged() {
        /* Snap to 5 m so the label doesn't flicker through every metre. */
        radius = (Double(slider.value) / 5).rounded() * 5
        drawCircle()
        refreshLabels()
    }

    @objc private func useMyLocation() {
        let auth = GeoHub.shared.manager?.authorizationStatus
        if auth == .denied || auth == .restricted {
            hint.text = "LOCATION IS OFF FOR FATCAMP IN SETTINGS"
            return
        }
        if let loc = map.userLocation.location, map.showsUserLocation {
            nameFromSearch = false
            place(loc.coordinate, recenter: true, lookUp: true)
            return
        }
        dropAtUser = true
        if auth == .notDetermined {
            GeoHub.shared.requestPermission(always: false) { [weak self] a in
                guard let self = self else { return }
                if a == "whenInUse" || a == "always" { self.map.showsUserLocation = true }
                else { self.dropAtUser = false; self.refreshLabels() }
            }
        } else {
            map.showsUserLocation = true
        }
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        guard dropAtUser, let loc = userLocation.location else { return }
        dropAtUser = false
        nameFromSearch = false
        place(loc.coordinate, recenter: true, lookUp: true)
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        guard annotation === pin else { return nil }
        let v = (mapView.dequeueReusableAnnotationView(withIdentifier: "pin") as? MKMarkerAnnotationView)
            ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "pin")
        v.annotation = annotation
        v.markerTintColor = GeoPickerController.accent
        v.glyphImage = UIImage(systemName: "dumbbell.fill")
        v.isDraggable = true
        v.canShowCallout = false
        return v
    }

    func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView,
                 didChange newState: MKAnnotationView.DragState, fromOldState oldState: MKAnnotationView.DragState) {
        switch newState {
        case .dragging:
            coord = pin.coordinate
            drawCircle()
        case .ending, .canceling:
            view.dragState = .none
            nameFromSearch = false
            place(pin.coordinate, recenter: false, lookUp: true)
        default: break
        }
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        guard let c = overlay as? MKCircle else { return MKOverlayRenderer(overlay: overlay) }
        let r = MKCircleRenderer(circle: c)
        r.fillColor = GeoPickerController.accent.withAlphaComponent(0.18)
        r.strokeColor = GeoPickerController.accent
        r.lineWidth = 2
        return r
    }

    // MARK: search

    func updateSearchResults(for searchController: UISearchController) {
        let q = searchController.searchBar.text?.trimmingCharacters(in: .whitespaces) ?? ""
        if q.isEmpty {
            completions = []
            results.tableView.reloadData()
            return
        }
        completer.region = map.region
        completer.queryFragment = q
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        completions = completer.results
        results.tableView.reloadData()
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        completions = []
        results.tableView.reloadData()
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        let q = searchBar.text?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !q.isEmpty else { return }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = q
        req.region = map.region
        run(req)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { completions.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
        let c = completions[indexPath.row]
        var cfg = cell.defaultContentConfiguration()
        cfg.text = c.title
        cfg.secondaryText = c.subtitle
        cfg.textProperties.color = .white
        cfg.secondaryTextProperties.color = UIColor.white.withAlphaComponent(0.55)
        cell.contentConfiguration = cfg
        cell.backgroundColor = .clear
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        run(MKLocalSearch.Request(completion: completions[indexPath.row]))
    }

    private func run(_ req: MKLocalSearch.Request) {
        MKLocalSearch(request: req).start { [weak self] resp, _ in
            guard let self = self, let item = resp?.mapItems.first else { return }
            self.search.isActive = false
            self.name = item.name ?? self.name
            self.nameFromSearch = true
            self.address = GeoPickerController.addressLine(item.placemark)
            self.pin.title = self.name
            self.place(item.placemark.coordinate, recenter: true, lookUp: false)
        }
    }

    // MARK: finish

    @objc private func cancel() {
        finish(["cancelled": true])
    }

    @objc private func saveTapped() {
        guard let c = coord else { return }
        /* If the address lookup for the last pin move is still out, give it a
           moment so the saved row has a readable place name. */
        if geocoder.isGeocoding {
            navigationItem.rightBarButtonItem?.isEnabled = false
            var waited = 0.0
            func check() {
                if !self.geocoder.isGeocoding || waited >= 2.5 { self.save(c); return }
                waited += 0.25
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { check() }
            }
            check()
        } else {
            save(c)
        }
    }

    private func save(_ c: CLLocationCoordinate2D) {
        let n = name.isEmpty ? (address.isEmpty ? "Pinned gym" : address) : name
        finish([
            "lat": c.latitude,
            "lon": c.longitude,
            "name": n,
            "radius": Int(radius.rounded()),
            "address": address
        ])
    }

    private func finish(_ result: [String: Any]) {
        guard !finished else { return }
        finished = true
        geocoder.cancelGeocode()
        completer.cancel()
        map.showsUserLocation = false
        let nav = navigationController ?? self
        nav.dismiss(animated: true) { self.done(result) }
    }
}
