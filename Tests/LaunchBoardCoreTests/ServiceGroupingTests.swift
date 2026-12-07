import XCTest
@testable import LaunchBoardCore

/// D-0026: one app's launchd services (or one of the person's groups) fold under a parent row. The rules are pure functions of the rows the
/// board shows, so they are checked here with synthetic rows and no UI.
final class ServiceGroupingTests: XCTestCase {
    let mini = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
    let studio = UUID(uuidString: "00000000-0000-4000-8000-0000000000A2")!

    func member(_ id: String, server: UUID? = nil, app: String? = nil, kind: ServiceSourceKind? = nil, state: RunState = .running, current: Bool = true,
                attention: Bool = false, cpu: Double? = 1, mean: Double? = 2, rss: Double? = 1_048_576, key: String? = nil) -> GroupingMember {
        GroupingMember(id: id, serverID: server ?? mini, memberKey: key ?? "\(server ?? mini)|\(id)", sourceKind: kind ?? (app == nil ? .launched : .appInstalled), appName: app,
                       state: state, current: current, needsAttention: attention, cpuInterval: cpu, cpuMean: mean, rssBytes: rss)
    }

    func group(_ name: String, _ members: [GroupingMember]) -> ServiceGroup {
        ServiceGroup(name: name, members: Set(members.map(\.memberKey)))
    }

    // MARK: App groups

    func testTwoRowsOfTheSameAppOnTheSameServerShareAParent() {
        let rows = [member("a1", app: "Sync Studio"), member("x"), member("a2", app: "Sync Studio")]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertEqual(plan.parents.count, 1)
        XCTAssertEqual(plan.parents[0].id, "app:\(mini.uuidString)|Sync Studio")
        XCTAssertEqual(plan.parents[0].title, "Sync Studio")
        XCTAssertEqual(plan.parents[0].memberIDs, ["a1", "a2"], "the rows keep the order they arrived in")
        XCTAssertEqual(plan.looseIDs, ["x"])
    }

    func testOneRowOfAnAppStaysAlone() {
        let plan = ServiceGrouping.plan([member("a1", app: "Sync Studio"), member("b1", app: "Backup")], groups: [])
        XCTAssertTrue(plan.parents.isEmpty, "a parent with one child folds nothing")
        XCTAssertEqual(plan.looseIDs, ["a1", "b1"])
    }

    func testTheSameAppOnTwoServersIsTwoParents() {
        let rows = [member("a1", server: mini, app: "Docker"), member("a2", server: mini, app: "Docker"),
                    member("b1", server: studio, app: "Docker"), member("b2", server: studio, app: "Docker"), member("b3", server: studio, app: "Docker")]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertEqual(Set(plan.parents.map(\.id)), ["app:\(mini.uuidString)|Docker", "app:\(studio.uuidString)|Docker"])
        XCTAssertEqual(plan.parents.first { $0.serverID == mini }?.memberIDs, ["a1", "a2"])
        XCTAssertEqual(plan.parents.first { $0.serverID == studio }?.memberIDs, ["b1", "b2", "b3"])
        XCTAssertTrue(plan.looseIDs.isEmpty)
    }

    func testOneRowOnEachOfTwoServersDoesNotMakeAParent() {
        let plan = ServiceGrouping.plan([member("a1", server: mini, app: "Docker"), member("b1", server: studio, app: "Docker")], groups: [])
        XCTAssertTrue(plan.parents.isEmpty, "the count is per server, not across servers")
    }

    func testOnlyAnInstalledAppsNameIsEvidence() {
        let rows = [member("p1", app: "Sync Studio", kind: .launched), member("p2", app: "Sync Studio", kind: .launched),
                    member("u1", app: "Sync Studio", kind: .unclassified), member("u2", app: "Sync Studio", kind: .unclassified),
                    member("m1", app: "Sync Studio", kind: .macOS), member("m2", app: "Sync Studio", kind: .macOS)]
        XCTAssertTrue(ServiceGrouping.plan(rows, groups: []).parents.isEmpty, "a name on a row that is not ‘앱이 설치함’ is not a reason to group")
    }

