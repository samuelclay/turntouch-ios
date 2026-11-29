#!/usr/bin/env python3
"""Compile the real Twinkly mode and client and test them against loopback Twinkly fixtures.

Each fixture implements the parts of the Twinkly local API (http://<ip>/xled/v1) that
Turn Touch uses, including the one-token-at-a-time login, and switches on when its
brightness or effect is written while it is off, as real lights do. The harness builds
the app's real TTModeTwinkly, TTModeTwinklyDevice and TTModeTwinklyDiscovery sources for
macOS with swiftc, with small stubs for TTMode/TTAction/TTText, and the fixtures record
every request.

With --live, the harness also sweeps the local network for real lights and only reads
from them (gestalt, login/verify, and GETs of their state and effects); it never changes them.
"""
import argparse
import json
import pathlib
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = pathlib.Path(__file__).resolve().parents[1]
TWINKLY = ROOT / 'Turn Touch iOS/Modes/Twinkly'

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--live', action='store_true', help='Also discover real lights and read their state')
args = parser.parse_args()

records = []
records_lock = threading.Lock()
current_step = ['setup']


class Light:
    def __init__(self, name, mac, movies, mode='movie', brightness=(True, 80), effects=5, playlist=None):
        self.name = name
        self.mac = mac
        self.movies = movies
        self.mode = mode
        self.brightness_enabled, self.brightness = brightness
        self.effects = effects
        self.playlist = playlist or []
        self.current_movie = 0
        self.current_effect = 0
        self.token = None
        self.logins = 0
        self.movies_status = 200  # 404 is firmware without a movie list
        self.group = None  # [uid, "master" | "slave"] when synced as a group in the Twinkly app


class Fixture(BaseHTTPRequestHandler):
    light = None

    def log_message(self, *args):
        pass

    def reply(self, status, payload=None, raw=None):
        body = raw if raw is not None else json.dumps(payload).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def ok(self, extra=None):
        payload = dict(extra or {})
        payload['code'] = 1000
        self.reply(200, payload)

    def record(self, body):
        with records_lock:
            records.append({'step': current_step[0], 'light': self.light.name, 'method': self.command,
                            'path': self.path, 'body': body})

    def handle_request(self):
        light = self.light
        length = int(self.headers.get('Content-Length') or 0)
        raw = self.rfile.read(length) if length else b''
        body = json.loads(raw) if raw else None
        path = self.path.removeprefix('/xled/v1/')
        self.record(body)

        if path == 'gestalt':
            return self.ok({'product_name': 'Twinkly', 'device_name': light.name, 'mac': light.mac.upper(),
                            'hw_id': light.mac[-6:].replace(':', ''), 'number_of_led': 100,
                            'product_code': 'TWKFIXTURE', 'uuid': 'UUID-' + light.mac})
        if path == 'login':
            assert len(body['challenge']) == 44, body
            light.logins += 1
            # A new login invalidates the previous token, as on real lights.
            light.token = f'token-{light.logins}'
            return self.ok({'authentication_token': light.token, 'authentication_token_expires_in': 14400,
                            'challenge-response': 'fixture-response'})
        if self.headers.get('X-Auth-Token') != light.token:
            return self.reply(401, raw=b'Invalid Token')
        if path == 'verify':
            assert body == {'challenge-response': 'fixture-response'}, body
            return self.ok()

        no_dimming = path == 'led/out/brightness' and body == {'mode': 'disabled'}
        if self.command == 'POST' and light.mode == 'off' and not no_dimming and path in ('led/out/brightness', 'led/effects/current', 'movies/current'):
            # Real lights switch on when their brightness or effect is written while off.
            light.mode = 'movie' if light.movies else 'effect'
        if path == 'led/mode':
            if self.command == 'GET':
                extra = {'mode': light.mode}
                if light.mode == 'movie' and light.movies:
                    movie = light.movies[light.current_movie]
                    extra.update({'id': light.current_movie, 'unique_id': movie[0], 'name': movie[1]})
                return self.ok(extra)
            if body['mode'] in ('movie', 'playlist') and not (light.movies if body['mode'] == 'movie' else light.playlist):
                return self.reply(200, {'code': 1104})
            light.mode = body['mode']
            return self.ok({'mode': light.mode})
        if path == 'led/out/brightness':
            if self.command == 'GET':
                return self.ok({'value': light.brightness, 'mode': 'enabled' if light.brightness_enabled else 'disabled'})
            if no_dimming:
                # Verified on firmware 2.11: removing dimming keeps an off light off.
                light.brightness_enabled = False
                return self.ok()
            assert body['mode'] == 'enabled' and body['type'] == 'A', body
            light.brightness_enabled, light.brightness = True, body['value']
            return self.ok()
        if path == 'summary':
            group = {'mode': 'none'} if not light.group else {'mode': light.group[1], 'uid': light.group[0], 'offset': 0, 'size': 300}
            return self.ok({'led_mode': {'mode': light.mode}, 'group': group})
        if path == 'movies':
            if light.movies_status != 200:
                return self.reply(light.movies_status, {'code': 1104})
            return self.ok({'movies': [{'id': index, 'unique_id': uid, 'name': name, 'descriptor_type': 'rgb_raw',
                                        'leds_per_frame': 100, 'frames_number': 10, 'fps': 25}
                                       for index, (uid, name) in enumerate(light.movies)],
                            'available_frames': 100, 'max_capacity': 200})
        if path == 'movies/current':
            if self.command == 'GET':
                return self.ok({'id': light.current_movie})
            assert 0 <= body['id'] < len(light.movies), body
            light.current_movie = body['id']
            return self.ok()
        if path == 'playlist':
            return self.ok({'unique_id': 'P1', 'name': 'Evening' if light.playlist else '',
                            'entries': [{'id': i, 'unique_id': uid, 'duration': 30} for i, uid in enumerate(light.playlist)]})
        if path == 'led/effects':
            return self.ok({'effects_number': light.effects,
                            'unique_ids': [f'00000000-0000-0000-0000-{i + 1:012d}' for i in range(light.effects)]})
        if path == 'led/effects/current':
            if self.command == 'GET':
                return self.ok({'preset_id': light.current_effect})
            assert 0 <= body['effect_id'] < light.effects, body
            light.current_effect = body['effect_id']
            return self.ok()
        return self.reply(404, {'code': 1104})

    do_GET = handle_request
    do_POST = handle_request


