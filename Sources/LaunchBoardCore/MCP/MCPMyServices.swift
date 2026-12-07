import Foundation

/// ‘내 서비스’ tools (D-0036): list, add and remove this Mac's services in the same `groups.json` that the app and the collector use
/// (`ServiceCollectionStore.url(root:)` of the collector data root), through the store's lock and revision.
///
/// This is display metadata — nothing is started, stopped, loaded or changed in launchd — so the tools do not need ‘MCP 제어 허용’ and are
/// always available. Remote services are refused: remote Macs stay read-only. Every add/remove request, refusal and result is recorded in
/// `mcp-events.jsonl`, which the app shows in its event history as ‘MCP · …’.
extension LaunchBoardTools {
    static let myServicesNote = "Only this Mac's services (server \"local\"); remote Macs stay read-only and are refused. This changes only which services Launch Board shows under '내 서비스' (My Services) and its groups: nothing is started, stopped or changed in launchd, so it does not need 'Allow MCP control'. The list is the same file the Launch Board app and collector use; a running app shows the change within about 10 seconds. Every request, refusal and result is recorded in Launch Board's event history with source MCP; if the record cannot be written, nothing is changed. Pass expected_revision (from list_my_services) to refuse the change when the list was edited in between."
    static let myServiceIDProperty: JSONValue = ["type": "string", "minLength": 3, "maxLength": 2_100,
                                                 "description": "Service ID on this Mac as domain/label (gui/501/com.example.agent) or as stored in the list (local|gui/501/com.example.agent). Give service_id or label, not both."]
    static let myLabelProperty: JSONValue = ["type": "string", "minLength": 1, "maxLength": .int(Int64(MonitorProtocol.maxFieldLength)),
                                             "description": "launchd Label instead of service_id. It must name exactly one service; otherwise use service_id."]
    static let revisionProperty: JSONValue = ["type": "string", "minLength": 64, "maxLength": 64, "description": "revision from list_my_services; the change is refused if the list changed since."]
    static let localOnlyServerProperty: JSONValue = ["type": "string", "enum": ["local"], "description": "Only \"local\" (this Mac). Remote servers are refused."]

