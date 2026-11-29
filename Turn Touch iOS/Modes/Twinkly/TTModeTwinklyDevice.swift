//
//  TTModeTwinklyDevice.swift
//  Turn Touch iOS
//
//  Created by Samuel Clay on 11/28/26.
//  Copyright © 2026 Turn Touch. All rights reserved.
//
//  One Twinkly light on the local network, controlled through its local
//  HTTP API (http://<ip>/xled/v1/...). Twinkly authenticates with a local
//  challenge/response login and keeps only one valid token per light, so
//  tokens are never persisted: a 401 triggers a fresh login and one retry.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

let TTTwinklyErrorDomain = "TTTwinkly"

typealias TTTwinklyCompletion = (Error?) -> Void

/// An effect saved on a light. Identifiers are persisted in action options:
/// "movie:<unique_id>" (a movie saved on the light, or "movie-id:<id>" without a unique id),
/// "effect:<index>" (a built-in effect), "playlist" (the saved playlist), or
/// "movie" (the single movie on firmware without a movie list).
struct TTTwinklyEffect: Equatable {
    var id: String
    /// Built-in effects have no name and are labeled when displayed.
    var name: String
    /// The light's own index for a movie.
    var movieId: Int?

    init(id: String, name: String, movieId: Int? = nil) {
        self.id = id
        self.name = name
        self.movieId = movieId
    }

    init?(dictionary: Any) {
        guard let dictionary = dictionary as? [String: Any],
              let id = TTModeTwinklyDevice.stringValue(dictionary["id"]),
              let name = dictionary["name"] as? String else { return nil }
        self.init(id: id, name: name, movieId: (dictionary["movieId"] as? NSNumber)?.intValue)
    }

    var dictionary: [String: Any] {
        var dictionary: [String: Any] = ["id": id, "name": name]
        if let movieId = movieId { dictionary["movieId"] = movieId }
        return dictionary
    }

    /// "movie", "effect" or "playlist".
    static func kind(of effectId: String) -> String {
        if effectId.hasPrefix("effect:") { return "effect" }
        if effectId == "playlist" { return "playlist" }
        return "movie"
    }

    static func builtInIndex(of effectId: String) -> Int {
        return Int(effectId.dropFirst("effect:".count)) ?? 0
    }

    var kind: String { return TTTwinklyEffect.kind(of: id) }

    var displayName: String {
        if kind == "effect" {
            return TTText("Built-in effect {0}", TTTwinklyEffect.builtInIndex(of: id) + 1)
        }
        if id == "playlist" && name.isEmpty {
            return TTText("Playlist")
        }
        return name.isEmpty ? TTText("Saved effect") : name
    }