lights = {
    'A': Light('Fixture A', 'aa:00:00:00:00:0a', [('M1', 'Miaka'), ('M2', 'Snow')], mode='movie', brightness=(True, 80)),
    'B': Light('Fixture B', 'aa:00:00:00:00:0b', [('M1', 'Miaka')], mode='off', brightness=(False, 100)),
    'C': Light('Fixture C', 'aa:00:00:00:00:0c', [], mode='off', brightness=(True, 50)),
}
servers = {}
for key, light in lights.items():
    handler = type(f'Fixture{key}', (Fixture,), {'light': light})
    server = ThreadingHTTPServer(('127.0.0.1', 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    servers[key] = server
addresses = {key: f'127.0.0.1:{server.server_address[1]}' for key, server in servers.items()}


# Control server: the harness announces each step and changes fixture state between steps.
class Control(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('Content-Length') or 0)) or b'{}')
        if 'step' in body:
            current_step[0] = body['step']
        for key, changes in body.get('lights', {}).items():
            for attribute, value in changes.items():
                setattr(lights[key], attribute, value)
        state = {key: {'mode': l.mode, 'brightness': l.brightness, 'brightness_enabled': l.brightness_enabled,
                       'movie': l.current_movie, 'effect': l.current_effect, 'logins': l.logins}
                 for key, l in lights.items()}
        payload = json.dumps(state).encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


control = ThreadingHTTPServer(('127.0.0.1', 0), Control)
threading.Thread(target=control.serve_forever, daemon=True).start()

# The parts of the app the Twinkly sources use, with the same option lookup and
# selector dispatch as TTMode/TTAction (Models/TTMode.swift, Models/TTAction.swift).
STUBS = r'''
import Foundation

@objc enum TTModeDirection: Int {
    case no_DIRECTION = 0, north = 1, east = 2, west = 3, south = 4, info = 5, single = 6, double = 7, hold = 8
}

enum TTButtonMoment: Int {
    case button_MOMENT_OFF = 0, button_MOMENT_PRESSDOWN = 1, button_MOMENT_PRESSUP = 2, button_MOMENT_HELD = 3, button_MOMENT_DOUBLE = 4
}

func TTText(_ source: String, _ arguments: Any...) -> String {
    var result = source
    for (index, argument) in arguments.enumerated() {
        result = result.replacingOccurrences(of: "{\(index)}", with: String(describing: argument))
    }
    return result
}

var TestOptions: [String: Any] = [:]   // "<action>:<direction>:<option>"
var TestActions: [Int: String] = [:]   // direction -> action name
let TestDefaults = NSDictionary(contentsOfFile: "TWINKLY_PLIST") as? [String: Any] ?? [:]

class TTAction: NSObject {
    var mode: TTMode!
    var actionName: String!
    var batchActionKey: String?
    var direction: TTModeDirection!

    init(actionName: String, direction: TTModeDirection) {
        super.init()
        self.actionName = actionName
        self.direction = direction
    }

    func optionValue(_ optionName: String) -> Any? {
        return mode.actionOptionValue(optionName, actionName: actionName, direction: direction)
    }

    func changeActionOption(_ optionName: String, to optionValue: Any) {
        TestOptions["\(actionName!):\(direction.rawValue):\(optionName)"] = optionValue
    }

    func removeActionOption(_ optionName: String) {
        TestOptions["\(actionName!):\(direction.rawValue):\(optionName)"] = nil
    }
}

@objcMembers
class TTMode: NSObject {
    var modeDirection: TTModeDirection = .no_DIRECTION
    var action: TTAction!

    required override init() {
        super.init()
    }

    func activate() {}
    func deactivate() {}
    class func title() -> String { return "Mode" }
    class func imageName() -> String { return "" }
    class func subtitle() -> String { return "" }
    class func actions() -> [String] { return [] }
    func defaultNorth() -> String { return "" }
    func defaultEast() -> String { return "" }
    func defaultWest() -> String { return "" }
    func defaultSouth() -> String { return "" }
    func shouldUseModeOptionsFor(_ action: String) -> Bool { return false }

    func actionNameInDirection(_ direction: TTModeDirection) -> String {
        return TestActions[direction.rawValue] ?? ""
    }

    func actionOptionValue(_ optionName: String, actionName: String, direction: TTModeDirection) -> Any? {
        return TestOptions["\(actionName):\(direction.rawValue):\(optionName)"] ?? TestDefaults["\(actionName):\(optionName)"]
    }

    func titleInDirection(_ direction: TTModeDirection, buttonMoment: TTButtonMoment) -> String {
        let actionName = actionNameInDirection(direction)
        let funcAction = buttonMoment == .button_MOMENT_DOUBLE ? "doubleTitle" : "title"
        let titleSelector = Selector("\(funcAction)\(actionName)WithDirection:")
        if responds(to: titleSelector) {
            return perform(titleSelector, with: NSNumber(value: direction.rawValue)).takeUnretainedValue() as! String
        }
        return titleForAction(actionName, buttonMoment: buttonMoment)
    }

    func titleForAction(_ actionName: String, buttonMoment: TTButtonMoment) -> String {
        let selector = NSSelectorFromString("\(buttonMoment == .button_MOMENT_DOUBLE ? "doubleTitle" : "title")\(actionName)")
        if !responds(to: selector) && buttonMoment != .button_MOMENT_PRESSUP {
            return titleForAction(actionName, buttonMoment: .button_MOMENT_PRESSUP)
        }
        return perform(selector, with: self).takeUnretainedValue() as! String
    }

    /// TTMode.runAction: "<run><Action>WithDirection:" first, then "<run><Action>".
    func runAction(_ actionName: String, direction: TTModeDirection, funcAction: String) -> Bool {
        action = TTAction(actionName: actionName, direction: direction)
        action.mode = self
        let withDirection = Selector("\(funcAction)\(actionName)WithDirection:")
        if responds(to: withDirection) {
            perform(withDirection, with: NSNumber(value: direction.rawValue))
            return true
        }
        let plain = NSSelectorFromString("\(funcAction)\(actionName)")
        if responds(to: plain) {
            perform(plain)
            return true
        }
        return false
    }
}
'''

