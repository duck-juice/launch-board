import SwiftUI
import ServiceManagement
import LaunchBoardCore

/// What only this Mac can say about itself, read once when its server information is shown: whether the collector is registered as a login
/// item, whether the Mac logs in by itself and when it last started. Read only; nothing here changes a setting.
struct LocalSystemSnapshot: Equatable, Sendable {
    var registration: String?
    var autoLogin: AutoLoginStatus?
    var bootTime: Date?

    /// Reads the three facts off the main actor; a fact the system does not give stays nil (shown as "—" or "확인 불가", never as "off").
    static func read() async -> LocalSystemSnapshot {
        await Task.detached(priority: .utility) {
            LocalSystemSnapshot(registration: LoginItemStatus(LoginItemKind.collector.service.status).title, autoLogin: SystemFacts.autoLogin(), bootTime: SystemFacts.bootTime())
        }.value
    }
}

extension BoardModel {
    /// The facts the inspector shows for one server. Remote servers give what their hello and snapshot carry; everything that only this Mac
    /// can read comes from `system` (nil until it has been read) and stays unknown for a remote one.
    func serverInfoFacts(for id: UUID, system: LocalSystemSnapshot?) -> ServerInfoFacts {
        func counts(_ rows: [BoardRow]) -> (count: Int, origins: [ServiceSourceKind: Int]) {
            (rows.count, Dictionary(grouping: rows, by: { $0.provenance.kind }).mapValues(\.count))
        }
        if id == Self.localDescriptorID {
            var facts = ServerInfoFacts(isLocal: true)
            let hello = demo ? DemoData.localHello() : localHello
            facts.collectorVersion = hello?.collector.version
            facts.collectorStartedAt = hello?.collector.startedAt
            facts.registration = system?.registration
            facts.autoLogin = system?.autoLogin
            facts.bootTime = system?.bootTime
            facts.lastObservedAt = demo ? lastRefresh : (localClock?.observedLocal() ?? lastRefresh)
            facts.observationCurrent = localCurrent
            // A collector that is down is measured at its last observation, not at "now".
            facts.uptimeAsOf = facts.lastObservedAt
            // Counts exist only once this Mac has been observed successfully. A first observation that failed is not "0 services":
            // `localLoading` is false then too, but there is no `lastRefresh`.
            if lastRefresh != nil {
                let summary = counts(localRows)
                facts.serviceCount = summary.count
                facts.originCounts = summary.origins
            }
            return facts
        }
        guard let remote = remote(id) else { return ServerInfoFacts(isLocal: false) }
        return remoteServerInfoFacts(remote)
    }

    /// What a remote server's hello and snapshot give.
    func remoteServerInfoFacts(_ remote: RemoteServer) -> ServerInfoFacts {
        var facts = ServerInfoFacts(isLocal: false)
        facts.collectorVersion = remote.hello?.collector.version
        facts.collectorStartedAt = remote.hello?.collector.startedAt
        facts.lastObservedAt = remote.observedLocal
        facts.observationCurrent = remote.health == .ok
        // The collector's start time is on the server's clock, so the uptime of a server that is not current is measured at the server-clock
        // time of its last *successful observation* (`observedAt`) and stays there. Not at the snapshot's `generatedAt`: while collection
        // fails the collector still generates new snapshots, and an uptime measured at those would go on counting under "지난 관측".
        facts.uptimeAsOf = remote.snapshot?.observedAt
        // A server whose identity is not confirmed shows no rows, so it has no count: that is not zero services.
        if remote.health.showsRows, remote.snapshot != nil {
            let rows = remoteRows(remote)
            facts.serviceCount = rows.count
            facts.originCounts = Dictionary(grouping: rows, by: { $0.provenance.kind }).mapValues(\.count)
        }
        return facts
    }

    /// "Now" for the uptime of a server: the remote's own clock as far as the feed knows it, so a Mac whose clock is off does not show a
    /// negative or inflated uptime; this Mac's clock otherwise.
    func serverInfoNow(for id: UUID) -> Date {
        guard id != Self.localDescriptorID, let clock = remote(id)?.clock else { return Date() }
        return clock.serverNow()
    }
}

/// The inspector's information tab while a server is selected: its name and connection, then the facts of `ServerInfo`. Read only.
struct ServerInfoView: View {
    @ObservedObject var model: BoardModel
    let server: ServerRef
    @State private var system: LocalSystemSnapshot?

    private var health: ServerHealth? {
        if server.isLocal { return model.mode == .collector ? model.localHealth : nil }
        return model.remote(server.descriptorID)?.health
    }

    var body: some View {
        let lines = ServerInfo.lines(model.serverInfoFacts(for: server.descriptorID, system: system), now: model.serverInfoNow(for: server.descriptorID))
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Image(systemName: server.isLocal ? "desktopcomputer" : "server.rack").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(server.name).font(.title3.bold()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Label(subtitle, systemImage: server.isLocal ? "info.circle" : "network").font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            if let health, health != .ok {
                Banner(text: "\(health.title)" + (health.detail.map { " · \($0)" } ?? ""), kind: health.needsAttention ? .warning : .info)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(lines) { line in
                        LabeledContent(line.label) { Text(line.value).textSelection(.enabled).multilineTextAlignment(.trailing) }
                        Divider()
                    }
                    Text(footnote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout).labeledContentStyle(BoardValueStyle())
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(server.name) 서버 정보")
        .task(id: server.descriptorID) {
            system = nil
            guard server.isLocal else { return }
            system = model.demo ? DemoData.localSystem() : await LocalSystemSnapshot.read()
        }
    }

    private var subtitle: String {
        if server.isLocal { return "이 Mac · 서버 정보" }
        return "\(server.host ?? "원격 Mac") · 서버 정보"
    }

    private var footnote: String {
        server.isLocal
            ? "읽기 전용입니다. 가동 시작·연속 가동은 백그라운드 수집기 기준이고, 자동 로그인과 마지막 재부팅은 이 Mac의 시스템 값입니다. ‘확인 불가’는 시스템이 값을 알려 주지 않았다는 뜻이며 꺼짐이 아닙니다."
            : "읽기 전용입니다. 원격 서버의 수집기가 보낸 값만 표시하며 ‘—’는 서버가 알려 주지 않은 값입니다. 서버를 제어하지 않습니다."
    }
}
