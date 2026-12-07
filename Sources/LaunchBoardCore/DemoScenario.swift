import Foundation

/// Which invented data set the demo mode shows. `sample` is the original `dev.example.*` board that tests and QA scripts depend on; `ops` is
/// the set for the demo video, with names of real kinds of tools (oMLX, iperf3, a Slack gateway) on invented hosts. Chosen only by the DEBUG
/// launch option `--demo --demo-set ops`; everything else, Release included, shows `sample`.
public enum DemoScenario: String, CaseIterable, Sendable {
    case sample, ops
}