    func testAnInstalledRowWithoutANameNeverGroups() {
        let rows = [member("a1", kind: .appInstalled), member("a2", kind: .appInstalled), member("a3", app: "", kind: .appInstalled), member("a4", app: "  ", kind: .appInstalled)]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertTrue(plan.parents.isEmpty, "no name, no guess: services of one vendor folder are not assumed to belong together")
        XCTAssertEqual(plan.looseIDs, ["a1", "a2", "a3", "a4"])
    }

    func testAppNamesAreComparedExactly() {
        let plan = ServiceGrouping.plan([member("a1", app: "Sync Studio"), member("a2", app: "sync studio"), member("a3", app: "Sync Studio Helper")], groups: [])
        XCTAssertTrue(plan.parents.isEmpty, "no case folding or prefix matching: the name is what the origin decision already settled")
    }

    // MARK: Rule 3b — an unnamed installed row joins the app whose labels share its vendor prefix (persona round 1, item 4; D-0028)

    func lab(_ id: String, label: String, server: UUID? = nil, app: String? = nil, kind: ServiceSourceKind = .appInstalled) -> GroupingMember {
        var value = member(id, server: server, app: app, kind: kind)
        value.label = label
        return value
    }

    func testAnUnnamedInstalledRowJoinsTheAppWhoseLabelsShareItsVendorPrefix() {
        // Docker on a Mac: com.docker.helper has the app's name, com.docker.vmnetd (PrivilegedHelperTools) has none.
        let rows = [lab("helper", label: "com.docker.helper", app: "Docker"), lab("vmnetd", label: "com.docker.vmnetd")]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertEqual(plan.parents.count, 1)
        XCTAssertEqual(plan.parents[0].id, "app:\(mini.uuidString)|Docker")
        XCTAssertEqual(plan.parents[0].memberIDs, ["helper", "vmnetd"])
        XCTAssertEqual(plan.parents[0].adoptedPrefixes, ["com.docker"])
        XCTAssertEqual(plan.parents[0].adoptedMemberIDs, ["vmnetd"], "the parent remembers which rows came in by prefix, so the row can say why")
        XCTAssertTrue(plan.looseIDs.isEmpty)
    }

    func testANamedRowAloneStillFoldsWhenAPrefixRowJoinsIt() {
        let plan = ServiceGrouping.plan([lab("a", label: "com.docker.helper", app: "Docker"), lab("b", label: "com.docker.vmnetd"), lab("c", label: "com.docker.socket")], groups: [])
        XCTAssertEqual(plan.parents.map(\.memberIDs), [["a", "b", "c"]])
        XCTAssertEqual(plan.parents[0].adoptedMemberIDs, ["b", "c"])
    }

    func testAnUnnamedRowWithoutANamedNeighbourStaysAlone() {
        let plan = ServiceGrouping.plan([lab("v", label: "com.docker.vmnetd"), lab("w", label: "com.docker.socket")], groups: [])
        XCTAssertTrue(plan.parents.isEmpty, "two unnamed rows of one vendor are still no app: the name is the only evidence (D-0026)")
        XCTAssertEqual(plan.looseIDs, ["v", "w"])
    }

    func testThePrefixNeverCrossesServers() {
        let plan = ServiceGrouping.plan([lab("a", label: "com.docker.helper", server: mini, app: "Docker"), lab("a2", label: "com.docker.cli", server: mini, app: "Docker"),
                                         lab("b", label: "com.docker.vmnetd", server: studio)], groups: [])
        XCTAssertEqual(plan.parents.count, 1)
        XCTAssertEqual(plan.parents[0].memberIDs, ["a", "a2"])
        XCTAssertEqual(plan.looseIDs, ["b"])
    }

