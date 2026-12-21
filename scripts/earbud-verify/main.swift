import Foundation
for (name, stem) in [("AirPods Pro", "airpods.pro"), ("AirPods 3", "airpod.gen3"),
                     ("AirPods 4", "airpods.gen4"), ("AirPods", "airpod"),
                     ("Beats Fit Pro", "beats.fitpro"), ("Beats Studio Buds +", "beats.studiobuds.plus"),
                     ("Beats Solo Buds", "beats.solobuds"), ("Powerbeats Pro 2", "beats.powerbeats.pro.2")] {
    let model = EarbudIcon(name)!
    precondition(model.symbol(.automatic) { _ in true } == model.pair)
    for side in [EarbudIcon.Side.left, .right] {
        let expected = stem + "." + side.rawValue
        precondition(model.symbol(side) { _ in true } == expected)
        precondition(EarbudIcon(name + " (" + side.rawValue + ")")!.symbol(.automatic) { _ in true } == expected)
    }
}
precondition(EarbudIcon("AirPods Max") == nil)
precondition(EarbudIcon("Beats Studio Pro") == nil)
precondition(EarbudIcon("AirPods Pro (R)")!.symbol(.automatic) { $0 == "airpodpro.right" } == "airpodpro.right")
print("Earbud symbol checks passed")