HARNESS = r'''
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let controlURL = URL(string: CommandLine.arguments[1])!
let addresses = try! JSONSerialization.jsonObject(with: CommandLine.arguments[2].data(using: .utf8)!) as! [String: String]
let live = CommandLine.arguments.contains("--live")
let savedKey = "TT:twinkly:devices"
// Start and end without saved lights, groups or group names.
func clearSaved() {
    for key in [savedKey, "TT:twinkly:groups", "TT:twinkly:groupNames"] { UserDefaults.standard.removeObject(forKey: key) }
}
clearSaved()

func control(_ body: [String: Any]) -> [String: [String: Any]] {
    var request = URLRequest(url: controlURL)
    request.httpMethod = "POST"
    request.httpBody = try! JSONSerialization.data(withJSONObject: body)
    var state: [String: [String: Any]] = [:]
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { data, _, _ in
        if let data = data { state = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: Any]] ?? [:] }
        done.signal()
    }.resume()
    done.wait()
    return state
}

func step(_ name: String) {
    _ = control(["step": name])
    print("STEP \(name)")
}

func spin(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

func wait(_ start: (@escaping TTTwinklyCompletion) -> Void) {
    var finished = false
    start { error in
        if let error = error { print("  completion error: \(error.localizedDescription)") }
        finished = true
    }
    let deadline = Date(timeIntervalSinceNow: 15)
    while !finished && deadline.timeIntervalSinceNow > 0 { spin(0.02) }
    if !finished { print("TIMEOUT"); exit(2) }
}

func expect(_ condition: Bool, _ message: String) {
    print("\(condition ? "ok  " : "FAIL") \(message)")
    if !condition { exit(1) }
}

func json(_ object: Any) -> String {
    return String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
}

// Gestalt identifies each fixture; nothing else is reachable on these ports.
step("gestalt")
var fixtures: [String: TTModeTwinklyDevice] = [:]
for key in ["A", "B", "C"] {
    wait { done in
        TTModeTwinklyDevice.fetchGestalt(at: addresses[key]!, timeout: 2) { gestalt, error in
            fixtures[key] = TTModeTwinklyDevice(gestalt: gestalt, ipAddress: addresses[key]!)
            done(error)
        }
    }
}
let a = fixtures["A"]!, b = fixtures["B"]!, c = fixtures["C"]!
expect(a.identifier == "aa:00:00:00:00:0a" && b.name == "Fixture B" && a.ledCount == 100,
       "gestalt describes each light by lowercase MAC address, name and LED count")

step("discover-known")
var discovered: [TTModeTwinklyDevice] = []
wait { done in
    // No subnet sweep here: only the saved addresses, one of them twice, and one that refuses connections.
    TTModeTwinklyDiscovery.discover(knownAddresses: [addresses["A"]!, addresses["B"]!, addresses["A"]!, addresses["C"]!, "127.0.0.1:1"],
                                    subnetPrefixes: []) { found in
        discovered = found
        done(nil)
    }
}
expect(Set(discovered.map { $0.identifier }) == Set([a.identifier, b.identifier, c.identifier]) && discovered.count == 3,
       "discovery probes saved addresses and keeps one entry per light")

TTModeTwinkly.mergeDevices([c, a, b])
expect(UserDefaults.standard.array(forKey: savedKey) == nil, "merging alone does not save")
TTModeTwinkly.storeDevices()
let saved = UserDefaults.standard.array(forKey: savedKey) as? [[String: Any]] ?? []
expect(saved.map { $0["name"] as? String ?? "" } == ["Fixture A", "Fixture B", "Fixture C"], "lights are saved sorted by name")

// Looking for a light that stopped responding follows it to a new address but adds nothing.
let moved = TTModeTwinklyDevice(dictionary: ["id": a.identifier, "ip": "127.0.0.1:1", "name": "Fixture A"])!
let stranger = TTModeTwinklyDevice(dictionary: ["id": "ff:ff:ff:ff:ff:ff", "ip": "192.0.2.1", "name": "Neighbor"])!
TTModeTwinkly.mergeDevices([moved, stranger], addingNew: false)
expect(a.ipAddress == "127.0.0.1:1" && TTModeTwinkly.devices.count == 3, "rediscovery updates a saved light's address and adds no new lights")
a.ipAddress = addresses["A"]!

step("refresh")
wait { done in a.refreshState(done) }
wait { done in b.refreshState(done) }
expect(a.ledMode == "movie" && a.brightness == 80 && a.currentEffectName == "Miaka" && a.reachable && a.stateKnown,
       "state: mode, brightness, and movie name")
expect(b.brightness == 100 && !b.isOn, "a disabled brightness filter means full brightness")

step("token-rotation")
_ = control(["lights": ["A": ["token": "someone-else"]]])
wait { done in a.refreshState(done) }
expect(a.reachable && a.stateKnown, "a 401 after another app logs in triggers one new login")

step("concurrent-login")
_ = control(["lights": ["A": ["token": "someone-else"]]])
var finished = 0
for _ in 0..<3 { a.refreshState { _ in finished += 1 } }
let loginDeadline = Date(timeIntervalSinceNow: 15)
while finished < 3 && loginDeadline.timeIntervalSinceNow > 0 { spin(0.02) }
expect(finished == 3, "every request waiting on a shared login finishes")

step("effects-error")
wait { done in c.fetchEffects(done) }
let builtIns = c.effects
_ = control(["lights": ["C": ["movies_status": 503]]])
wait { done in c.fetchEffects(done) }
expect(c.effects == builtIns && c.effects.count == 5, "a failed movie list keeps the saved effects")

step("effects-old-firmware")
_ = control(["lights": ["C": ["movies_status": 404]]])
wait { done in c.fetchEffects(done) }
expect(c.effects.map { $0.id } == ["movie", "effect:0", "effect:1", "effect:2", "effect:3", "effect:4"],
       "firmware without a movie list offers its single saved movie")
_ = control(["lights": ["C": ["movies_status": 200]]])

step("effects")
wait { done in a.fetchEffects(done) }
wait { done in b.fetchEffects(done) }
wait { done in c.fetchEffects(done) }
let names = TTModeTwinkly.effects(for: [a, b, c]).map { $0.name }
print("  effects: \(json(names))")
expect(names == ["Miaka", "Snow", "Built-in effect 1", "Built-in effect 2", "Built-in effect 3", "Built-in effect 4", "Built-in effect 5"],
       "effects: saved movies by name, then built-in effects, deduplicated")
expect(TTModeTwinklyDevice(dictionary: a.dictionary)?.effects == a.effects && a.effects.count == 7,
       "effects, including unnamed built-ins and movie ids, survive saving")

let mode = TTModeTwinkly()
mode.modeDirection = .north
expect(TTModeTwinkly.actions().count == 8 && TTModeTwinkly.actions()[4] == "TTModeTwinklyNextEffect" && mode.defaultNorth() == "TTModeTwinklyToggle" && mode.defaultSouth() == "TTModeTwinklySleep",
       "actions and default directions")
for name in TTModeTwinkly.actions() {
    expect(mode.responds(to: NSSelectorFromString("run\(name)")) && mode.responds(to: NSSelectorFromString("title\(name)")) &&
           mode.responds(to: NSSelectorFromString("image\(name)")), "\(name) has run, title and image methods")
}
expect(mode.responds(to: NSSelectorFromString("doubleRunTTModeTwinklyEffect")) && mode.responds(to: NSSelectorFromString("doubleRunTTModeTwinklySleep")),
       "Effect and Sleep have double-tap actions, so a single tap waits for a possible double tap")

func run(_ action: String, _ funcAction: String, _ direction: TTModeDirection) {
    // Actions target every saved light, so never run one if a real light got saved.
    for device in TTModeTwinkly.devices where !device.ipAddress.hasPrefix("127.0.0.1:") {
        print("ABORT: real light \(device.ipAddress) saved")
        exit(3)
    }
    TestActions[direction.rawValue] = action
    if !mode.runAction(action, direction: direction, funcAction: funcAction) {
        print("FAIL no \(funcAction)\(action)")
        exit(1)
    }
    mode.action = nil
    spin(1.0)
}

step("toggle-off")
run("TTModeTwinklyToggle", "run", .north)
var state = control([:])
expect(state["A"]?["mode"] as? String == "off" && state["B"]?["mode"] as? String == "off" && state["C"]?["mode"] as? String == "off",
       "toggle: one light on turns every light off")
expect(a.lastOnMode == "movie", "turning off remembers the mode to restore")

step("toggle-on")
run("TTModeTwinklyToggle", "run", .north)
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["B"]?["mode"] as? String == "movie" && state["C"]?["mode"] as? String == "effect",
       "toggle on: restore the movie, or a built-in effect when no movie is saved")

step("selection")
TestOptions["TTModeTwinklyTurnOff:1:twinklyDevices"] = [b.identifier]
run("TTModeTwinklyTurnOff", "run", .north)
state = control([:])
expect(state["B"]?["mode"] as? String == "off" && state["A"]?["mode"] as? String == "movie", "a selection limits which lights an action controls")
expect(TTModeTwinkly.devices(forSelection: ["forgotten-light"]).count == 3 && TTModeTwinkly.devices(forSelection: nil).count == 3,
       "no selection, or a selection naming no saved light, controls every light")

step("effect-movie")
TestOptions["TTModeTwinklyEffect:2:twinklyEffect"] = "movie:M2"
TestOptions["TTModeTwinklyEffect:2:twinklyEffectTitle"] = "Snow"
run("TTModeTwinklyEffect", "run", .east)
state = control([:])
expect(state["A"]?["movie"] as? Int == 1 && state["A"]?["mode"] as? String == "movie", "effect: select the saved movie by unique id, then movie mode")
expect(state["B"]?["mode"] as? String == "off", "effect: a light without that movie is left alone")
TestActions[TTModeDirection.east.rawValue] = "TTModeTwinklyEffect"
expect(mode.titleInDirection(.east, buttonMoment: .button_MOMENT_PRESSUP) == "Snow", "the button title is the effect name")

step("effect-builtin")
TestOptions["TTModeTwinklyEffect:2:doubleTapTwinklyEffect"] = "effect:3"
TestOptions["TTModeTwinklyEffect:2:doubleTapTwinklyEffectTitle"] = ""
run("TTModeTwinklyEffect", "doubleRun", .east)
state = control([:])
expect(state["A"]?["effect"] as? Int == 3 && state["A"]?["mode"] as? String == "effect" && state["C"]?["mode"] as? String == "effect",
       "double tap: built-in effect 4 on every light")
expect(mode.titleInDirection(.east, buttonMoment: .button_MOMENT_DOUBLE) == "Built-in effect 4", "double-tap title names the built-in effect")
TestActions[TTModeDirection.west.rawValue] = "TTModeTwinklyEffect"
expect(mode.titleInDirection(.west, buttonMoment: .button_MOMENT_PRESSUP) == "Trigger effect" &&
       mode.titleInDirection(.west, buttonMoment: .button_MOMENT_DOUBLE) == "Effect 2",
       "an effect button with nothing chosen has the default titles")

step("effect-default")
run("TTModeTwinklyEffect", "run", .west)
state = control([:])
expect(state["A"]?["movie"] as? Int == 0 && state["A"]?["mode"] as? String == "movie", "an effect button with nothing chosen plays the first effect")

step("effect-default-double")
run("TTModeTwinklyEffect", "doubleRun", .west)
state = control([:])
expect(state["A"]?["movie"] as? Int == 1 && state["A"]?["mode"] as? String == "movie", "its double tap plays the second effect")

step("effect-builtin-missing")
wait { done in c.play(TTTwinklyEffect(id: "effect:7", name: ""), completion: done) }

step("dim-to-off")
_ = control(["lights": ["A": ["brightness": 10]]])
wait { done in a.adjustBrightness(by: -10, completion: done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "off" && state["A"]?["brightness"] as? Int == 10, "dimming past the lowest step turns the light off at that step")

step("lower-while-off")
wait { done in a.adjustBrightness(by: -10, completion: done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "off", "lowering an off light leaves it off")

step("on-after-dim")
wait { done in a.turnOn(done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["brightness"] as? Int == 10, "turning on after dimming off returns at the lowest step and effect")

step("raise-from-off")
_ = control(["lights": ["A": ["mode": "off", "brightness": 50]]])
wait { done in a.adjustBrightness(by: 10, completion: done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["brightness"] as? Int == 60, "raising brightness turns an off light on with its effect")

step("fade")
_ = control(["lights": ["A": ["mode": "movie", "brightness": 20]]])
wait { done in a.fadeOut(over: 2, completion: done) }
spin(0.5)
state = control([:])
expect(state["A"]?["mode"] as? String == "off" && state["A"]?["brightness_enabled"] as? Bool == false,
       "sleep fades out, turns off, and leaves the light at full brightness for next time")
expect(a.dictionary["restoreBrightness"] == nil && a.restoreBrightness == -1, "Sleep leaves nothing to restore or save")

step("on-after-sleep")
wait { done in a.turnOn(done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["brightness_enabled"] as? Bool == false, "turning on after Sleep is at full brightness")

step("sleep-b")
_ = control(["lights": ["B": ["mode": "movie", "brightness": 30, "brightness_enabled": true]]])
wait { done in b.fadeOut(over: 1, completion: done) }
step("effect-missing-after-sleep")
wait { done in b.play(TTTwinklyEffect(id: "movie:M2", name: "Snow"), completion: done) }
state = control([:])
expect(state["B"]?["mode"] as? String == "off", "an effect a sleeping light lacks leaves it off")

step("fade-interrupted")
_ = control(["lights": ["A": ["mode": "movie", "brightness": 40, "brightness_enabled": true]]])
a.fadeOut(over: 4)
spin(1.2)
wait { done in a.turnOn(done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["brightness"] as? Int == 40, "turning on during sleep cancels the fade and restores brightness")

step("off-during-sleep")
_ = control(["lights": ["A": ["mode": "movie", "brightness": 40, "brightness_enabled": true]]])
a.fadeOut(over: 4)
spin(1.2)
wait { done in a.turnOff(done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "off" && state["A"]?["brightness_enabled"] as? Bool == false,
       "turning off during sleep finishes it at full brightness for next time")

step("fade-restarted")
_ = control(["lights": ["A": ["mode": "movie", "brightness": 60, "brightness_enabled": true]]])
a.fadeOut(over: 4)
spin(1.2)
wait { done in a.fadeOut(over: 0, completion: done) }
state = control([:])
expect(state["A"]?["mode"] as? String == "off" && state["A"]?["brightness_enabled"] as? Bool == false, "sleeping again mid-fade turns off at full brightness")
wait { done in a.turnOn(done) }

step("sleep-then-on")
// Turning on while Sleep is still reading the light's state means Sleep never starts.
_ = control(["lights": ["A": ["mode": "movie", "brightness": 50, "brightness_enabled": true]]])
a.fadeOut(over: 4)
wait { done in a.turnOn(done) }
spin(1.5)
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["brightness"] as? Int == 50, "a command right after Sleep stops it from starting")

step("sleep-immediate")
TestOptions["TTModeTwinklySleep:4:twinklyDuration"] = 0
run("TTModeTwinklySleep", "run", .south)
state = control([:])
expect(state["A"]?["mode"] as? String == "off" && state["A"]?["brightness_enabled"] as? Bool == false, "an immediate sleep turns the light off at full brightness")
expect(TestDefaults["TTModeTwinklySleep:twinklyDuration"] as? Int == 30 && TestDefaults["TTModeTwinklySleep:twinklyDoubleTapDuration"] as? Int == 2,
       "Sleep defaults to 30 seconds, and 2 seconds on double tap")

step("groups")
_ = control(["lights": ["A": ["group": ["G1", "master"]], "B": ["group": ["G1", "slave"]]]])
for device in [a, b, c] {
    wait { done in device.fetchDetails(done) }
}
var groups = TTModeTwinkly.groups()
expect(groups.count == 1 && groups[0].id == "twinkly:G1" && groups[0].name == "Fixture A + Fixture B" && !groups[0].isCustom,
       "lights synced in the Twinkly app form a group named after its lights")
expect(a.dictionary["group"] as? String == "twinkly:G1" && TTModeTwinklyDevice(dictionary: b.dictionary)?.groupId == "twinkly:G1" && c.groupId == nil,
       "a light's Twinkly group is saved with it")
expect(TTModeTwinklyDevice(dictionary: ["id": "x", "ip": "y", "name": "Twinkly Haight Left"])?.shortName == "Haight Left",
       "group names drop the Twinkly prefix from light names")
TTModeTwinkly.saveGroup(named: "Porch", lights: [], groupId: "twinkly:G1")
expect(TTModeTwinkly.groups()[0].name == "Porch" && TTModeTwinkly.groups()[0].lights == [a.identifier, b.identifier],
       "a Twinkly group can be renamed, and keeps its lights")
TTModeTwinkly.saveGroup(named: "Corner", lights: [a.identifier, c.identifier], groupId: nil)
groups = TTModeTwinkly.groups()
let corner = groups.last!
expect(groups.count == 2 && corner.name == "Corner" && corner.id.hasPrefix("group:") && corner.isCustom,
       "groups can also be made in Turn Touch")
expect(TTModeTwinkly.devices(forSelection: ["twinkly:G1", c.identifier]).map { $0.identifier } == [a.identifier, b.identifier, c.identifier],
       "a selection combines groups and lights")
expect(TTModeTwinkly.selection(nil, setting: corner.id, on: true) == .items([corner.id]),
       "ticking a group while every light is selected narrows the action to that group")
expect(TTModeTwinkly.selection(nil, setting: b.identifier, on: false) == .items([a.identifier, c.identifier]),
       "unticking a light starts from every light")
expect(TTModeTwinkly.selection([b.identifier], setting: b.identifier, on: false) == .rejected &&
       TTModeTwinkly.selection([corner.id], setting: corner.id, on: false) == .rejected,
       "an action always controls at least one light")
expect(TTModeTwinkly.selection([a.identifier, b.identifier], setting: c.identifier, on: true) == .everyLight &&
       TTModeTwinkly.selection([corner.id], setting: b.identifier, on: true) == .items([corner.id, b.identifier]),
       "every light and no group saves as every light; groups and lights combine")
_ = control(["lights": ["A": ["mode": "off"], "B": ["mode": "off"], "C": ["mode": "off"]]])
TestOptions["TTModeTwinklyTurnOn:1:twinklyDevices"] = [corner.id]
run("TTModeTwinklyTurnOn", "run", .north)
state = control([:])
expect(state["A"]?["mode"] as? String != "off" && state["B"]?["mode"] as? String == "off" && state["C"]?["mode"] as? String != "off",
       "an action for a group controls only its lights")
TTModeTwinkly.saveGroup(named: "Corner lights", lights: [c.identifier], groupId: corner.id)
expect(TTModeTwinkly.groups().last == TTTwinklyGroup(id: corner.id, name: "Corner lights", lights: [c.identifier]),
       "a Turn Touch group can be edited")
TTModeTwinkly.deleteGroup(TTModeTwinkly.groups().last!)
expect(TTModeTwinkly.groups().count == 1, "a Turn Touch group can be deleted")
TTModeTwinkly.deleteGroup(TTModeTwinkly.groups()[0])
expect(TTModeTwinkly.groups().count == 1, "a Twinkly group stays until it is changed in the Twinkly app")
TTModeTwinkly.saveGroup(named: "", lights: [], groupId: "twinkly:G1")
expect(TTModeTwinkly.groups()[0].name == "Fixture A + Fixture B", "clearing a Twinkly group's name goes back to its lights' names")

step("next-effect")
TestActions[TTModeDirection.north.rawValue] = "TTModeTwinklyNextEffect"
expect(mode.titleInDirection(.north, buttonMoment: .button_MOMENT_PRESSUP) == "Next effect" &&
       mode.titleInDirection(.north, buttonMoment: .button_MOMENT_DOUBLE) == "Previous effect" &&
       mode.imageTTModeTwinklyNextEffect() == "next.png", "Next effect titles and icon")
_ = control(["lights": ["A": ["mode": "movie", "current_movie": 0]]])
TestOptions["TTModeTwinklyNextEffect:1:twinklyDevices"] = [a.identifier]
run("TTModeTwinklyNextEffect", "run", .north)
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["movie"] as? Int == 1, "next effect moves from the first movie to the second")
run("TTModeTwinklyNextEffect", "run", .north)
state = control([:])
expect(state["A"]?["mode"] as? String == "effect" && state["A"]?["effect"] as? Int == 0, "after the movies come the built-in effects")
run("TTModeTwinklyNextEffect", "doubleRun", .north)
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["movie"] as? Int == 1, "double tap goes back an effect")
_ = control(["lights": ["A": ["mode": "effect", "current_effect": 4]]])
run("TTModeTwinklyNextEffect", "run", .north)
state = control([:])
expect(state["A"]?["mode"] as? String == "movie" && state["A"]?["movie"] as? Int == 0, "next effect wraps around to the first")
_ = control(["lights": ["A": ["mode": "off"]]])
run("TTModeTwinklyNextEffect", "doubleRun", .north)
state = control([:])
expect(state["A"]?["mode"] as? String == "effect" && state["A"]?["effect"] as? Int == 4, "with the lights off, previous effect starts from the last")

step("forget")
TTModeTwinkly.forgetDevice(c)
expect(TTModeTwinkly.devices.count == 2 && (UserDefaults.standard.array(forKey: savedKey) ?? []).count == 2, "forgetting a light removes it")

if live {
    step("live-discovery")
    var found: [TTModeTwinklyDevice] = []
    print("  sweeping \(json(TTModeTwinklyDiscovery.localSubnetPrefixes()))")
    wait { done in
        TTModeTwinklyDiscovery.discover(knownAddresses: []) { devices in
            found = devices
            done(nil)
        }
    }
    print("  found \(found.count) real light(s)")
    for device in found.sorted(by: { $0.ipAddress < $1.ipAddress }) {
        // Read-only: login/verify, then GETs of the light's state and effects.
        wait { done in
            device.refreshState { error in
                if let error = error { done(error); return }
                device.fetchEffects(done)
            }
        }
        let status = !device.isOn ? "Off" : (["On", device.currentEffectName ?? "", device.brightness >= 0 ? "\(device.brightness)%" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · "))
        print("  \(device.name) at \(device.ipAddress) [\(device.identifier), \(device.ledCount) LEDs]: \(status); effects \(json(TTModeTwinkly.effects(for: [device]).map { $0.name }))")
    }
}
clearSaved()
print("DONE")
'''