    func testSharedNamespacesAndShortLabelsAreNotAVendor() {
        // Review fix 4: vendors with many products (one installed product would adopt another product's unnamed helper) are no prefix either.
        for prefix in ["com.apple", "io.github", "com.github", "org.gnu", "com.microsoft", "com.adobe", "com.google"] {
            let plan = ServiceGrouping.plan([lab("a", label: "\(prefix).one.helper", app: "Some App"), lab("b", label: "\(prefix).two.daemon")], groups: [])
            XCTAssertTrue(plan.parents.isEmpty, "\(prefix) is a namespace many vendors share, so it says nothing about an app")
        }
        let short = ServiceGrouping.plan([lab("a", label: "docker", app: "Docker"), lab("b", label: "docker-vmnetd"), lab("c", label: "com.docker", app: "Docker"), lab("d", label: "com.docker")], groups: [])
        XCTAssertTrue(short.parents.filter { !$0.adoptedMemberIDs.isEmpty }.isEmpty, "fewer than three components is no reverse-DNS vendor prefix")
    }

    func testAPrefixSharedByTwoNamedAppsAdoptsNothing() {
        let rows = [lab("c1", label: "com.vendor.chrome.helper", app: "Vendor Browser"), lab("c2", label: "com.vendor.chrome.agent", app: "Vendor Browser"),
                    lab("u1", label: "com.vendor.keystone.agent", app: "Vendor Updater"), lab("u2", label: "com.vendor.keystone.xpc", app: "Vendor Updater"),
                    lab("x", label: "com.vendor.something")]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertEqual(plan.parents.count, 2, "the two named apps fold as before")
        XCTAssertTrue(plan.parents.allSatisfy { $0.adoptedMemberIDs.isEmpty })
        XCTAssertEqual(plan.looseIDs, ["x"], "com.vendor belongs to two apps here, so the unnamed row is not guessed into either")
    }

    func testOnlyInstalledRowsAreAdoptedAndAGroupTakesPrecedence() {
        let rows = [lab("a", label: "com.docker.helper", app: "Docker"), lab("l", label: "com.docker.launched", kind: .launched), lab("u", label: "com.docker.unknown", kind: .unclassified),
                    lab("v", label: "com.docker.vmnetd")]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertEqual(plan.parents.map(\.memberIDs), [["a", "v"]], "only an ‘앱이 설치함’ row can be an app's service")
        XCTAssertEqual(plan.looseIDs, ["l", "u"])
        let grouped = ServiceGrouping.plan(rows, groups: [group("작업", [rows[3]])])
        XCTAssertEqual(grouped.parents.first { $0.title == "작업" }?.memberIDs, ["v"])
        XCTAssertEqual(grouped.looseIDs, ["a", "l", "u"], "a row the person grouped is not adopted, and Docker alone does not fold")
    }

    // Codex round 1, Medium 1: the owner of a prefix is decided on every observed row of the server, not on the rows the list happens to show.

    func testAnotherAppOfThePrefixInAUserGroupStillBlocksAdoption() {
        let rows = [lab("a", label: "com.vendor.a", app: "App A"), lab("a2", label: "com.vendor.a2", app: "App A"),
                    lab("b", label: "com.vendor.b", app: "App B"), lab("h", label: "com.vendor.helper")]
        let plan = ServiceGrouping.plan(rows, groups: [group("작업", [rows[2]])])
        XCTAssertEqual(plan.parents.first { $0.title == "작업" }?.memberIDs, ["b"])
        XCTAssertEqual(plan.parents.first { $0.title == "App A" }?.memberIDs, ["a", "a2"], "App A folds its own rows")
        XCTAssertEqual(plan.looseIDs, ["h"], "com.vendor still belongs to two apps although App B is under a group, so the helper is not guessed into App A")
    }