    static let myServicesDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(name: "list_my_services", title: "List my services",
                          description: "Lists the services the person marked as '내 서비스' (My Services) in Launch Board and the person's groups with their members, plus the list's revision for add_my_service/remove_my_service. Entries are service keys: local|domain/label for this Mac, <serverID>|domain/label for a remote Mac (shown with the configured server name when known). It does not observe the services; use list_services or get_service for their state.",
                          inputSchema: schema([:]), readOnly: true),
        MCPToolDefinition(name: "add_my_service", title: "Add to my services",
                          description: "Adds one service of this Mac to '내 서비스' and, with group, also to that group (created when no group has that name, compared without case). Adding a service that is already there changes nothing. By default the service must be in the collector's latest observation of this Mac; allow_unobserved: true accepts a well-formed service_id that is not observed (for example a LaunchAgent not installed yet) and says so in the result. " + myServicesNote,
                          inputSchema: schema(["service_id": myServiceIDProperty, "label": myLabelProperty, "server": localOnlyServerProperty,
                                               "group": ["type": "string", "minLength": 1, "maxLength": 60, "description": "Group name (1–60 characters)."],
                                               "allow_unobserved": ["type": "boolean", "description": "Accept a service_id that is not in the latest observation. Default false."],
                                               "expected_revision": revisionProperty]),
                          readOnly: false, destructive: false, idempotent: true),
        MCPToolDefinition(name: "remove_my_service", title: "Remove from my services",
                          description: "Without group: takes one service of this Mac out of '내 서비스' (its group memberships stay, as in the app's '내 서비스에서 제거'). With group: takes it out of that group only and leaves '내 서비스' as it is. Groups themselves are never deleted. Removing a service that is not there changes nothing. The service does not have to be observed. " + myServicesNote,
                          inputSchema: schema(["service_id": myServiceIDProperty, "label": myLabelProperty, "server": localOnlyServerProperty,
                                               "group": ["type": "string", "minLength": 1, "maxLength": 60, "description": "Name of an existing group to take the service out of."],
                                               "expected_revision": revisionProperty]),
                          readOnly: false, destructive: true, idempotent: true),
    ]

    /// A refusal with its error code; nothing was changed.
    struct MyServiceRefusal: Error { let code: String; let message: String; var extra: [String: JSONValue] = [:] }

    /// One service of this Mac. `key` is the form stored in `mine` and group members.
    struct MyServiceTarget: Hashable {
        let domain: String
        let label: String
        var serviceID: String { domain + "/" + label }
        var key: String { LaunchBoardTools.localName + "|" + serviceID }
    }

    struct MyServiceRequest {
        var target: MyServiceTarget?
        var label: String?
        var group: String?
        var allowUnobserved = false
        var expectedRevision: String?
    }

    static let remoteRefusal = "원격 Mac의 서비스는 MCP로 ‘내 서비스’에 넣거나 빼지 않습니다(원격 서버는 읽기 전용). 이 Mac(local) 서비스만 지원합니다."

    /// service_id as domain/label, or as a stored key `local|domain/label`. A key of another server is a remote service and is refused.
    /// A `|` after a `/` belongs to the label, not to a key prefix.
    static func myServiceTarget(_ text: String) throws -> MyServiceTarget {
        var id = text
        if let bar = text.firstIndex(of: "|"), !text[..<bar].contains("/") {
            guard text[..<bar] == Substring(localName) else { throw MyServiceRefusal(code: "remote_not_allowed", message: remoteRefusal) }
            id = String(text[text.index(after: bar)...])
        }
        guard let key = ServiceKey(serverID: ServerID(UUID()), serviceID: id), key.domain.utf8.count <= MonitorProtocol.maxFieldLength, key.label.utf8.count <= MonitorProtocol.maxFieldLength else {
            throw MyServiceRefusal(code: "invalid_argument", message: "service_id 형식이 올바르지 않습니다. 예: gui/501/com.example.agent 또는 local|gui/501/com.example.agent")
        }
        return MyServiceTarget(domain: key.domain, label: key.label)
    }

    static func myServiceRequest(_ tool: String, _ arguments: [String: JSONValue]) throws -> MyServiceRequest {
        do {
            try unknownArgument(tool, arguments)
            if let server = try string(arguments, "server", maxLength: 256), server != localName { throw MyServiceRefusal(code: "remote_not_allowed", message: remoteRefusal) }
            var request = MyServiceRequest()
            let id = try string(arguments, "service_id", maxLength: 2_100)
            let label = try string(arguments, "label", maxLength: MonitorProtocol.maxFieldLength)
            switch (id, label) {
            case (nil, nil): throw ArgumentError("service_id 또는 label이 필요합니다.")
            case (.some, .some): throw ArgumentError("service_id와 label 중 하나만 주세요.")
            case let (id?, nil): request.target = try myServiceTarget(id)
            case let (nil, label?):
                guard !label.isEmpty else { throw ArgumentError("label이 비어 있습니다.") }
                request.label = label
            }
            if let group = try string(arguments, "group", maxLength: 256) {
                let name = group.trimmingCharacters(in: .whitespacesAndNewlines)
                // The app's own rule for group names (1–60 characters, no control characters).
                var probe = ServiceCollections()
                do { try probe.saveGroup(id: nil, name: name) } catch { throw ArgumentError((error as? LocalizedError)?.errorDescription ?? "그룹 이름이 올바르지 않습니다.") }
                request.group = name
            }
            if let value = arguments["allow_unobserved"], value != .null {
                guard let flag = value.bool else { throw ArgumentError("allow_unobserved는 true 또는 false입니다.") }
                request.allowUnobserved = flag
            }
            if let revision = try string(arguments, "expected_revision", maxLength: 64) {
                guard revision.utf8.count == 64, revision.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw ArgumentError("expected_revision은 list_my_services가 돌려준 64자리 revision이어야 합니다.") }
                request.expectedRevision = revision
            }
            return request
        } catch let error as ArgumentError {
            throw MyServiceRefusal(code: "invalid_argument", message: error.message)
        }
    }

    // MARK: Records

    /// The request is recorded before anything else (like control); without a record nothing is changed.
    func recordMyServiceRequest(tool: String, what: String, arguments: [String: JSONValue], client: String?) -> MCPToolResult? {
        let raw = arguments["service_id"]?.string ?? arguments["label"]?.string.map { "label " + $0 }
        let shown = raw.map { String(String.UnicodeScalarView($0.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).prefix(200)) }
        let parsed = (arguments["service_id"]?.string).flatMap { try? Self.myServiceTarget($0) }?.serviceID
        do {
            try environment.record(MCPAuditEntry(tool: tool, serviceID: parsed, outcome: .requested,
                                                 text: "\(what) 요청" + (parsed == nil ? " · 대상 \(shown.map { "‘\($0)’" } ?? "없음")" : ""), client: client))
            return nil
        } catch {
            return .failure("MCP 기록을 남길 수 없어 \(what) 요청을 거부했습니다. 아무것도 바꾸지 않았습니다. \((error as? LocalizedError)?.errorDescription ?? "")",
                            code: "record_unavailable", extra: ["changed": false])
        }
    }
    func refuse(tool: String, what: String, serviceID: String?, _ refusal: MyServiceRefusal, client: String?) -> MCPToolResult {
        var extra = refusal.extra
        extra["changed"] = false
        if let serviceID { extra["serviceID"] = .string(serviceID) }
        return refuse(tool: tool, serviceID: serviceID, message: "\(what) 요청을 거부했습니다. 아무것도 바꾸지 않았습니다. \(refusal.message)", code: refusal.code, client: client, extra: extra)
    }

    /// Store errors as refusals. A revision conflict carries the current revision so the caller can re-read and decide.
    func storeRefusal(_ error: Error, store: ServiceCollectionStore) -> MyServiceRefusal {
        if let refusal = error as? MyServiceRefusal { return refusal }
        if let argument = error as? ArgumentError { return MyServiceRefusal(code: "invalid_argument", message: argument.message) }
        let message = (error as? LocalizedError)?.errorDescription ?? "‘내 서비스’ 파일을 저장하지 못했습니다."
        switch message {
        case ServiceCollectionStore.conflictMessage:
            return MyServiceRefusal(code: "revision_conflict", message: "expected_revision 이후 ‘내 서비스’가 바뀌었습니다. list_my_services로 다시 읽은 뒤 요청하세요.",
                                    extra: ["currentRevision": .optional(try? store.loadSnapshot().revision)])
        case ServiceCollectionStore.busyMessage:
            return MyServiceRefusal(code: "busy", message: "다른 곳(앱·수집기)에서 ‘내 서비스’를 저장 중입니다. 잠시 뒤 다시 시도하세요.")
        default:
            return MyServiceRefusal(code: "store_unavailable", message: message)
        }
    }

    // MARK: Observation

    /// The local collector's latest observation, within its own call budget.
    func localObservation() -> Result<(services: [ServiceSnapshot], stale: Bool), ObservationFailure> {
        let budget = CallBudget(seconds: callBudget)
        self.budget = budget
        defer { budget.finish(); self.budget = nil }
        switch observe(Target(key: Self.localName, descriptor: .local())) {
        case let .success(observation):
            defer { observation.connection.close() }
            return .success((observation.snapshot.services, observation.stale))
        case let .failure(failure): return .failure(failure)
        }
    }

    // MARK: JSON

    /// One stored key as JSON: server, service ID and label when it parses; the raw key always.
    func entryJSON(_ key: String, remoteNames: [String: String], mine: Set<String>? = nil) -> JSONValue {
        var value: [String: JSONValue] = ["key": .string(key)]
        if let bar = key.firstIndex(of: "|") {
            let owner = String(key[..<bar]), serviceID = String(key[key.index(after: bar)...])
            let parsed = ServiceKey(serverID: ServerID(UUID()), serviceID: serviceID)
            value["local"] = .bool(owner == Self.localName)
            value["server"] = owner == Self.localName ? .string(Self.localName) : .optional(remoteNames[owner])
            if owner != Self.localName { value["serverID"] = .string(owner) }
            value["serviceID"] = .string(serviceID)
            value["label"] = .optional(parsed?.label)
        }
        if let mine { value["inMine"] = .bool(mine.contains(key)) }
        return .object(value)
    }
    /// Configured remote servers by pinned server ID and descriptor ID (the two forms a remote key can carry).
    func remoteServerNames() -> [String: String] {
        var names: [String: String] = [:]
        for server in (try? environment.remoteServers()) ?? [] {
            names[server.id.uuidString] = server.name
            if let pinned = server.pinnedServerID { names[pinned.description] = server.name }
        }
        return names
    }
    func listState(_ value: ServiceCollections, revision: String) -> (json: [String: JSONValue], groupsHolding: (String) -> [String]) {
        let names = remoteServerNames()
        let json: [String: JSONValue] = [
            "revision": .string(revision), "mineCount": .int(Int64(value.mine.count)),
            "mine": .array(value.mine.sorted().map { entryJSON($0, remoteNames: names) }),
            "groups": .array(value.groups.map { group in
                ["id": .string(group.id.uuidString), "name": .string(group.name), "memberCount": .int(Int64(group.members.count)),
                 "members": .array(group.members.sorted().map { entryJSON($0, remoteNames: names, mine: value.mine) })]
            }),
            "dismissedCount": .int(Int64(value.dismissed.count)),
        ]
        return (json, { key in value.groups.filter { $0.members.contains(key) }.map(\.name) })
    }
    static let appReflectionNote = "Launch Board 앱이 켜져 있으면 10초 안에 다시 읽어 표시합니다."

    // MARK: list_my_services

    func listMyServices() -> MCPToolResult {
        guard let store = environment.collections else { return .failure("이 모드에서는 ‘내 서비스’ 파일을 쓰지 않습니다.", code: "store_unavailable") }
        let snapshot: (value: ServiceCollections, revision: String)
        do { snapshot = try store.loadSnapshot() }
        catch { return .failure((error as? LocalizedError)?.errorDescription ?? "‘내 서비스’ 파일을 읽지 못했습니다.", code: "store_unavailable") }
        let state = listState(snapshot.value, revision: snapshot.revision)
        var lines = ["내 서비스 \(snapshot.value.mine.count)개 · 그룹 \(snapshot.value.groups.count)개 · revision \(snapshot.revision.prefix(12))…"]
        lines += snapshot.value.mine.sorted().prefix(50).map { "- " + $0 }
        if snapshot.value.mine.count > 50 { lines.append("… 나머지 \(snapshot.value.mine.count - 50)개는 JSON 참조") }
        for group in snapshot.value.groups { lines.append("그룹 ‘\(group.name)’ \(group.members.count)개") }
        return MCPToolResult(summary: lines.joined(separator: "\n"), data: .object(state.json))
    }

    // MARK: add_my_service

    func addMyService(_ arguments: [String: JSONValue]) -> MCPToolResult {
        let tool = "add_my_service", what = "내 서비스 추가"
        let client = clientName()
        if let refused = recordMyServiceRequest(tool: tool, what: what, arguments: arguments, client: client) { return refused }
        let request: MyServiceRequest
        do { request = try Self.myServiceRequest(tool, arguments) }
        catch { return refuse(tool: tool, what: what, serviceID: nil, storeRefusalFallback(error), client: client) }
        guard let store = environment.collections else {
            return refuse(tool: tool, what: what, serviceID: request.target?.serviceID, MyServiceRefusal(code: "store_unavailable", message: "이 모드에서는 ‘내 서비스’ 파일을 쓰지 않습니다."), client: client)
        }

        // The service must be in the latest observation, unless the caller explicitly accepts one that is not (only by service_id).
        var target = request.target
        var observed: Bool?
        var stale = false
        if !(request.allowUnobserved && target != nil) {
            switch localObservation() {
            case let .success(observation):
                stale = observation.stale
                if let label = request.label {
                    let matches = observation.services.filter { $0.label == label }
                    guard matches.count == 1 else {
                        let refusal = matches.isEmpty
                            ? MyServiceRefusal(code: "not_observed", message: "이 Mac의 최근 관측에 label ‘\(label)’이(가) 없습니다. list_services로 확인하거나, 아직 설치 전이라면 service_id와 allow_unobserved: true로 요청하세요.")
                            : MyServiceRefusal(code: "ambiguous", message: "label ‘\(label)’이(가) 여러 도메인에 있습니다. service_id로 지정하세요.",
                                               extra: ["candidates": .array(matches.map { .string($0.serviceID) }.sorted { ($0.string ?? "") < ($1.string ?? "") })])
                        return refuse(tool: tool, what: what, serviceID: nil, refusal, client: client)
                    }
                    target = MyServiceTarget(domain: matches[0].domain, label: matches[0].label)
                }
                observed = observation.services.contains { $0.serviceID == target?.serviceID }
                if observed == false, !request.allowUnobserved {
                    return refuse(tool: tool, what: what, serviceID: target?.serviceID,
                                  MyServiceRefusal(code: "not_observed", message: "이 Mac의 최근 관측에 \(target?.serviceID ?? "")이(가) 없습니다. list_services로 ID를 확인하거나, 아직 설치 전이라면 allow_unobserved: true로 다시 요청하세요."),
                                  client: client)
                }
            case let .failure(failure):
                return refuse(tool: tool, what: what, serviceID: target?.serviceID,
                              MyServiceRefusal(code: "observation_unavailable", message: "이 Mac의 수집기 관측을 확인하지 못했습니다(\(failure.message)). 수집기를 확인하거나, service_id와 allow_unobserved: true로 요청하세요."),
                              client: client)
            }
        }
        guard let target else { return refuse(tool: tool, what: what, serviceID: nil, MyServiceRefusal(code: "invalid_argument", message: "대상 서비스를 정하지 못했습니다."), client: client) }

        var group: (id: UUID, name: String, created: Bool)?
        let saved: (value: ServiceCollections, revision: String, written: Bool)
        do {
            saved = try store.changeIfNeeded(expectedRevision: request.expectedRevision) { value in
                value.mine.insert(target.key)
                // Like the setup assistant: a service added to the list is no longer one it was told not to offer.
                value.dismissed.remove(target.key)
                guard let name = request.group else { return }
                if let index = value.groups.firstIndex(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
                    value.groups[index].members.insert(target.key)
                    group = (value.groups[index].id, value.groups[index].name, false)
                } else {
                    try value.saveGroup(id: nil, name: name)
                    value.groups[value.groups.count - 1].members.insert(target.key)
                    group = (value.groups[value.groups.count - 1].id, value.groups[value.groups.count - 1].name, true)
                }
            }
        } catch {
            return refuse(tool: tool, what: what, serviceID: target.serviceID, storeRefusal(error, store: store), client: client)
        }

        var details: [String] = []
        if let group { details.append("그룹 ‘\(group.name)’" + (group.created ? "(새로 만듦)" : "")) }
        if observed == nil { details.append("관측 확인 생략(allow_unobserved)") } else if observed == false { details.append("최근 관측에 없음(allow_unobserved)") }
        if stale { details.append("주의: 수집기 관측이 최신이 아님") }
        let text = (saved.written ? "내 서비스에 추가" : "이미 내 서비스에 있음 · 변경 없음") + details.map { " · " + $0 }.joined()
        var data = listState(saved.value, revision: saved.revision).json
        data["changed"] = .bool(saved.written)
        data["serviceID"] = .string(target.serviceID)
        data["key"] = .string(target.key)
        data["server"] = .string(Self.localName)
        data["inMine"] = true
        data["observed"] = .optional(observed)
        if stale { data["observationStale"] = true }
        if let group { data["group"] = ["id": .string(group.id.uuidString), "name": .string(group.name), "created": .bool(group.created)] }
        var summary = "\(target.serviceID): \(text). \(Self.appReflectionNote)"
        do { try environment.record(MCPAuditEntry(tool: tool, serviceID: target.serviceID, outcome: saved.written ? .changed : .unchanged, text: text, client: client)) }
        catch {
            let problem = "결과 기록을 남기지 못했습니다: \((error as? LocalizedError)?.errorDescription ?? "")"
            data["recordError"] = .string(problem); summary += "\n주의: \(problem)"
        }
        return MCPToolResult(summary: summary, data: .object(data))
    }

    // MARK: remove_my_service

    func removeMyService(_ arguments: [String: JSONValue]) -> MCPToolResult {
        let tool = "remove_my_service", what = "내 서비스 제거"
        let client = clientName()
        if let refused = recordMyServiceRequest(tool: tool, what: what, arguments: arguments, client: client) { return refused }
        let request: MyServiceRequest
        do { request = try Self.myServiceRequest(tool, arguments) }
        catch { return refuse(tool: tool, what: what, serviceID: nil, storeRefusalFallback(error), client: client) }
        guard let store = environment.collections else {
            return refuse(tool: tool, what: what, serviceID: request.target?.serviceID, MyServiceRefusal(code: "store_unavailable", message: "이 모드에서는 ‘내 서비스’ 파일을 쓰지 않습니다."), client: client)
        }

        var target = request.target
        var groupName: String?
        let saved: (value: ServiceCollections, revision: String, written: Bool)
        do {
            saved = try store.changeIfNeeded(expectedRevision: request.expectedRevision) { value in
                // A label is looked up among this Mac's keys in the list itself, so a service that is gone can still be removed.
                if let label = request.label {
                    let keys = value.mine.union(value.groups.flatMap(\.members))
                    let matches = Set(keys.compactMap { key -> MyServiceTarget? in
                        guard let found = try? Self.myServiceTarget(key), key.hasPrefix(Self.localName + "|"), found.label == label else { return nil }
                        return found
                    })
                    guard matches.count <= 1 else {
                        throw MyServiceRefusal(code: "ambiguous", message: "label ‘\(label)’이(가) 여러 도메인으로 들어 있습니다. service_id로 지정하세요.",
                                               extra: ["candidates": .array(matches.map(\.serviceID).sorted().map(JSONValue.string))])
                    }
                    target = matches.first
                }
                if let name = request.group {
                    guard let index = value.groups.firstIndex(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                        throw MyServiceRefusal(code: "group_not_found", message: "그룹 ‘\(name)’이(가) 없습니다. list_my_services로 그룹 이름을 확인하세요.")
                    }
                    groupName = value.groups[index].name
                    if let target { value.groups[index].members.remove(target.key) }
                } else if let target {
                    value.mine.remove(target.key)
                }
            }
        } catch {
            return refuse(tool: tool, what: what, serviceID: target?.serviceID, storeRefusal(error, store: store), client: client)
        }

        let state = listState(saved.value, revision: saved.revision)
        let remaining = target.map { state.groupsHolding($0.key) } ?? []
        let place = groupName.map { "그룹 ‘\($0)’" } ?? "내 서비스"
        var text = saved.written ? "\(place)에서 제거" : "\(place)에 없음 · 변경 없음"
        if let target, groupName == nil, !remaining.isEmpty { text += " · 그룹 소속은 유지: " + remaining.map { "‘\($0)’" }.joined(separator: ", ") }
        var data = state.json
        data["changed"] = .bool(saved.written)
        data["serviceID"] = .optional(target?.serviceID)
        data["key"] = .optional(target?.key)
        data["server"] = .string(Self.localName)
        data["inMine"] = .bool(target.map { saved.value.mine.contains($0.key) } ?? false)
        data["groupsContaining"] = .array(remaining.map(JSONValue.string))
        if let groupName { data["group"] = ["name": .string(groupName)] }
        let subject = target?.serviceID ?? request.label.map { "label \($0)" } ?? ""
        var summary = "\(subject): \(text). \(Self.appReflectionNote)"
        do { try environment.record(MCPAuditEntry(tool: tool, serviceID: target?.serviceID, outcome: saved.written ? .changed : .unchanged, text: text, client: client)) }
        catch {
            let problem = "결과 기록을 남기지 못했습니다: \((error as? LocalizedError)?.errorDescription ?? "")"
            data["recordError"] = .string(problem); summary += "\n주의: \(problem)"
        }
        return MCPToolResult(summary: summary, data: .object(data))
    }

    func storeRefusalFallback(_ error: Error) -> MyServiceRefusal {
        if let refusal = error as? MyServiceRefusal { return refusal }
        if let argument = error as? ArgumentError { return MyServiceRefusal(code: "invalid_argument", message: argument.message) }
        return MyServiceRefusal(code: "invalid_argument", message: (error as? LocalizedError)?.errorDescription ?? "요청을 해석하지 못했습니다.")
    }
}