with tempfile.TemporaryDirectory(prefix='turntouch-twinkly-tests-') as tmp:
    tmp = pathlib.Path(tmp)
    (tmp / 'Stubs.swift').write_text(STUBS.replace('TWINKLY_PLIST', str(TWINKLY / 'TTModeTwinkly.plist')))
    (tmp / 'main.swift').write_text(HARNESS)
    binary = tmp / 'twinkly-ios-tests'
    sources = [TWINKLY / 'TTModeTwinkly.swift', TWINKLY / 'TTModeTwinklyDevice.swift', TWINKLY / 'TTModeTwinklyDiscovery.swift']
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-warnings-as-errors', '-module-name', 'TwinklyTests',
                    *map(str, sources), str(tmp / 'Stubs.swift'), str(tmp / 'main.swift'), '-o', str(binary)],
                   check=True)
    command = [str(binary), f'http://127.0.0.1:{control.server_address[1]}/', json.dumps(addresses)]
    if args.live:
        command.append('--live')
    result = subprocess.run(command, capture_output=True, text=True, timeout=300)
    print('\n'.join(line for line in result.stdout.splitlines() if not line.startswith(' ---> ')))
    if result.returncode != 0 or 'DONE' not in result.stdout:
        print(result.stderr[-3000:])
        sys.exit('Twinkly harness failed')