    func testAnotherAppOfThePrefixHiddenByAFilterStillBlocksAdoption() {
        let shown = [lab("a", label: "com.vendor.a", app: "App A"), lab("a2", label: "com.vendor.a2", app: "App A"), lab("h", label: "com.vendor.helper")]
        let everything = shown + [lab("b", label: "com.vendor.b", app: "App B")]
        let plan = ServiceGrouping.plan(shown, groups: [], ownership: everything)
        XCTAssertEqual(plan.parents.map(\.memberIDs), [["a", "a2"]])
        XCTAssertEqual(plan.looseIDs, ["h"], "a search or filter that hides App B does not make App A the only app of com.vendor")
        let alone = ServiceGrouping.plan(shown, groups: [])
        XCTAssertEqual(alone.parents.map(\.memberIDs), [["a", "a2", "h"]], "without the wider view, the shown rows are all there is")
    }

    // Codex round 1, Low 1: every prefix that brought rows in is recorded, so the tooltip names the real ones.
    func testEveryAdoptingPrefixIsRecorded() {
        let rows = [lab("x", label: "com.alpha.main", app: "Dual"), lab("y", label: "io.beta.main", app: "Dual"),
                    lab("hx", label: "com.alpha.helper"), lab("hy", label: "io.beta.helper")]
        let plan = ServiceGrouping.plan(rows, groups: [])
        XCTAssertEqual(plan.parents.count, 1)
        XCTAssertEqual(plan.parents[0].memberIDs, ["x", "y", "hx", "hy"])
        XCTAssertEqual(plan.parents[0].adoptedPrefixes, ["com.alpha", "io.beta"], "in the order the adopted rows arrived, each prefix once")
        XCTAssertEqual(plan.parents[0].adoptedMemberIDs, ["hx", "hy"])
    }

    func testRowsWithoutALabelAreNotAdopted() {
        let plan = ServiceGrouping.plan([member("a1", app: "Docker"), member("a2", app: "Docker"), member("x", kind: .appInstalled)], groups: [])
        XCTAssertEqual(plan.parents.map(\.memberIDs), [["a1", "a2"]])
        XCTAssertEqual(plan.looseIDs, ["x"])
    }

    func testTheVendorPrefixIsTheFirstTwoComponents() {
        XCTAssertEqual(ServiceGrouping.vendorPrefix("com.docker.vmnetd"), "com.docker")
        XCTAssertEqual(ServiceGrouping.vendorPrefix("com.docker.helper.xpc"), "com.docker")
        XCTAssertNil(ServiceGrouping.vendorPrefix("com.docker"))
        XCTAssertNil(ServiceGrouping.vendorPrefix("docker"))
        XCTAssertNil(ServiceGrouping.vendorPrefix("com.apple.Safari.helper"))
        XCTAssertNil(ServiceGrouping.vendorPrefix("io.github.user.tool"))
        XCTAssertNil(ServiceGrouping.vendorPrefix("com.microsoft.OneDriveUpdaterDaemon"))
        XCTAssertNil(ServiceGrouping.vendorPrefix(""))
        XCTAssertNil(ServiceGrouping.vendorPrefix("com..helper"))
    }

    // MARK: Groups of the person

    func testAGroupTakesItsRowsBeforeTheAppRule() {
        let rows = [member("a1", app: "Sync Studio"), member("a2", app: "Sync Studio"), member("a3", app: "Sync Studio"), member("x")]
        let work = group("작업", [rows[0]])
        let plan = ServiceGrouping.plan(rows, groups: [work])
        XCTAssertEqual(plan.parents.map(\.id), ["ugroup:\(mini.uuidString)|\(work.id.uuidString)", "app:\(mini.uuidString)|Sync Studio"])
        XCTAssertEqual(plan.parents[0].memberIDs, ["a1"])
        XCTAssertEqual(plan.parents[1].memberIDs, ["a2", "a3"], "the app parent counts only the rows no group took")
        XCTAssertEqual(plan.looseIDs, ["x"])
    }

