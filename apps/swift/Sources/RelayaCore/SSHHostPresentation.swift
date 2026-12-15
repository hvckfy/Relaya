import Foundation
import Network

public enum SSHHostPresentation {
    public static func actionHost(_ alias: String?, in rawHosts: [SSHHost]) -> SSHHost? {
        rawHosts.first { $0.alias == alias }
    }

    public static func isAddress(_ alias: String) -> Bool {
        IPv4Address(alias) != nil || IPv6Address(alias) != nil
    }

    public static func cards(_ hosts: [SSHHost], hiding hidden: Set<String>) -> [SSHHost] {
        var cards: [SSHHost] = []
        var positions: [String: Int] = [:]
        for host in hosts where !hidden.contains(host.alias) {
            if let i = positions[host.alias] {
                if cards[i].hostName == nil, host.hostName != nil { cards[i] = host }
            } else {
                positions[host.alias] = cards.count
                cards.append(host)
            }
        }
        return cards
    }

    public static func hidden(in defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: "hiddenSSHAddressCards") ?? [])
    }

    public static func saveHidden(_ aliases: Set<String>, in defaults: UserDefaults = .standard) {
        defaults.set(aliases.filter(isAddress).sorted(), forKey: "hiddenSSHAddressCards")
    }
}