def requests(step, light=None):
    return [(r['method'], r['path'].removeprefix('/xled/v1/'), r['body'])
            for r in records if r['step'] == step and (light is None or r['light'] == lights[light].name)]


def writes(step, light):
    return [(path, body) for method, path, body in requests(step, light) if method == 'POST' and path not in ('login', 'verify')]


failures = []


def check(condition, message, detail=None):
    print(('ok   ' if condition else 'FAIL ') + message)
    if not condition:
        failures.append(message)
        if detail is not None:
            print('     ', detail)


check(requests('gestalt', 'A') == [('GET', 'gestalt', None)], 'discovery reads gestalt without logging in')
check(all(method == 'GET' and path == 'gestalt' for method, path, _ in requests('discover-known')),
      'discovery only reads gestalt', requests('discover-known'))
refresh = requests('refresh', 'A')
check([path for _, path, _ in refresh][:4] == ['login', 'verify', 'led/mode', 'led/out/brightness'],
      'first request logs in, verifies, then reads state', refresh)
rotation = [path for _, path, _ in requests('token-rotation', 'A')]
check(rotation == ['led/mode', 'login', 'verify', 'led/mode', 'led/out/brightness'],
      'an invalidated token is replaced once, then the request is retried', rotation)
concurrent = [path for _, path, _ in requests('concurrent-login', 'A')]
check(concurrent.count('login') == 1 and concurrent.count('led/mode') == 6,
      'simultaneous requests share one new login, then each retries once', concurrent)
