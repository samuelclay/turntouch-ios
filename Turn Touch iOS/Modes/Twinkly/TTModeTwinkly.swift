//
//  TTModeTwinkly.swift
//  Turn Touch iOS
//
//  Created by Samuel Clay on 11/28/26.
//  Copyright © 2026 Turn Touch. All rights reserved.
//
//  Twinkly smart lights. Every Twinkly found on the local network is saved;
//  each action controls all of them unless its options pick specific lights.
//

import Foundation

enum TTTwinklyState: Int {
    case notConnected
    case searching
    case connected
}

/// Lights that act together. Lights synced in the Twinkly app form "twinkly:<uid>" groups,
/// which can be renamed here; groups made in Turn Touch are "group:<uuid>".
struct TTTwinklyGroup: Equatable {
    var id: String
    var name: String
    var lights: [String]

    var isCustom: Bool { return id.hasPrefix("group:") }
    static func isGroupId(_ id: String) -> Bool { return id.hasPrefix("twinkly:") || id.hasPrefix("group:") }
}

/// The result of ticking or unticking a light or group in an action's checklist.
enum TTTwinklySelectionChange: Equatable {
    case rejected           // It would leave the action with no light.
    case everyLight         // Saved as no selection, so lights found later are included.
    case items([String])
}

@objcMembers
class TTModeTwinkly: TTMode {

    /// Posted on the main queue when the list of lights, a light's state, or the search state changes.
    static let didChangeNotification = Notification.Name("TTModeTwinklyDidChangeNotification")

    // Action options. These keys are persisted; keep them in step with the Mac and Android apps.
    static let kSelectedDevices = "twinklyDevices"
    static let kEffect = "twinklyEffect"
    static let kEffectTitle = "twinklyEffectTitle"
    static let kDoubleTapEffect = "doubleTapTwinklyEffect"
    static let kDoubleTapEffectTitle = "doubleTapTwinklyEffectTitle"
    static let kDuration = "twinklyDuration"
    static let kDoubleTapDuration = "twinklyDoubleTapDuration"

    static let brightnessStep = 10

    private static let savedDevicesKey = "TT:twinkly:devices"
    private static let savedGroupsKey = "TT:twinkly:groups"
    private static let groupNamesKey = "TT:twinkly:groupNames"
    private static let rediscoveryInterval: TimeInterval = 60
    private static let refreshInterval: TimeInterval = 10

    private(set) static var devices: [TTModeTwinklyDevice] = loadDevices()
    private(set) static var twinklyState: TTTwinklyState = devices.isEmpty ? .notConnected : .connected
    private(set) static var lastSearchMessage: String?
    private static var lastRediscovery: Date?
    private static var lastRefresh: Date?
    private static var notificationPending = false

    // MARK: - Saved lights

    private static func loadDevices() -> [TTModeTwinklyDevice] {
        let saved = UserDefaults.standard.array(forKey: savedDevicesKey) ?? []
        return saved.compactMap { TTModeTwinklyDevice(dictionary: $0) }
    }

    static func storeDevices() {
        UserDefaults.standard.set(devices.map { $0.dictionary }, forKey: savedDevicesKey)
    }

