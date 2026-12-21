import Foundation

struct EarbudIcon {
    enum Side: String, CaseIterable { case automatic, left, right, both }

    let pair: String
    let single: String
    let reported: Side

    init?(_ name: String) {
        let n = name.lowercased()
        if n.contains("airpods max") { return nil }
        if n.contains("airpods pro") {
            pair = n.contains("airpods pro 3") ? "airpods.pro.gen3" : "airpods.pro"
        } else if n.contains("airpods") {
            pair = n.contains("airpods 4") ? "airpods.gen4" : n.contains("airpods 3") ? "airpods.gen3" : "airpods"
        } else if n.contains("powerbeats pro") {
            pair = n.contains("powerbeats pro 2") ? "beats.powerbeats.pro.2" : "beats.powerbeats.pro"
        } else if n.contains("beats fit pro") { pair = "beats.fitpro" }
        else if n.contains("beats studio buds") {
            pair = n.contains("+") || n.contains("plus") ? "beats.studiobuds.plus" : "beats.studiobuds"
        } else if n.contains("beats solo buds") { pair = "beats.solobuds" }
        else { return nil }
        switch pair {
        case "airpods": single = "airpod"
        case "airpods.gen3": single = "airpod.gen3"
        default: single = pair
        }
        // A stereo route, a mono accessibility mix and a motion sensor's
        // location convey no information about how many buds are worn.
        let words = n.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.last == "left" || n.hasSuffix("(l)") { reported = .left }
        else if words.last == "right" || n.hasSuffix("(r)") { reported = .right }
        else { reported = .both }
    }

    func symbol(_ preference: Side, available: (String) -> Bool) -> String {
        let side = preference == .automatic ? reported : preference
        let air = pair.hasPrefix("air")
        var candidates: [String] = []
        if side != .both {
            candidates.append(single + "." + side.rawValue)
            if pair.hasPrefix("airpods.pro") { candidates.append("airpodpro." + side.rawValue) }
            candidates.append("airpod." + side.rawValue)
        }
        candidates += [pair, air ? "airpods" : "beats.earphones"]
        return candidates.first(where: available) ?? "headphones"
    }
}