check(not any(method == 'POST' and path not in ('login', 'verify') for method, path, _ in
              requests('effects-error') + requests('effects-old-firmware') + requests('effects')),
      'reading effects writes nothing')
check(writes('toggle-off', 'A') == [('led/mode', {'mode': 'off'})], 'toggle off sends mode off', writes('toggle-off', 'A'))
check(writes('toggle-on', 'C') == [('led/mode', {'mode': 'movie'}), ('led/mode', {'mode': 'effect'})],
      'a light without movies falls back to built-in effects', writes('toggle-on', 'C'))
check(writes('selection', 'A') == [] and writes('selection', 'C') == [], 'unselected lights receive nothing')
check(writes('effect-movie', 'A') == [('movies/current', {'id': 1}), ('led/mode', {'mode': 'movie'})],
      'effect sends movies/current, then movie mode', writes('effect-movie', 'A'))
check(writes('effect-movie', 'B') == [] and ('GET', 'movies', None) in requests('effect-movie', 'B'),
      'a light missing the movie re-reads its movies and changes nothing')
check(writes('effect-movie', 'C') == [], 'a light with no movies is left alone', writes('effect-movie', 'C'))
check(writes('effect-builtin', 'B') == [('led/effects/current', {'effect_id': 3}), ('led/mode', {'mode': 'effect'})],
      'built-in effect sends effects/current, then effect mode', writes('effect-builtin', 'B'))