    static func notifyChanged() {
        // Coalesce bursts of updates (several lights answering at once) into one redraw.
        if notificationPending { return }
        notificationPending = true
        DispatchQueue.main.async {
            notificationPending = false
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }

    static func deviceDidChange(_ device: TTModeTwinklyDevice) {
        notifyChanged()
    }

    static func mergeDevices(_ found: [TTModeTwinklyDevice], addingNew: Bool = true) {
        for device in found {
            if let existing = devices.first(where: { $0.identifier == device.identifier }) {
                if existing.ipAddress != device.ipAddress {
                    print(" ---> Twinkly \(existing.name) moved from \(existing.ipAddress) to \(device.ipAddress)")
                }
                existing.ipAddress = device.ipAddress
                existing.name = device.name
                existing.productCode = device.productCode
                existing.ledCount = device.ledCount
            } else if addingNew {
                print(" ---> Twinkly found \(device)")
                devices.append(device)
            }
        }
        devices.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func searchForDevices() {
        if twinklyState == .searching { return }
        twinklyState = .searching
        lastSearchMessage = nil
        notifyChanged()

        TTModeTwinklyDiscovery.discover(knownAddresses: devices.map { $0.ipAddress }) { found in
            print(" ---> Twinkly search found \(found.count) light(s)")
            lastRediscovery = Date()
            mergeDevices(found)
            storeDevices()
            twinklyState = devices.isEmpty ? .notConnected : .connected
            if found.isEmpty {
                lastSearchMessage = TTText("No Twinkly lights found")
            }
            notifyChanged()
            lastRefresh = nil
            refreshDevices()
        }
    }

    static func refreshDevices() {
        // Batch actions create and activate a mode for every press; don't refresh each time.
        if let lastRefresh = lastRefresh, -lastRefresh.timeIntervalSinceNow < refreshInterval { return }
        lastRefresh = Date()
        for device in devices {
            device.refreshState { error in
                if error == nil { device.fetchDetails() }
            }
        }
    }

    static func deviceBecameUnreachable(_ device: TTModeTwinklyDevice) {
        // The router may have given the light a new address. Look again, but not too often.
        if twinklyState == .searching { return }
        if let lastRediscovery = lastRediscovery, -lastRediscovery.timeIntervalSinceNow < rediscoveryInterval { return }
        lastRediscovery = Date()
        print(" ---> Twinkly \(device) is not responding, looking for it on the network")
        TTModeTwinklyDiscovery.discover(knownAddresses: []) { found in
            // Only follow saved lights to new addresses; adding lights is up to the person searching.
            mergeDevices(found, addingNew: false)
            storeDevices()
            notifyChanged()
        }
    }

    static func forgetDevice(_ device: TTModeTwinklyDevice) {
        device.cancelFade()
        devices.removeAll { $0 === device }
        storeDevices()
        if twinklyState == .connected && devices.isEmpty {
            twinklyState = .notConnected
        }
        notifyChanged()
    }

    /// A selection lists light ids and group ids. A missing selection, or one naming
    /// nothing saved, means every light.
    static func devices(forSelection selection: Any?) -> [TTModeTwinklyDevice] {
        guard let selection = selection as? [String] else { return devices }
        let selected = devices(matching: selection)
        return selected.isEmpty ? devices : selected
    }

    /// The lights a selection names, directly or through its groups, without falling back to every light.
    static func devices(matching selection: [String]) -> [TTModeTwinklyDevice] {
        var identifiers = Set(selection)
        for group in groups() where selection.contains(group.id) {
            identifiers.formUnion(group.lights)
        }
        return devices.filter { identifiers.contains($0.identifier) }
    }

    /// The saved list of light and group ids, or nil when the action controls every light.
    static func savedSelection(_ selection: Any?) -> [String]? {
        guard let selection = selection as? [String], !devices(matching: selection).isEmpty else { return nil }
        return selection
    }

    static func selection(_ saved: Any?, setting item: String, on: Bool) -> TTTwinklySelectionChange {
        let allLights = devices.map { $0.identifier }
        // Choosing a group while every light is selected narrows the action to that group.
        var items = savedSelection(saved) ?? (TTTwinklyGroup.isGroupId(item) ? [] : allLights)
        if on {
            if !items.contains(item) { items.append(item) }
        } else {
            items.removeAll { $0 == item }
        }
        if devices(matching: items).isEmpty { return .rejected }
        return Set(items) == Set(allLights) ? .everyLight : .items(items)
    }

    // MARK: - Groups

    /// Twinkly groups with two or more saved lights, then groups made in Turn Touch.
    static func groups() -> [TTTwinklyGroup] {
        var groups: [TTTwinklyGroup] = []
        let names = UserDefaults.standard.dictionary(forKey: groupNamesKey) ?? [:]

        var groupIds: [String] = []
        for device in devices {
            if let groupId = device.groupId, !groupIds.contains(groupId) { groupIds.append(groupId) }
        }
        for groupId in groupIds {
            let members = devices.filter { $0.groupId == groupId }
            if members.count < 2 { continue }
            let name = TTModeTwinklyDevice.stringValue(names[groupId]) ?? members.map { $0.shortName }.joined(separator: " + ")
            groups.append(TTTwinklyGroup(id: groupId, name: name, lights: members.map { $0.identifier }))
        }

        for case let group as [String: Any] in UserDefaults.standard.array(forKey: savedGroupsKey) ?? [] {
            guard let id = group["id"] as? String else { continue }
            groups.append(TTTwinklyGroup(id: id, name: group["name"] as? String ?? "", lights: group["lights"] as? [String] ?? []))
        }
        return groups
    }

    static func devices(in group: TTTwinklyGroup) -> [TTModeTwinklyDevice] {
        return devices.filter { group.lights.contains($0.identifier) }
    }

    /// Renames a Twinkly group (its lights are managed in the Twinkly app), or creates or
    /// updates a Turn Touch group. A nil groupId makes a new Turn Touch group.
    static func saveGroup(named name: String, lights: [String], groupId: String?) {
        let defaults = UserDefaults.standard
        if let groupId = groupId, groupId.hasPrefix("twinkly:") {
            var names = defaults.dictionary(forKey: groupNamesKey) ?? [:]
            if name.isEmpty {
                names.removeValue(forKey: groupId)
            } else {
                names[groupId] = name
            }
            defaults.set(names, forKey: groupNamesKey)
        } else {
            var saved = defaults.array(forKey: savedGroupsKey) ?? []
            let group: [String: Any] = ["id": groupId ?? "group:\(UUID().uuidString)", "name": name, "lights": lights]
            if let index = saved.firstIndex(where: { ($0 as? [String: Any])?["id"] as? String == group["id"] as? String }) {
                saved[index] = group
            } else {
                saved.append(group)
            }
            defaults.set(saved, forKey: savedGroupsKey)
        }
        notifyChanged()
    }

    /// Deletes a Turn Touch group. Twinkly groups stay until they change in the Twinkly app.
    static func deleteGroup(_ group: TTTwinklyGroup) {
        guard group.isCustom else { return }
        let defaults = UserDefaults.standard
        let saved = (defaults.array(forKey: savedGroupsKey) ?? []).filter { ($0 as? [String: Any])?["id"] as? String != group.id }
        defaults.set(saved, forKey: savedGroupsKey)
        notifyChanged()
    }

    /// The effects of every light, deduplicated, with display names, in picker order.
    static func effects(for lights: [TTModeTwinklyDevice]) -> [TTTwinklyEffect] {
        var effects: [TTTwinklyEffect] = []
        for light in lights {
            for effect in light.effects where !effects.contains(where: { $0.id == effect.id }) {
                effects.append(TTTwinklyEffect(id: effect.id, name: effect.displayName))
            }
        }
        return TTTwinklyEffect.sorted(effects)
    }

    // MARK: - Mode

    override class func title() -> String {
        return TTText("Twinkly")
    }

    override class func subtitle() -> String {
        return TTText("String lights and effects")
    }

    override class func imageName() -> String {
        return "mode_twinkly.png"
    }

    override func activate() {
        if TTModeTwinkly.devices.isEmpty {
            TTModeTwinkly.searchForDevices()
        } else {
            TTModeTwinkly.refreshDevices()
        }
    }

    override func deactivate() {
        // Fades keep running so Sleep still finishes after switching apps.
    }

    // MARK: - Actions

    override class func actions() -> [String] {
        return [
            "TTModeTwinklyToggle",
            "TTModeTwinklyTurnOn",
            "TTModeTwinklyTurnOff",
            "TTModeTwinklyEffect",
            "TTModeTwinklyNextEffect",
            "TTModeTwinklyRaiseBrightness",
            "TTModeTwinklyLowerBrightness",
            "TTModeTwinklySleep",
        ]
    }

    override func shouldUseModeOptionsFor(_ action: String) -> Bool {
        // Search for lights in place of an action's options until one is found.
        return TTModeTwinkly.devices.isEmpty
    }

    // MARK: - Action titles

    func titleTTModeTwinklyToggle() -> String {
        return TTText("Toggle on/off")
    }

    func titleTTModeTwinklyTurnOn() -> String {
        return TTText("Turn on")
    }

    func titleTTModeTwinklyTurnOff() -> String {
        return TTText("Turn off")
    }

    /// The chosen effect's name. Titles for a direction read that direction's options;
    /// otherwise the options of the action being edited or run.
    private func effectTitle(option: String, titleOption: String, direction: NSNumber?) -> String? {
        var effectId: Any?
        var title: Any?
        if let direction = direction.flatMap({ TTModeDirection(rawValue: $0.intValue) }),
           direction != .no_DIRECTION, action?.batchActionKey == nil {
            effectId = actionOptionValue(option, actionName: "TTModeTwinklyEffect", direction: direction)
            title = actionOptionValue(titleOption, actionName: "TTModeTwinklyEffect", direction: direction)
        } else if let action = action, action.actionName == "TTModeTwinklyEffect" {
            effectId = action.optionValue(option)
            title = action.optionValue(titleOption)
        }
        guard let id = TTModeTwinklyDevice.stringValue(effectId) else { return nil }
        return TTTwinklyEffect(id: id, name: title as? String ?? "").displayName
    }

    func titleTTModeTwinklyEffect() -> String {
        return effectTitle(option: TTModeTwinkly.kEffect, titleOption: TTModeTwinkly.kEffectTitle,
                           direction: nil) ?? TTText("Trigger effect")
    }

    func titleTTModeTwinklyEffect(direction: NSNumber) -> String {
        return effectTitle(option: TTModeTwinkly.kEffect, titleOption: TTModeTwinkly.kEffectTitle,
                           direction: direction) ?? TTText("Trigger effect")
    }

    func doubleTitleTTModeTwinklyEffect() -> String {
        return effectTitle(option: TTModeTwinkly.kDoubleTapEffect, titleOption: TTModeTwinkly.kDoubleTapEffectTitle,
                           direction: nil) ?? TTText("Effect 2")
    }

    func doubleTitleTTModeTwinklyEffect(direction: NSNumber) -> String {
        return effectTitle(option: TTModeTwinkly.kDoubleTapEffect, titleOption: TTModeTwinkly.kDoubleTapEffectTitle,
                           direction: direction) ?? TTText("Effect 2")
    }

    func titleTTModeTwinklyNextEffect() -> String {
        return TTText("Next effect")
    }

    func doubleTitleTTModeTwinklyNextEffect() -> String {
        return TTText("Previous effect")
    }

    func titleTTModeTwinklyRaiseBrightness() -> String {
        return TTText("Raise brightness")
    }

    func titleTTModeTwinklyLowerBrightness() -> String {
        return TTText("Lower brightness")
    }

    func titleTTModeTwinklySleep() -> String {
        return TTText("Sleep")
    }

    func doubleTitleTTModeTwinklySleep() -> String {
        return TTText("Sleep fast")
    }

    // MARK: - Action images

    func imageTTModeTwinklyToggle() -> String {
        return "nanoleaf_toggle.png"
    }

    func imageTTModeTwinklyTurnOn() -> String {
        return "electrical_connected.png"
    }

    func imageTTModeTwinklyTurnOff() -> String {
        return "electrical_disconnected.png"
    }

    func imageTTModeTwinklyEffect() -> String {
        return "nanoleaf_scene.png"
    }

    func imageTTModeTwinklyNextEffect() -> String {
        return "next.png"
    }

    func imageTTModeTwinklyRaiseBrightness() -> String {
        return "nanoleaf_brightness_up.png"
    }

    func imageTTModeTwinklyLowerBrightness() -> String {
        return "nanoleaf_brightness_down.png"
    }

    func imageTTModeTwinklySleep() -> String {
        return "nanoleaf_sleep.png"
    }

    // MARK: - Defaults

    override func defaultNorth() -> String {
        return "TTModeTwinklyToggle"
    }

    override func defaultEast() -> String {
        return "TTModeTwinklyRaiseBrightness"
    }

    override func defaultWest() -> String {
        return "TTModeTwinklyLowerBrightness"
    }

    override func defaultSouth() -> String {
        return "TTModeTwinklySleep"
    }

    // MARK: - Running actions

    func targetDevices() -> [TTModeTwinklyDevice] {
        return TTModeTwinkly.devices(forSelection: action?.optionValue(TTModeTwinkly.kSelectedDevices))
    }

    private static func logger(_ name: String, _ device: TTModeTwinklyDevice) -> TTTwinklyCompletion {
        return { error in
            if let error = error {
                print(" ---> Twinkly \(name) failed on \(device): \(error.localizedDescription)")
            } else {
                print(" ---> Twinkly \(name) on \(device.name)")
            }
        }
    }

    func runTTModeTwinklyToggle() {
        let lights = targetDevices()
        let group = DispatchGroup()
        for light in lights {
            group.enter()
            light.refreshState { _ in group.leave() }
        }
        group.notify(queue: .main) {
            // Lights toggle together: if any is on, turn them all off.
            let anyOn = lights.contains { $0.reachable && $0.isOn }
            for light in lights where light.reachable {
                if anyOn {
                    light.turnOff(TTModeTwinkly.logger("off", light))
                } else {
                    light.turnOn(TTModeTwinkly.logger("on", light))
                }
            }
        }
    }

    func runTTModeTwinklyTurnOn() {
        for light in targetDevices() {
            light.turnOn(TTModeTwinkly.logger("on", light))
        }
    }

    func runTTModeTwinklyTurnOff() {
        for light in targetDevices() {
            light.turnOff(TTModeTwinkly.logger("off", light))
        }
    }

    private func playEffect(option: String, titleOption: String, fallbackIndex: Int) {
        let lights = targetDevices()
        let effect: TTTwinklyEffect
        if let effectId = TTModeTwinklyDevice.stringValue(action?.optionValue(option)) {
            effect = TTTwinklyEffect(id: effectId, name: action?.optionValue(titleOption) as? String ?? "")
        } else {
            // Not chosen yet (twelve-button mode has no options panel): use the options panel's default.
            let effects = TTModeTwinkly.effects(for: lights)
            if effects.isEmpty {
                print(" ---> No Twinkly effect selected")
                return
            }
            effect = effects[min(fallbackIndex, effects.count - 1)]
        }
        for light in lights {
            light.play(effect, completion: TTModeTwinkly.logger("effect \(effect.id)", light))
        }
    }

    func runTTModeTwinklyEffect() {
        playEffect(option: TTModeTwinkly.kEffect, titleOption: TTModeTwinkly.kEffectTitle, fallbackIndex: 0)
    }

    func doubleRunTTModeTwinklyEffect() {
        playEffect(option: TTModeTwinkly.kDoubleTapEffect, titleOption: TTModeTwinkly.kDoubleTapEffectTitle, fallbackIndex: 1)
    }

    /// Steps through the effects the lights share, starting from what the first lit light plays.
    private func stepEffect(by offset: Int) {
        let lights = targetDevices()
        let group = DispatchGroup()
        for light in lights {
            group.enter()
            light.refreshState { _ in group.leave() }
        }
        group.notify(queue: .main) {
            let effects = TTModeTwinkly.effects(for: lights)
            if effects.isEmpty {
                print(" ---> No Twinkly effects to step through")
                return
            }
            let currentId = lights.first { $0.reachable && $0.isOn && $0.currentEffectId != nil }?.currentEffectId
            let next: Int
            if let index = effects.firstIndex(where: { $0.id == currentId }) {
                next = ((index + offset) % effects.count + effects.count) % effects.count
            } else {
                next = offset > 0 ? 0 : effects.count - 1
            }
            let effect = effects[next]
            for light in lights where light.reachable {
                light.play(effect, completion: TTModeTwinkly.logger("effect \(effect.id)", light))
            }
        }
    }

    func runTTModeTwinklyNextEffect() {
        stepEffect(by: 1)
    }

    func doubleRunTTModeTwinklyNextEffect() {
        stepEffect(by: -1)
    }

    private func changeBrightness(by delta: Int) {
        for light in targetDevices() {
            light.adjustBrightness(by: delta, completion: TTModeTwinkly.logger("brightness", light))
        }
    }

    func runTTModeTwinklyRaiseBrightness() {
        changeBrightness(by: TTModeTwinkly.brightnessStep)
    }

    func doubleRunTTModeTwinklyRaiseBrightness() {
        changeBrightness(by: TTModeTwinkly.brightnessStep * 2)
    }

    func runTTModeTwinklyLowerBrightness() {
        changeBrightness(by: -TTModeTwinkly.brightnessStep)
    }

    func doubleRunTTModeTwinklyLowerBrightness() {
        changeBrightness(by: -TTModeTwinkly.brightnessStep * 2)
    }

    private func sleepLights(durationOption: String, fallback: Int) {
        let duration = (action?.optionValue(durationOption) as? NSNumber)?.intValue ?? fallback
        for light in targetDevices() {
            light.fadeOut(over: duration, completion: TTModeTwinkly.logger("sleep", light))
        }
    }

    func runTTModeTwinklySleep() {
        sleepLights(durationOption: TTModeTwinkly.kDuration, fallback: 30)
    }

    func doubleRunTTModeTwinklySleep() {
        sleepLights(durationOption: TTModeTwinkly.kDoubleTapDuration, fallback: 2)
    }
}