    func testWhenTheGroupLeavesOneAppRowThatRowIsAlone() {
        let rows = [member("a1", app: "Sync Studio"), member("a2", app: "Sync Studio")]
        let plan = ServiceGrouping.plan(rows, groups: [group("작업", [rows[0]])])
        XCTAssertEqual(plan.parents.map(\.memberIDs), [["a1"]])
        XCTAssertEqual(plan.looseIDs, ["a2"])
    }

    func testAGroupWithOneVisibleRowStillFolds() {
        let rows = [member("x"), member("y")]
        let plan = ServiceGrouping.plan(rows, groups: [group("한 개", [rows[1]])])
        XCTAssertEqual(plan.parents.count, 1)
        XCTAssertEqual(plan.parents[0].memberIDs, ["y"])
        XCTAssertEqual(plan.looseIDs, ["x"])
    }

    func testAGroupWithNoVisibleRowMakesNoParent() {
        let plan = ServiceGrouping.plan([member("x")], groups: [ServiceGroup(name: "비어 있음", members: ["somewhere|else"])])
        XCTAssertTrue(plan.parents.isEmpty)
    }

    func testAGroupSplitsPerServer() {
        let rows = [member("a", server: mini), member("b", server: studio), member("c", server: mini)]
        let shared = group("공용", rows)
        let plan = ServiceGrouping.plan(rows, groups: [shared])
        XCTAssertEqual(plan.parents.count, 2, "a parent has one server, so the same group on two servers is two parents")
        XCTAssertEqual(plan.parents.first { $0.serverID == mini }?.memberIDs, ["a", "c"])
        XCTAssertEqual(plan.parents.first { $0.serverID == studio }?.memberIDs, ["b"])
        XCTAssertEqual(Set(plan.parents.map(\.id)).count, 2)
    }

    func testARowInTwoGroupsShowsUnderBothAndIsCountedOnce() {
        let rows = [member("both"), member("one"), member("none")]
        let first = group("첫째", [rows[0], rows[1]]), second = group("둘째", [rows[0]])
        let plan = ServiceGrouping.plan(rows, groups: [first, second])
        XCTAssertEqual(plan.parents.count, 2)
        XCTAssertEqual(plan.parents.first { $0.title == "첫째" }?.memberIDs, ["both", "one"])
        XCTAssertEqual(plan.parents.first { $0.title == "둘째" }?.memberIDs, ["both"])
        XCTAssertEqual(plan.looseIDs, ["none"])
        XCTAssertEqual(plan.rowIDs, ["both", "one", "none"], "every row once, however many parents show it")
        XCTAssertEqual(plan.rowIDs.count, rows.count)
    }

    func testInsideOneGroupOnlyTheAppRuleApplies() {
        let rows = [member("a1", app: "Sync Studio"), member("a2", app: "Sync Studio"), member("x")]
        let work = group("작업", rows)
        let plan = ServiceGrouping.plan(rows, groups: [work], userGroups: false)
        XCTAssertEqual(plan.parents.map(\.id), ["app:\(mini.uuidString)|Sync Studio"], "a list that is already one group does not nest the group again")
        XCTAssertEqual(plan.looseIDs, ["x"])
    }

    // MARK: Whole plan