check(writes('effect-default', 'B') == [('movies/current', {'id': 0}), ('led/mode', {'mode': 'movie'})] and writes('effect-default', 'C') == [],
      'the default effect is the first movie; lights without it are left alone', (writes('effect-default', 'B'), writes('effect-default', 'C')))
check(writes('effect-default-double', 'A') == [('movies/current', {'id': 1}), ('led/mode', {'mode': 'movie'})] and
      writes('effect-default-double', 'B') == [] and writes('effect-default-double', 'C') == [],
      'the default double-tap effect is the second one', (writes('effect-default-double', 'B'), writes('effect-default-double', 'C')))
check(writes('effect-builtin-missing', 'C') == [] and ('GET', 'led/effects', None) in requests('effect-builtin-missing', 'C'),
      'a built-in effect the light lacks is re-checked and nothing is written', requests('effect-builtin-missing', 'C'))
check(writes('dim-to-off', 'A') == [('led/mode', {'mode': 'off'})], 'dimming off writes no brightness', writes('dim-to-off', 'A'))
check(writes('lower-while-off', 'A') == [], 'lowering an off light writes nothing', writes('lower-while-off', 'A'))
check(writes('on-after-dim', 'A') == [('led/mode', {'mode': 'movie'})], 'turning on restores the effect', writes('on-after-dim', 'A'))
check(writes('raise-from-off', 'A') == [('led/out/brightness', {'mode': 'enabled', 'type': 'A', 'value': 60}), ('led/mode', {'mode': 'movie'})],
      'raise from off: brightness turns it on, then the effect', writes('raise-from-off', 'A'))
