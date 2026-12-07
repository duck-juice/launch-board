import Foundation
import LaunchBoardCore

// What the board gives the setup assistant (D-0025) and the one way the assistant changes it: through the person's choice in the sheet,
// by `applySetupChange`, which is the same single `ServiceCollectionStore.change` the context menu uses. Neither the model nor the
// controller's own run ever calls it.

/// What the sheet saves, in one change.
struct SetupChange: Equatable {
    /// Marked as mine (and, being marked, no longer dismissed).
    var add: Set<String> = []
    /// "다음에 묻지 않기".
    var dismiss: Set<String> = []
    /// Brought back from "건너뜀" without marking.
    var revive: Set<String> = []
    var isEmpty: Bool { add.isEmpty && dismiss.isEmpty && revive.isEmpty }
}

extension BoardRow {
    /// The row as the setup sheet sees it. The definition path is kept only for this Mac's rows, and stays in the app.
    var setupCandidate: SetupCandidate {
        let ports: [Int]?
        if service.observed, service.runtime?.pid != nil, let listeners = service.tcpListeners { ports = Set(listeners.map(\.port)).sorted() } else { ports = nil }
        return SetupCandidate(key: ServiceCollections.key(self), label: service.label, name: service.name, domain: service.domain, serverName: server.name,
                              isLocalServer: server.isLocal, kind: provenance.kind, homebrew: provenance.homebrew, appName: provenance.appName,
                              evidence: provenance.evidence, state: service.state, termination: service.runtime?.termination, hasPID: service.runtime?.pid != nil,
                              ports: ports, current: current, definitionPath: server.isLocal ? service.path : nil)
    }
}

extension BoardModel {
    /// Every service of the current server scope, for the sheet to choose from (`SetupCandidates.select` takes out what it does not offer).
    var setupRows: [SetupCandidate] { scopedRows.map(\.setupCandidate) }

    /// Whether each server of the current scope was observed, so the sheet can tell "nothing more to find" from "could not look".
    var setupObservation: SetupObservation {
        func local() -> SetupObservation.Source {
            let name = localRef.name
            if demo { return SetupObservation.Source(name: name, status: .fresh) }
            if localLoading { return SetupObservation.Source(name: name, status: .loading) }
            switch mode {
            case .collector:
                if localHealth == .ok { return SetupObservation.Source(name: name, status: .fresh) }
                return SetupObservation.Source(name: name, status: localSnapshot != nil ? .lastObservation(localHealth.title) : .unavailable(localHealth.title))
            case .localOnly:
                guard error != nil else { return SetupObservation.Source(name: name, status: .fresh) }
                let text = "서비스 상태를 읽지 못했습니다"
                return SetupObservation.Source(name: name, status: lastRefresh != nil ? .lastObservation(text) : .unavailable(text))
            case .demo: return SetupObservation.Source(name: name, status: .fresh)
            case nil: return SetupObservation.Source(name: name, status: .loading)
            }
        }
        func remote(_ server: RemoteServer) -> SetupObservation.Source {
            let name = server.descriptor.name
            if server.health == .ok { return SetupObservation.Source(name: name, status: .fresh) }
            let title = server.health.title
            return SetupObservation.Source(name: name, status: server.health.showsRows && server.snapshot != nil ? .lastObservation(title) : .unavailable(title))
        }
        switch scope {
        case .all: return SetupObservation.summarize([local()] + remotes.map(remote))
        case let .server(id):
            if id == Self.localDescriptorID { return SetupObservation.summarize([local()]) }
            return SetupObservation.summarize(self.remote(id).map { [remote($0)] } ?? [])
        }
    }

    /// Saves the sheet's choice in one change, or returns the sentence that says why not. In a live board the file is read again first, so a
    /// change made elsewhere since the last refresh (the CLI, the collector, another window) is merged, not refused as stale; the edit only
    /// adds and removes the given keys, so it cannot undo anything else.
    func applySetupChange(_ change: SetupChange) -> String? {
        guard !change.isEmpty else { return nil }
        reloadCollections()
        let saved = editCollections {
            $0.mine.formUnion(change.add)
            $0.dismissed.subtract(change.add)
            $0.dismissed.subtract(change.revive)
            $0.dismissed.formUnion(change.dismiss)
            // A service that is mine is never offered, so it cannot also be "skipped".
            $0.dismissed.subtract($0.mine)
        }
        return saved ? nil : (collectionError ?? "내 서비스 목록을 저장하지 못했습니다.")
    }
}