    func testEveryRowIsPlacedAndNothingIsInventedOrLost() {
        let rows = (0..<40).map { index -> GroupingMember in
            member("r\(index)", server: index % 3 == 0 ? studio : mini, app: index % 4 == 0 ? "App \(index % 8)" : nil)
        }
        let groups = [group("A", Array(rows[3..<9])), group("B", Array(rows[7..<13]))]
        let plan = ServiceGrouping.plan(rows, groups: groups)
        let placed = Set(plan.parents.flatMap(\.memberIDs)).union(plan.looseIDs)
        XCTAssertEqual(placed, Set(rows.map(\.id)))
        XCTAssertEqual(Set(plan.looseIDs).count, plan.looseIDs.count)
        XCTAssertTrue(Set(plan.looseIDs).isDisjoint(with: plan.parents.flatMap(\.memberIDs)), "a loose row is not also under a parent")
        XCTAssertEqual(Set(plan.parents.map(\.id)).count, plan.parents.count, "parent IDs are unique")
        XCTAssertEqual(plan.rowIDs.count, rows.count)
        for parent in plan.parents { XCTAssertFalse(parent.memberIDs.isEmpty); XCTAssertEqual(Set(parent.memberIDs).count, parent.memberIDs.count) }
    }

    func testNoRowsNoParents() {
        let plan = ServiceGrouping.plan([], groups: [ServiceGroup(name: "비어 있음")])
        XCTAssertTrue(plan.parents.isEmpty)
        XCTAssertTrue(plan.looseIDs.isEmpty)
    }

    // MARK: Summary

    func testSummaryCountsRunningOverAll() {
        let summary = GroupSummary([member("a"), member("b", state: .failed), member("c", state: .stopped)])
        XCTAssertEqual(summary.total, 3)
        XCTAssertEqual(summary.running, 1)
        XCTAssertEqual(summary.badge, "실행 1/3")
    }

    func testSummaryAllRunning() {
        XCTAssertEqual(GroupSummary([member("a"), member("b"), member("c")]).badge, "실행 3/3")
    }

    func testSummaryAllStopped() {
        let summary = GroupSummary([member("a", state: .stopped), member("b", state: .stopped)])
        XCTAssertEqual(summary.badge, "정지 2/2")
        XCTAssertEqual(GroupSummary([member("a", state: .stopped), member("b", state: .waiting)]).badge, "실행 0/2", "only when every row is unloaded is it ‘정지’")
    }

    func testSummaryAddsHowManyNeedAttention() {
        let summary = GroupSummary([member("a"), member("b", state: .failed, attention: true), member("c")])
        XCTAssertEqual(summary.attention, 1)
        XCTAssertEqual(summary.badge, "실행 2/3 · 주의 1")
    }

    func testAnUnknownRowMakesTheParentUnknownNotNormal() {
        let summary = GroupSummary([member("a"), member("b", state: .unknown), member("c")])
        XCTAssertEqual(summary.badge, "미확인 1/3", "never ‘실행 2/3’: one row's state is not known")
        XCTAssertEqual(summary.status, .unknown(1))
    }

    func testAStaleRowMakesTheParentStale() {
        let summary = GroupSummary([member("a"), member("b", current: false)])
        XCTAssertEqual(summary.badge, "지난 관측 1/2")
        XCTAssertEqual(summary.status, .stale(1))
        XCTAssertEqual(GroupSummary([member("a", current: false), member("b", current: false)]).badge, "지난 관측 2/2")
    }

    func testUnknownOutranksStale() {
        let summary = GroupSummary([member("a", state: .unknown, current: false), member("b", current: false), member("c", state: .unknown)])
        XCTAssertEqual(summary.status, .unknown(2))
        XCTAssertEqual(summary.badge, "미확인 2/3")
    }

    func testStaleStoppedRowsAreNotReportedAsStopped() {
        XCTAssertEqual(GroupSummary([member("a", state: .stopped, current: false), member("b", state: .stopped)]).badge, "지난 관측 1/2")
    }

    func testAttentionIsStillShownBesideAnUncertainState() {
        XCTAssertEqual(GroupSummary([member("a", state: .unknown), member("b", state: .failed, attention: true)]).badge, "미확인 1/2 · 주의 1")
    }