fade = writes('fade', 'A')
values = [body['value'] for path, body in fade if path == 'led/out/brightness' and 'value' in body]
check(values == sorted(values, reverse=True) and len(values) >= 6 and min(values) >= 5
      and fade[-2:] == [('led/mode', {'mode': 'off'}), ('led/out/brightness', {'mode': 'disabled'})],
      'sleep steps brightness down, turns off, then removes dimming without turning the light on', fade)
check(writes('on-after-sleep', 'A') == [('led/mode', {'mode': 'movie'})], 'turning on after Sleep only sets the mode', writes('on-after-sleep', 'A'))
check(writes('effect-missing-after-sleep', 'B') == [], 'nothing is written to a light missing the effect', writes('effect-missing-after-sleep', 'B'))
interrupted = writes('fade-interrupted', 'A')
check(interrupted[-2:] == [('led/out/brightness', {'mode': 'enabled', 'type': 'A', 'value': 40}), ('led/mode', {'mode': 'movie'})],
      'an interrupted sleep restores brightness as the light turns on', interrupted)
off_during = writes('off-during-sleep', 'A')
check(off_during[-2:] == [('led/mode', {'mode': 'off'}), ('led/out/brightness', {'mode': 'disabled'})],
      'turning off during Sleep removes dimming after the light is off', off_during)
restarted = writes('fade-restarted', 'A')
check(restarted[-3:] == [('led/mode', {'mode': 'off'}), ('led/out/brightness', {'mode': 'disabled'}), ('led/mode', {'mode': 'movie'})],
      'a restarted Sleep turns off at full brightness, and the next turn on only sets the mode', restarted)
check(writes('sleep-then-on', 'A') == [('led/mode', {'mode': 'movie'})], 'a Sleep overtaken by Turn on writes nothing else', writes('sleep-then-on', 'A'))
check(writes('sleep-immediate', 'A') == [('led/mode', {'mode': 'off'}), ('led/out/brightness', {'mode': 'disabled'})],
      'immediate sleep turns off, then removes dimming', writes('sleep-immediate', 'A'))
check(writes('sleep-immediate', 'B') == [], 'sleep leaves an off light alone', writes('sleep-immediate', 'B'))
check(writes('groups', 'B') == [] and ('GET', 'summary', None) in requests('groups', 'A'),
      'group membership is read from the summary, and a group action leaves other lights alone', writes('groups', 'B'))
check(writes('next-effect', 'B') == [] and writes('next-effect', 'C') == [], 'next effect only changes the selected light')
check(writes('next-effect', 'A')[:2] == [('movies/current', {'id': 1}), ('led/mode', {'mode': 'movie'})],
      'next effect plays the following movie', writes('next-effect', 'A')[:2])
live = [r for r in records if r['step'] == 'live-discovery']
check(not live, 'live discovery never touches the fixtures' if args.live else 'fixtures only')

for server in [*servers.values(), control]:
    server.shutdown()
if failures:
    sys.exit(f'{len(failures)} Twinkly check(s) failed')
print('All Twinkly checks passed')
