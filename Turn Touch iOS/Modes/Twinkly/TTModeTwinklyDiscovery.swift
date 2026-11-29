//
//  TTModeTwinklyDiscovery.swift
//  Turn Touch iOS
//
//  Created by Samuel Clay on 11/28/26.
//  Copyright © 2026 Turn Touch. All rights reserved.
//
//  Finds Twinkly lights on the local network. Twinkly answers a UDP broadcast,
//  but iOS needs the multicast entitlement to send one, so the app asks every
//  address on the Wi-Fi /24 for its unauthenticated gestalt instead, after
//  checking the addresses of lights it already knows. Twinkly has no Bonjour service.
//

import Foundation
import Darwin

enum TTModeTwinklyDiscovery {

    static let knownTimeout: TimeInterval = 3.0
    static let scanTimeout: TimeInterval = 1.5
    static let scanConcurrency = 40

    /// The first three octets of each Wi-Fi or Ethernet IPv4 network, e.g. "192.168.1".
    /// Cellular and VPN interfaces are skipped.
    static func localSubnetPrefixes() -> [String] {
        var prefixes: [String] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  String(cString: interface.ifa_name).hasPrefix("en") else { continue }
            if let netmask = interface.ifa_netmask, netmask.pointee.sa_family == UInt8(AF_INET) {
                let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                if mask == 0xFFFF_FFFF { continue }
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let octets = String(cString: host).split(separator: ".")
            guard octets.count == 4 else { continue }
            let prefix = octets[0..<3].joined(separator: ".")
            if !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        return prefixes
    }

    /// Asks each address for its gestalt, keeping up to `concurrency` requests in flight.
    /// Runs on the main queue, where the gestalt completions arrive.
    static func describe(_ addresses: [String], timeout: TimeInterval, concurrency: Int,
                         completion: @escaping ([TTModeTwinklyDevice]) -> Void) {
        if addresses.isEmpty {
            completion([])
            return
        }
        var queue = addresses
        var found: [TTModeTwinklyDevice] = []
        var outstanding = 0

        func pump() {
            while outstanding < concurrency && !queue.isEmpty {
                let address = queue.removeFirst()
                outstanding += 1
                TTModeTwinklyDevice.fetchGestalt(at: address, timeout: timeout) { gestalt, _ in
                    outstanding -= 1
                    if let device = TTModeTwinklyDevice(gestalt: gestalt, ipAddress: address),
                       !found.contains(where: { $0.identifier == device.identifier }) {
                        found.append(device)
                    }
                    if queue.isEmpty && outstanding == 0 {
                        completion(found)
                        return
                    }
                    pump()
                }
            }
        }
        pump()
    }

    /// Checks the known addresses, then every other address on the local networks.
    /// `subnetPrefixes` defaults to the Wi-Fi networks this device is on.
    static func discover(knownAddresses: [String], subnetPrefixes: [String]? = nil,
                         completion: @escaping ([TTModeTwinklyDevice]) -> Void) {
        var known: [String] = []
        for address in knownAddresses where !known.contains(address) { known.append(address) }

        describe(known, timeout: knownTimeout, concurrency: 8) { knownDevices in
            var scan: [String] = []
            for prefix in subnetPrefixes ?? localSubnetPrefixes() {
                for host in 1...254 {
                    let address = "\(prefix).\(host)"
                    if !known.contains(address) { scan.append(address) }
                }
            }
            print(" ---> Twinkly scanning \(scan.count) addresses")
            describe(scan, timeout: scanTimeout, concurrency: scanConcurrency) { scanned in
                var merged = knownDevices
                for device in scanned where !merged.contains(where: { $0.identifier == device.identifier }) {
                    merged.append(device)
                }
                completion(merged)
            }
        }
    }
}