    func testTotalsNeedEveryValue() {
        let all = GroupSummary([member("a", cpu: 1.5, mean: 2, rss: 100), member("b", cpu: 2.5, mean: 3, rss: 200)])
        XCTAssertEqual(all.cpuInterval, 4)
        XCTAssertEqual(all.cpuMean, 5)
        XCTAssertEqual(all.rssBytes, 300)
        XCTAssertEqual([all.missingCPUInterval, all.missingCPUMean, all.missingMemory], [0, 0, 0])
    }

    func testOneMissingValueMakesTheTotalMissingNotAPartialSum() {
        let summary = GroupSummary([member("a", cpu: 1.5, mean: 2, rss: 100), member("b", cpu: nil, mean: 3, rss: nil), member("c", cpu: 2, mean: 3, rss: 100)])
        XCTAssertNil(summary.cpuInterval, "a sum of the rows that have a value would read as the app's whole load")
        XCTAssertEqual(summary.cpuMean, 8)
        XCTAssertNil(summary.rssBytes)
        XCTAssertEqual([summary.missingCPUInterval, summary.missingCPUMean, summary.missingMemory], [1, 0, 1])
    }

    func testMissingValuesAreCountedPerMetricNotAsOneNumber() {
        // First sample of a process: memory is known, CPU is not yet. Each total has its own count, so a tooltip can explain only what is missing.
        let summary = GroupSummary([member("a", cpu: nil, mean: nil, rss: 100), member("b", cpu: 1, mean: nil, rss: 100), member("c", cpu: 1, mean: 1, rss: 100)])
        XCTAssertEqual(summary.missingCPUInterval, 1)
        XCTAssertEqual(summary.missingCPUMean, 2)
        XCTAssertEqual(summary.missingMemory, 0)
        XCTAssertEqual(summary.rssBytes, 300, "the memory total is there, so nothing about memory is missing")
        XCTAssertNil(summary.cpuInterval)
        XCTAssertEqual(GroupSummary([member("a", cpu: .nan), member("b", cpu: 1)]).missingCPUInterval, 1, "not a number counts as missing")
    }

    func testANonFiniteValueIsMissingToo() {
        XCTAssertNil(GroupSummary([member("a", cpu: .nan), member("b", cpu: 1)]).cpuInterval)
        XCTAssertNil(GroupSummary([member("a", rss: .infinity), member("b", rss: 1)]).rssBytes)
    }

    func testAZeroIsAValueAndStaysInTheSum() {
        XCTAssertEqual(GroupSummary([member("a", cpu: 0), member("b", cpu: 0)]).cpuInterval, 0)
    }

    func testAccessibilityTextReadsAsOneSentence() {
        let summary = GroupSummary([member("a"), member("b"), member("c", state: .failed, attention: true)])
        XCTAssertEqual(summary.accessibilityText(title: "Sync Studio"), "Sync Studio, 서비스 3개, 실행 2/3, 주의 1")
        XCTAssertEqual(GroupSummary([member("a"), member("b")]).accessibilityText(title: "Docker"), "Docker, 서비스 2개, 실행 2/2")
        XCTAssertEqual(GroupSummary([member("a"), member("b", state: .unknown)]).accessibilityText(title: "Docker"), "Docker, 서비스 2개, 미확인 1/2")
    }

    func testTheOneNeverSaysRunningForRowsItCannotSee() {
        // Exhaustive over a small space: when any row is unknown or stale the parent never claims ‘실행 k/N’ or ‘정지 N/N’.
        let states: [RunState] = [.running, .stopped, .failed, .unknown]
        for a in states { for b in states { for aCurrent in [true, false] { for bCurrent in [true, false] {
            let summary = GroupSummary([member("a", state: a, current: aCurrent), member("b", state: b, current: bCurrent)])
            if a == .unknown || b == .unknown || !aCurrent || !bCurrent {
                XCTAssertFalse(summary.badge.hasPrefix("실행") || summary.badge.hasPrefix("정지"), "\(a) \(aCurrent) / \(b) \(bCurrent) → \(summary.badge)")
            }
        } } } }
    }
}