    /// Movies by name, then the playlist, then built-in effects by index.
    static func sorted(_ effects: [TTTwinklyEffect]) -> [TTTwinklyEffect] {
        let order = ["movie", "playlist", "effect"]
        return effects.sorted { a, b in
            let aOrder = order.firstIndex(of: a.kind) ?? 0
            let bOrder = order.firstIndex(of: b.kind) ?? 0
            if aOrder != bOrder { return aOrder < bOrder }
            if a.kind == "effect" { return builtInIndex(of: a.id) < builtInIndex(of: b.id) }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}

final class TTModeTwinklyDevice: NSObject {

    static let fullBrightness = 100
    static let sleepFloor = 5
    private static let responseOK = 1000
    private static let requestTimeout: TimeInterval = 8

    // Persisted
    var identifier = ""     // MAC address, lowercase
    var ipAddress = ""
    var name = "Twinkly"
    var productCode: String?
    var ledCount = 0
    var lastOnMode: String?
    var effects: [TTTwinklyEffect] = []
    var groupId: String?    // "twinkly:<uid>" for lights synced as a group in the Twinkly app

    // Live state, refreshed from the light
    var ledMode: String?
    var currentEffectName: String?
    var currentEffectId: String?
    var brightness = -1
    var reachable = false {
        didSet { if !reachable { stateKnown = false } }
    }
    var checked = false     // A request has finished since launch
    var stateKnown = false

    private var authToken: String?
    private var pendingLogins: [TTTwinklyCompletion]?
    private var fadeTimer: Timer?
    private var fadeStartBrightness = 0
    /// Bumped by every Sleep and every command that cancels one, so a Sleep whose state
    /// refresh is still in flight doesn't start fading after a newer command.
    private var fadeGeneration = 0
    #if canImport(UIKit)
    private var fadeActivity = UIBackgroundTaskIdentifier.invalid
    #endif
    /// Brightness to put back when a command interrupts Sleep, or -1. Only set between
    /// cancelling a fade and the command that cancelled it, so it is never saved.
    private(set) var restoreBrightness = -1

    override var description: String {
        return "<Twinkly \(name) \(ipAddress) (\(identifier))>"
    }

    var isOn: Bool {
        guard let mode = ledMode, !mode.isEmpty else { return false }
        return mode != "off"
    }

    // MARK: - Persistence

    static func stringValue(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    convenience init?(dictionary: Any) {
        guard let dictionary = dictionary as? [String: Any],
              let identifier = TTModeTwinklyDevice.stringValue(dictionary["id"]),
              let ipAddress = TTModeTwinklyDevice.stringValue(dictionary["ip"]) else { return nil }
        self.init()
        self.identifier = identifier
        self.ipAddress = ipAddress
        name = TTModeTwinklyDevice.stringValue(dictionary["name"]) ?? "Twinkly"
        productCode = TTModeTwinklyDevice.stringValue(dictionary["product"])
        ledCount = (dictionary["leds"] as? NSNumber)?.intValue ?? 0
        lastOnMode = TTModeTwinklyDevice.stringValue(dictionary["lastOnMode"])
        groupId = TTModeTwinklyDevice.stringValue(dictionary["group"])
        effects = (dictionary["effects"] as? [Any] ?? []).compactMap { TTTwinklyEffect(dictionary: $0) }
    }

    convenience init?(gestalt: [String: Any]?, ipAddress: String) {
        guard let gestalt = gestalt, !ipAddress.isEmpty,
              let identifier = TTModeTwinklyDevice.stringValue(gestalt["mac"])?.lowercased() ??
                               TTModeTwinklyDevice.stringValue(gestalt["uuid"]) else { return nil }
        self.init()
        self.identifier = identifier
        self.ipAddress = ipAddress
        name = TTModeTwinklyDevice.stringValue(gestalt["device_name"]) ??
               TTModeTwinklyDevice.stringValue(gestalt["product_name"]) ?? "Twinkly"
        productCode = TTModeTwinklyDevice.stringValue(gestalt["product_code"])
        ledCount = (gestalt["number_of_led"] as? NSNumber)?.intValue ?? 0
    }

    var dictionary: [String: Any] {
        var dictionary: [String: Any] = [
            "id": identifier,
            "ip": ipAddress,
            "name": name,
            "leds": ledCount,
            "effects": effects.map { $0.dictionary },
        ]
        if let productCode = productCode { dictionary["product"] = productCode }
        if let lastOnMode = lastOnMode { dictionary["lastOnMode"] = lastOnMode }
        if let groupId = groupId { dictionary["group"] = groupId }
        return dictionary
    }

    /// "Twinkly Haight Left" reads as "Haight Left" inside a group name.
    var shortName: String {
        if name.lowercased().hasPrefix("twinkly ") && name.count > 8 { return String(name.dropFirst(8)) }
        return name
    }

    // MARK: - HTTP

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // A light can take a few seconds to answer the first request after it has been idle.
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = 12
        // One connection per light keeps its commands in order, e.g. a fade step can't
        // land after the brightness that an interrupted fade restores.
        config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func makeError(_ code: Int, _ message: String) -> NSError {
        return NSError(domain: TTTwinklyErrorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// A network failure, as opposed to an answer from the light.
    static func isNetworkError(_ error: Error?) -> Bool {
        return (error as NSError?)?.domain == NSURLErrorDomain
    }

    private static func url(_ ipAddress: String, _ path: String) -> URL? {
        return URL(string: "http://\(ipAddress)/xled/v1/\(path)")
    }

    /// Performs one request. A JSON "code" other than 1000 is reported as an error.
    /// The completion runs on the main queue.
    private static func perform(_ url: URL?, method: String, body: [String: Any]?, token: String?,
                                timeout: TimeInterval,
                                completion: @escaping ([String: Any]?, Int, Error?) -> Void) {
        guard let url = url else {
            DispatchQueue.main.async { completion(nil, 0, makeError(-1, "Invalid address")) }
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout > 0 ? timeout : requestTimeout
        if let body = body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token = token {
            request.setValue(token, forHTTPHeaderField: "X-Auth-Token")
        }

        session.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var json: [String: Any]?
            if let data = data, !data.isEmpty {
                json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
            var result = error
            if result == nil && !(200..<300).contains(status) {
                result = makeError(status, "HTTP \(status)")
            }
            if result == nil, let code = (json?["code"] as? NSNumber)?.intValue, code != responseOK {
                result = makeError(code, "Twinkly code \(code)")
            }
            DispatchQueue.main.async {
                completion(json, status, result)
            }
        }.resume()
    }

    /// Unauthenticated device information, used for discovery.
    static func fetchGestalt(at ipAddress: String, timeout: TimeInterval,
                             completion: @escaping ([String: Any]?, Error?) -> Void) {
        perform(url(ipAddress, "gestalt"), method: "GET", body: nil, token: nil, timeout: timeout) { json, _, error in
            var error = error
            // Only answer for a Twinkly: its gestalt carries a hardware id and LED count.
            if error == nil && (json?["hw_id"] == nil || json?["number_of_led"] == nil) {
                error = makeError(-2, "Not a Twinkly")
            }
            completion(error == nil ? json : nil, error)
        }
    }

    private func login(_ completion: @escaping TTTwinklyCompletion) {
        // Logging in invalidates the previous token, so requests waiting on a login share it.
        if pendingLogins != nil {
            pendingLogins?.append(completion)
            return
        }
        pendingLogins = [completion]

        let finish: (Error?) -> Void = { error in
            let waiting = self.pendingLogins ?? []
            self.pendingLogins = nil
            waiting.forEach { $0(error) }
        }

        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let address = ipAddress
        TTModeTwinklyDevice.perform(TTModeTwinklyDevice.url(address, "login"), method: "POST",
                                    body: ["challenge": challenge], token: nil, timeout: 0) { json, _, error in
            guard error == nil, let token = TTModeTwinklyDevice.stringValue(json?["authentication_token"]) else {
                finish(error ?? TTModeTwinklyDevice.makeError(-3, "Login failed"))
                return
            }
            var body: [String: Any] = [:]
            if let response = TTModeTwinklyDevice.stringValue(json?["challenge-response"]) {
                body["challenge-response"] = response
            }
            TTModeTwinklyDevice.perform(TTModeTwinklyDevice.url(address, "verify"), method: "POST",
                                        body: body, token: token, timeout: 0) { _, _, verifyError in
                if verifyError == nil { self.authToken = token }
                finish(verifyError)
            }
        }
    }

    func request(_ path: String, method: String = "GET", body: [String: Any]? = nil, retry: Bool = true,
                 completion: (([String: Any]?, Error?) -> Void)? = nil) {
        let send = {
            let token = self.authToken
            TTModeTwinklyDevice.perform(TTModeTwinklyDevice.url(self.ipAddress, path), method: method,
                                        body: body, token: token, timeout: 0) { json, status, error in
                if status == 401 && retry {
                    // Another app logged in, which invalidates our token. Log in again once.
                    if token != nil && self.authToken == token { self.authToken = nil }
                    self.request(path, method: method, body: body, retry: false, completion: completion)
                    return
                }
                self.noteResult(error)
                completion?(json, error)
            }
        }

        if authToken != nil {
            send()
            return
        }
        login { error in
            if let error = error {
                self.noteResult(error)
                completion?(nil, error)
                return
            }
            send()
        }
    }

    private func noteResult(_ error: Error?) {
        let isReachable = error == nil || !TTModeTwinklyDevice.isNetworkError(error)
        if isReachable != reachable || !checked {
            checked = true
            reachable = isReachable
            TTModeTwinkly.deviceDidChange(self)
        }
        if !isReachable {
            TTModeTwinkly.deviceBecameUnreachable(self)
        }
    }

    // MARK: - State

    func refreshState(_ completion: TTTwinklyCompletion? = nil) {
        request("led/mode") { json, error in
            if let error = error {
                self.stateKnown = false
                TTModeTwinkly.deviceDidChange(self)
                completion?(error)
                return
            }
            self.ledMode = TTModeTwinklyDevice.stringValue(json?["mode"])
            self.currentEffectName = self.effectName(forModeResponse: json ?? [:])
            self.currentEffectId = self.effectId(forModeResponse: json ?? [:])

            self.request("led/out/brightness") { brightnessJson, brightnessError in
                if brightnessError == nil {
                    // "disabled" means no dimming filter, so the light runs at full brightness.
                    let dimmed = brightnessJson?["mode"] as? String != "disabled"
                    self.brightness = dimmed ? (brightnessJson?["value"] as? NSNumber)?.intValue ?? 0 :
                                               TTModeTwinklyDevice.fullBrightness
                }
                self.stateKnown = brightnessError == nil

                if self.ledMode == "effect" {
                    self.request("led/effects/current") { effectJson, effectError in
                        let index = (effectJson?["preset_id"] ?? effectJson?["effect_id"]) as? NSNumber
                        if effectError == nil, let index = index {
                            self.currentEffectId = "effect:\(index.intValue)"
                            self.currentEffectName = TTTwinklyEffect(id: "effect:\(index.intValue)", name: "").displayName
                        }
                        TTModeTwinkly.deviceDidChange(self)
                        completion?(brightnessError)
                    }
                    return
                }
                TTModeTwinkly.deviceDidChange(self)
                completion?(brightnessError)
            }
        }
    }

    private func effectName(forModeResponse json: [String: Any]) -> String? {
        switch json["mode"] as? String {
        case "movie":
            if let uniqueId = TTModeTwinklyDevice.stringValue(json["unique_id"]),
               let effect = effects.first(where: { $0.id == "movie:\(uniqueId)" }) {
                return effect.name
            }
            return TTModeTwinklyDevice.stringValue(json["name"])
        case "playlist":
            return TTModeTwinklyDevice.stringValue(json["name"]) ?? TTText("Playlist")
        case "color":
            return TTText("Solid color")
        case "effect":
            return TTText("Built-in effect")
        default:
            return nil
        }
    }

    /// The effect id the light is playing, matching the picker's ids. Built-in effects
    /// are read from led/effects/current.
    private func effectId(forModeResponse json: [String: Any]) -> String? {
        switch json["mode"] as? String {
        case "movie":
            if let uniqueId = TTModeTwinklyDevice.stringValue(json["unique_id"]) { return "movie:\(uniqueId)" }
            if let movieId = json["id"] as? NSNumber { return "movie-id:\(movieId.intValue)" }
            return "movie"
        case "playlist":
            return "playlist"
        default:
            return nil
        }
    }

    /// Twinkly sync group membership, then effects.
    func fetchDetails(_ completion: TTTwinklyCompletion? = nil) {
        request("summary") { json, error in
            if TTModeTwinklyDevice.isNetworkError(error) {
                completion?(error)
                return
            }
            if error == nil {
                // Lights synced in the Twinkly app share a group uid; one leads, the rest follow.
                let group = json?["group"] as? [String: Any]
                let uid = TTModeTwinklyDevice.stringValue(group?["uid"])
                let grouped = ["master", "slave"].contains(group?["mode"] as? String ?? "") && uid != nil
                let groupId = grouped ? "twinkly:\(uid!)" : nil
                if groupId != self.groupId {
                    self.groupId = groupId
                    TTModeTwinkly.storeDevices()
                    TTModeTwinkly.deviceDidChange(self)
                }
            }
            self.fetchEffects(completion)
        }
    }

    func fetchEffects(_ completion: TTTwinklyCompletion? = nil) {
        var found: [TTTwinklyEffect] = []

        request("movies") { json, error in
            // Firmware before 2.5.6 has no movie list (404). Any other failure keeps the saved effects.
            let noMovieList = (error as NSError?)?.domain == TTTwinklyErrorDomain && (error as NSError?)?.code == 404
            if error != nil && !noMovieList {
                completion?(error)
                return
            }
            if error == nil, let movies = json?["movies"] as? [Any] {
                for case let movie as [String: Any] in movies {
                    guard let movieId = (movie["id"] as? NSNumber)?.intValue else { continue }
                    let uniqueId = TTModeTwinklyDevice.stringValue(movie["unique_id"])
                    let name = TTModeTwinklyDevice.stringValue(movie["name"]) ?? TTText("Saved effect {0}", movieId + 1)
                    found.append(TTTwinklyEffect(id: uniqueId.map { "movie:\($0)" } ?? "movie-id:\(movieId)",
                                                 name: name, movieId: movieId))
                }
            } else if noMovieList {
                // That firmware plays its single saved movie in movie mode.
                found.append(TTTwinklyEffect(id: "movie", name: TTText("Saved effect")))
            }

            self.request("playlist") { playlistJson, playlistError in
                if TTModeTwinklyDevice.isNetworkError(playlistError) {
                    completion?(playlistError)
                    return
                }
                if playlistError == nil, let entries = playlistJson?["entries"] as? [Any], !entries.isEmpty {
                    found.append(TTTwinklyEffect(id: "playlist",
                                                 name: TTModeTwinklyDevice.stringValue(playlistJson?["name"]) ?? ""))
                }

                self.request("led/effects") { effectsJson, effectsError in
                    if TTModeTwinklyDevice.isNetworkError(effectsError) {
                        completion?(effectsError)
                        return
                    }
                    let count = effectsError == nil ? (effectsJson?["effects_number"] as? NSNumber)?.intValue ?? 0 : 0
                    for index in 0..<max(0, count) {
                        found.append(TTTwinklyEffect(id: "effect:\(index)", name: ""))
                    }
                    self.effects = TTTwinklyEffect.sorted(found)
                    TTModeTwinkly.storeDevices()
                    TTModeTwinkly.deviceDidChange(self)
                    completion?(nil)
                }
            }
        }
    }

    // MARK: - Commands

    private func postMode(_ mode: String, completion: TTTwinklyCompletion? = nil) {
        request("led/mode", method: "POST", body: ["mode": mode]) { _, error in
            if error == nil {
                self.ledMode = mode
                TTModeTwinkly.deviceDidChange(self)
            }
            completion?(error)
        }
    }

    private func postBrightness(_ value: Int, completion: TTTwinklyCompletion? = nil) {
        let clamped = max(0, min(TTModeTwinklyDevice.fullBrightness, value))
        request("led/out/brightness", method: "POST",
                body: ["mode": "enabled", "type": "A", "value": clamped]) { _, error in
            if error == nil { self.brightness = clamped }
            completion?(error)
        }
    }

    private func rememberOnMode() {
        // Realtime mode belongs to whichever app is streaming frames, so it is not restored.
        guard let mode = ledMode, ["movie", "effect", "playlist", "color", "demo"].contains(mode),
              mode != lastOnMode else { return }
        lastOnMode = mode
        TTModeTwinkly.storeDevices()
    }

    // Twinkly turns a light on whenever its brightness (or effect) is written, so
    // nothing is written to a light that is off unless it is being turned on.
    // A brightness left behind by Sleep is therefore restored as the light turns on.
    private func takeBrightnessToRestore() -> Int {
        var restore = restoreBrightness
        setPendingBrightness(-1)
        if restore < 0 && stateKnown && brightness == 0 {
            restore = TTModeTwinklyDevice.fullBrightness
        }
        return restore
    }

    private func setPendingBrightness(_ value: Int) {
        restoreBrightness = value
    }

    /// Turns off the brightness filter, so the light next comes on at full brightness from
    /// any app. Unlike writing a brightness value, this does not turn an off light on.
    private func postFullBrightness(_ completion: TTTwinklyCompletion?) {
        request("led/out/brightness", method: "POST", body: ["mode": "disabled"]) { _, error in
            if error == nil { self.brightness = TTModeTwinklyDevice.fullBrightness }
            completion?(error)
        }
    }

    /// After Sleep the light comes back at full brightness, however it is next turned on.
    private func turnOffForSleep(_ completion: TTTwinklyCompletion?) {
        rememberOnMode()
        postMode("off") { error in
            if let error = error {
                completion?(error)
                return
            }
            self.postFullBrightness(completion)
        }
    }

    private func restoreBrightnessIfNeeded(_ value: Int, then next: @escaping TTTwinklyCompletion) {
        if value < 0 {
            next(nil)
            return
        }
        postBrightness(value, completion: next)
    }

    private func postOnMode(_ completion: TTTwinklyCompletion?) {
        let mode = lastOnMode ?? "movie"
        postMode(mode) { error in
            if error != nil && !TTModeTwinklyDevice.isNetworkError(error) && mode != "effect" {
                // Movie and playlist modes fail when nothing is saved on the light,
                // but built-in effects are always available.
                self.postMode("effect", completion: completion)
                return
            }
            completion?(error)
        }
    }

    func turnOn(_ completion: TTTwinklyCompletion? = nil) {
        cancelFade()
        let restore = takeBrightnessToRestore()
        restoreBrightnessIfNeeded(restore) { _ in
            self.postOnMode(completion)
        }
    }

    func turnOff(_ completion: TTTwinklyCompletion? = nil) {
        cancelFade()
        if restoreBrightness >= 0 {
            // Turning off during Sleep finishes it.
            setPendingBrightness(-1)
            turnOffForSleep(completion)
            return
        }
        rememberOnMode()
        postMode("off", completion: completion)
    }

    func adjustBrightness(by delta: Int, completion: TTTwinklyCompletion? = nil) {
        cancelFade()

        refreshState { error in
            if let error = error {
                completion?(error)
                return
            }
            let current = max(0, self.brightness)
            let target = max(0, min(TTModeTwinklyDevice.fullBrightness, current + delta))
            let on = self.isOn
            self.setPendingBrightness(-1)

            if !on && delta < 0 {
                // Writing a brightness would turn the light on.
                completion?(nil)
            } else if !on {
                // The brightness write turns the light on; then restore its effect.
                self.postBrightness(max(target, TTModeTwinkly.brightnessStep)) { brightnessError in
                    if let brightnessError = brightnessError {
                        completion?(brightnessError)
                        return
                    }
                    self.postOnMode(completion)
                }
            } else if target == 0 {
                // Dimming past the lowest step turns the light off at that step,
                // so it comes back visible.
                self.turnOff(completion)
            } else {
                self.postBrightness(target, completion: completion)
            }
        }
    }

    private func findMovieId(for effect: TTTwinklyEffect, refetching: Bool,
                             completion: @escaping (Int?, Error?) -> Void) {
        if let movieId = effects.first(where: { $0.id == effect.id && $0.movieId != nil })?.movieId {
            completion(movieId, nil)
            return
        }
        // The light may have been given the same effect under a different id.
        if !effect.name.isEmpty,
           let movieId = effects.first(where: { $0.name == effect.name && $0.movieId != nil })?.movieId {
            completion(movieId, nil)
            return
        }
        if !refetching {
            completion(nil, TTModeTwinklyDevice.makeError(-4, "Effect is not saved on this light"))
            return
        }
        fetchEffects { error in
            if let error = error {
                completion(nil, error)
                return
            }
            self.findMovieId(for: effect, refetching: false, completion: completion)
        }
    }

    /// Confirms this light has the effect before anything is written, because any
    /// write turns an off light on. Movies resolve to the light's own movie id.
    private func resolve(_ effect: TTTwinklyEffect, refetching: Bool,
                         completion: @escaping (Int?, Error?) -> Void) {
        if effect.id == "movie" {
            completion(nil, nil)
            return
        }
        if effect.kind == "movie" {
            findMovieId(for: effect, refetching: refetching, completion: completion)
            return
        }
        if effects.isEmpty || effects.contains(where: { $0.id == effect.id }) {
            completion(nil, nil)
            return
        }
        if !refetching {
            completion(nil, TTModeTwinklyDevice.makeError(-4, "Effect is not available on this light"))
            return
        }
        fetchEffects { error in
            if let error = error {
                completion(nil, error)
                return
            }
            self.resolve(effect, refetching: false, completion: completion)
        }
    }

    func play(_ effect: TTTwinklyEffect, completion: TTTwinklyCompletion? = nil) {
        let finish: TTTwinklyCompletion = { error in
            if error == nil {
                self.currentEffectName = effect.displayName
                self.currentEffectId = effect.id
                self.rememberOnMode()
                TTModeTwinkly.deviceDidChange(self)
            }
            completion?(error)
        }

        resolve(effect, refetching: true) { movieId, resolveError in
            if let resolveError = resolveError {
                // A light without the effect gets no writes and keeps any pending brightness.
                finish(resolveError)
                return
            }
            self.cancelFade()
            let restore = self.takeBrightnessToRestore()
            self.restoreBrightnessIfNeeded(restore) { _ in
                switch effect.kind {
                case "playlist":
                    self.postMode("playlist", completion: finish)
                case "effect":
                    let index = TTTwinklyEffect.builtInIndex(of: effect.id)
                    self.request("led/effects/current", method: "POST", body: ["effect_id": index]) { _, error in
                        if let error = error {
                            finish(error)
                            return
                        }
                        self.postMode("effect", completion: finish)
                    }
                default:
                    guard let movieId = movieId else {
                        self.postMode("movie", completion: finish)
                        return
                    }
                    self.request("movies/current", method: "POST", body: ["id": movieId]) { _, movieError in
                        if let movieError = movieError {
                            finish(movieError)
                            return
                        }
                        self.postMode("movie", completion: finish)
                    }
                }
            }
        }
    }

    // MARK: - Sleep

    func fadeOut(over seconds: Int, completion fadeCompletion: TTTwinklyCompletion? = nil) {
        // Sleeping again mid-fade keeps the brightness from before the first Sleep.
        let original = fadeTimer != nil ? fadeStartBrightness : -1
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeGeneration += 1
        let generation = fadeGeneration
        beginFadeActivity()
        let completion: TTTwinklyCompletion = { error in
            if generation == self.fadeGeneration { self.endFadeActivity() }
            fadeCompletion?(error)
        }

        refreshState { error in
            if generation != self.fadeGeneration {
                // Another command (or another Sleep) came first.
                fadeCompletion?(nil)
                return
            }
            if let error = error {
                completion(error)
                return
            }
            if !self.isOn {
                completion(nil)
                return
            }
            let start = self.brightness > 0 ? self.brightness : TTModeTwinklyDevice.fullBrightness
            let restoreTarget = original >= 0 ? original : start
            if seconds <= 0 || start <= TTModeTwinklyDevice.sleepFloor {
                self.turnOffForSleep(completion)
                return
            }

            // Twinkly has no transition time, so step the brightness down ourselves,
            // to a floor that stays visible if the light is next turned on elsewhere.
            let range = start - TTModeTwinklyDevice.sleepFloor
            let interval = max(0.25, Double(seconds) / Double(range))
            let steps = max(1, Int((Double(seconds) / interval).rounded()))
            var step = 0
            self.fadeStartBrightness = restoreTarget
            self.fadeTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak light = self] timer in
                guard let device = light else {
                    timer.invalidate()
                    return
                }
                step += 1
                if step >= steps {
                    timer.invalidate()
                    device.fadeTimer = nil
                    device.turnOffForSleep(completion)
                    return
                }
                let value = Int((Double(start) - Double(range) * (Double(step) / Double(steps))).rounded())
                device.postBrightness(max(TTModeTwinklyDevice.sleepFloor, value))
            }
        }
    }

    func cancelFade() {
        fadeGeneration += 1
        endFadeActivity()
        guard let timer = fadeTimer else { return }
        timer.invalidate()
        fadeTimer = nil
        setPendingBrightness(fadeStartBrightness)
    }

    /// A remote press wakes the app in the background only briefly; ask iOS for time to
    /// finish the fade (about 30 seconds at most).
    private func beginFadeActivity() {
        #if canImport(UIKit)
        endFadeActivity()
        fadeActivity = UIApplication.shared.beginBackgroundTask(withName: "Twinkly sleep") { [weak self] in
            self?.endFadeActivity()
        }
        #endif
    }

    private func endFadeActivity() {
        #if canImport(UIKit)
        guard fadeActivity != .invalid else { return }
        UIApplication.shared.endBackgroundTask(fadeActivity)
        fadeActivity = .invalid
        #endif
    }
}
