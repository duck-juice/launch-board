import XCTest
@testable import LaunchBoardCore

/// Prompt assembly, the output check and attention selection for the Apple Intelligence explanation.
/// Every name, path, token and team ID here is invented. No model is called.
final class ExplainTests: XCTestCase {
    let home = "/Users/example"

    func facts(label: String = "dev.example.sync", kind: ServiceSourceKind = .appInstalled, state: RunState = .failed, termination: Termination? = .exitCode(78)) -> ExplainFacts {
        ExplainFacts(label: label, domain: "gui/501", sourceKind: kind, evidence: "실행 파일이 ‘Sync Studio’ 앱 번들 안에 있습니다.", appName: "Sync Studio",
                     signature: .thirdParty, state: state, termination: termination, hasPID: state == .running, scheduled: false, tcpPorts: [8080])
    }

    // MARK: Sanitizer

    func testSanitizerRewritesHomeFolderAndRedactsAssignmentsAndTokens() {
        let text = "/Users/example/Library/App/run.sh /Users/other/x API_KEY=hunter2 token sk-abcdefghijklmnop1234 Bearer abc.def.ghi " + String(repeating: "a", count: 40)
        let clean = ExplainSanitizer.clean(text, limit: 500, home: home)
        XCTAssertFalse(clean.contains("/Users/"))
        XCTAssertTrue(clean.contains("~/Library/App/run.sh"))
        XCTAssertTrue(clean.contains("~/x"))
        for secret in ["hunter2", "API_KEY", "sk-abcdefghijklmnop1234", "abc.def.ghi", String(repeating: "a", count: 40)] {
            XCTAssertFalse(clean.contains(secret), "\(secret) must not survive")
        }
    }

    func testSanitizerKeepsLabelsUUIDsAndControlsLength() {
        let label = "application.com.example.App.1234567.7654321.8DF3A9B2-1111-4222-8333-ABCDEF012345"
        XCTAssertEqual(ExplainSanitizer.clean(label, limit: 200, home: home), label)
        XCTAssertEqual(ExplainSanitizer.clean("a\u{0}b\nc\td", limit: 50, home: home), "a b c d")
        let long = ExplainSanitizer.clean(String(repeating: "가", count: 500), limit: 30, home: home)
        XCTAssertEqual(long.count, 30)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    // MARK: Definition summary

    func testDefinitionSummaryKeepsOnlyFixedKeyNamesAndNumbers() {
        let plist: [String: Any] = [
            "Label": "dev.example.sync", "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false, "PathState": ["/Users/example/secret.flag": true], "SomethingCustom": true],
            "StartInterval": 300, "WatchPaths": ["/Users/example/private"], "Sockets": ["Listeners": ["SockServiceName": "1234"]],
            "EnvironmentVariables": ["API_TOKEN": "hunter2"], "ProgramArguments": ["/opt/example/bin/tool", "--password", "hunter2"],
            "StandardOutPath": "/Users/example/log.txt",
        ]
        let summary = ExplainDefinitionSummary(plist: plist)
        XCTAssertEqual(summary.runAtLoad, true)
        XCTAssertEqual(summary.keepAlive, .conditional(["PathState", "SuccessfulExit"]))
        XCTAssertEqual(summary.startIntervalSeconds, 300)
        XCTAssertEqual(summary.triggerKeys, ["WatchPaths", "Sockets"])
        let line = try! XCTUnwrap(summary.line)
        for forbidden in ["hunter2", "API_TOKEN", "/Users", "secret.flag", "SomethingCustom", "log.txt", "SockServiceName"] {
            XCTAssertFalse(line.contains(forbidden), "\(forbidden) must not reach the prompt")
        }
        XCTAssertEqual(line, "RunAtLoad: 예, KeepAlive: 조건부(PathState, SuccessfulExit), StartInterval: 300초, 트리거 키: WatchPaths, Sockets")
    }

    func testDefinitionSummaryHandlesBooleansEmptyAndOddTypes() {
        XCTAssertEqual(ExplainDefinitionSummary(plist: ["KeepAlive": true]).keepAlive, .always)
        XCTAssertEqual(ExplainDefinitionSummary(plist: ["KeepAlive": false]).keepAlive, ExplainDefinitionSummary.KeepAlive.no)
        XCTAssertEqual(ExplainDefinitionSummary(plist: ["KeepAlive": [String: Any]()]).keepAlive, ExplainDefinitionSummary.KeepAlive.no)
        XCTAssertNil(ExplainDefinitionSummary(plist: ["KeepAlive": "yes"]).keepAlive)
        XCTAssertNil(ExplainDefinitionSummary(plist: ["StartInterval": true]).startIntervalSeconds, "a boolean is not an interval")
        XCTAssertNil(ExplainDefinitionSummary(plist: ["StartInterval": "300"]).startIntervalSeconds)
        XCTAssertEqual(ExplainDefinitionSummary(plist: ["StartInterval": 99_999_999_999]).startIntervalSeconds, 315_360_000)
        XCTAssertTrue(ExplainDefinitionSummary(plist: ["StartCalendarInterval": ["Hour": 3]]).hasCalendarSchedule)
        XCTAssertNil(ExplainDefinitionSummary(plist: ["Label": "x"]).line, "no start condition → no line")
    }

    func testLocalInspectorReadsDefinitionAndSignatureButNotInterpreters() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lb-explain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func write(_ name: String, _ plist: [String: Any]) throws -> String {
            let url = root.appendingPathComponent(name)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
            return url.path
        }
        let fake = FakeInspector()
        fake.signatures["/opt/example/bin/tool"] = .team("EXAMPLE001")
        let native = try write("dev.example.native.plist", ["Label": "dev.example.native", "ProgramArguments": ["/opt/example/bin/tool", "--token", "hunter2"],
                                                           "RunAtLoad": true, "EnvironmentVariables": ["SECRET": "hunter2"]])
        let details = ExplainLocalInspector.inspect(definitionPath: native, inspector: fake)
        XCTAssertEqual(details.signature, .thirdParty)
        XCTAssertEqual(details.definition?.runAtLoad, true)
        let request = ExplainPromptBuilder.serviceRequest(ExplainFacts(service: Service(label: "dev.example.native", domain: "gui/501"),
                                                                       provenance: ServiceProvenance(kind: .launched, evidence: "x"), metrics: nil, isRemote: false, current: true, local: details), home: home)
        XCTAssertFalse((request.prompt + request.instructions).contains("hunter2"))
        XCTAssertTrue(request.prompt.contains("서드파티 개발자 서명"))

        fake.signatures["/usr/bin/python3"] = .apple
        let script = try write("dev.example.script.plist", ["Label": "dev.example.script", "ProgramArguments": ["/usr/bin/python3", "/opt/example/run.py"]])
        XCTAssertNil(ExplainLocalInspector.inspect(definitionPath: script, inspector: fake).signature, "an interpreter's signature says nothing about its script")
        XCTAssertEqual(ExplainLocalInspector.inspect(definitionPath: nil, inspector: fake), ExplainLocalDetails())
        XCTAssertEqual(ExplainLocalInspector.inspect(definitionPath: root.appendingPathComponent("missing.plist").path, inspector: fake), ExplainLocalDetails())
    }

    // MARK: Prompt assembly

    func testServicePromptCarriesTheFactsAndTheRules() {
        let request = ExplainPromptBuilder.serviceRequest(facts(), home: home)
        XCTAssertEqual(request.kind, .service)
        XCTAssertTrue(ExplainPromptBuilder.serviceRequest(facts(state: .running, termination: .success), home: home).prompt.contains("수신 TCP 포트: 8080"))
        for needed in ["dev.example.sync", "gui/501 (로그인한 사용자 세션)", "앱이 설치함", "Sync Studio", "서드파티 개발자 서명", "실패", "종료 코드 78", "건강 상태: 확인하지 않음(미확인)", "끄거나 지울 때 참고: ‘Sync Studio’ 앱의 기능이나 업데이트가 멈출 수 있음"] {
            XCTAssertTrue(request.prompt.contains(needed), "prompt names \(needed)")
        }
        for rule in ["3~5문장", "존댓말", "추측하지", "단정하는 표현을 쓰지 않습니다", "끄거나 지울 때 참고"] {
            XCTAssertTrue(request.instructions.contains(rule), "instructions say \(rule)")
        }
    }

    func testPromptNeverCarriesPathsEnvironmentOrSecrets() {
        var risky = facts(label: "dev.example./Users/example/Library/x")
        risky.evidence = "실행 파일 /Users/example/bin/run API_KEY=hunter2 sk-abcdefghijklmnop1234 " + String(repeating: "f", count: 64)
        risky.appName = "/Users/other/Apps/Evil.app"
        let request = ExplainPromptBuilder.serviceRequest(risky, home: home)
        let all = request.prompt + request.instructions
        for forbidden in ["/Users/", "hunter2", "API_KEY", "sk-abcdefghijklmnop1234", String(repeating: "f", count: 64)] {
            XCTAssertFalse(all.contains(forbidden), "\(forbidden) must not reach the model")
        }
    }

    func testPromptStaysUnderTheCapEvenWithHugeFields() {
        var huge = facts()
        huge.label = String(repeating: "label.", count: 400)
        huge.evidence = String(repeating: "근거 문장 ", count: 400)
        huge.appName = String(repeating: "앱", count: 400)
        huge.tcpPorts = Array(1...5_000)
        huge.definition = ExplainDefinitionSummary(runAtLoad: true, keepAlive: .conditional(["SuccessfulExit", "NetworkState", "PathState", "OtherJobEnabled"]), startIntervalSeconds: 5,
                                                   hasCalendarSchedule: true, triggerKeys: ["WatchPaths", "QueueDirectories", "StartOnMount", "Sockets", "MachServices", "LaunchEvents"])
        let request = ExplainPromptBuilder.serviceRequest(huge, home: home)
        XCTAssertLessThanOrEqual(request.prompt.count, ExplainPromptBuilder.maxServicePromptCharacters)
        XCTAssertLessThan(request.characterCount, 2_400, "instructions and facts leave most of the ~4k-token window for the schema and the answer")
    }

    func testEveryCombinationOfSourceSignatureAndStateBecomesASentence() {
        let signatures: [ExplainSignature?] = [nil] + ExplainSignature.allCases.map { Optional($0) }
        let terminations: [Termination?] = [nil, .success, .exitCode(1), .signal(9), .signal(15), .signal(999)]
        var count = 0
        for kind in ServiceSourceKind.allCases {
            for signature in signatures {
                for state in [RunState.running, .waiting, .scheduled, .stopped, .failed, .unknown] {
                    for termination in terminations {
                        for remote in [false, true] {
                            var value = facts(kind: kind, state: state, termination: termination)
                            value.signature = signature
                            value.isRemote = remote
                            value.current = !remote
                            value.manualSource = kind == .launched
                            let prompt = ExplainPromptBuilder.serviceRequest(value, home: home).prompt
                            XCTAssertTrue(prompt.contains("출처 분류: \(kind.title)"))
                            XCTAssertTrue(prompt.contains("실행 파일 서명: " + (signature?.phrase ?? "확인하지 않음")))
                            XCTAssertTrue(prompt.contains("실행 상태: \(state.rawValue)"))
                            XCTAssertEqual(prompt.contains("지난 관측"), !value.current)
                            XCTAssertEqual(prompt.contains("최근 종료:"), termination != nil)
                            XCTAssertFalse(prompt.contains("정상"), "the prompt itself never calls anything normal")
                            count += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(count, 4 * 8 * 6 * 6 * 2)
    }

    func testRemovalNoteFollowsTheSourceAndSaysItIsOnlyAGeneralCaution() {
        for kind in ServiceSourceKind.allCases {
            let note = ExplainPromptBuilder.removalNote(facts(kind: kind))
            XCTAssertTrue(note.contains("수") || note.contains("어려움"), "\(kind): a possibility, not a verdict")
            XCTAssertFalse(ExplainOutputGuard.containsAssertion(note + "."))
        }
        var noApp = facts(kind: .appInstalled)
        noApp.appName = nil
        XCTAssertTrue(ExplainPromptBuilder.removalNote(noApp).hasPrefix("설치한 앱의"))
        XCTAssertTrue(ExplainPromptBuilder.removalNote(facts(kind: .launched)).contains("다른 프로그램"))
        XCTAssertFalse(ExplainPromptBuilder.removalNote(facts(kind: .launched)).contains("앱 업데이트"), "a service no app installed never claims an app update")
    }

    func testUnknownThingsAreNamedUnknownNotZero() {
        let prompt = ExplainPromptBuilder.serviceRequest(ExplainFacts(label: "dev.example.x", domain: "gui/501", state: .unknown), home: home).prompt
        XCTAssertTrue(prompt.contains("수신 TCP 포트: 실행 중인 프로세스가 없어 해당 없음"))
        XCTAssertTrue(prompt.contains("사용량: 측정값 없음"))
        XCTAssertTrue(prompt.contains("시작 조건(정의): 확인하지 않음"))
        var running = ExplainFacts(label: "dev.example.x", domain: "gui/501", state: .running, hasPID: true, tcpPorts: nil)
        XCTAssertTrue(ExplainPromptBuilder.serviceRequest(running, home: home).prompt.contains("수신 TCP 포트: 확인할 수 없음"))
        running.tcpPorts = []
        XCTAssertTrue(ExplainPromptBuilder.serviceRequest(running, home: home).prompt.contains("수신 TCP 포트: 관측 없음"))
    }

    func testRemoteFactsSayWhatIsNotVisible() {
        var remote = facts()
        remote.isRemote = true
        remote.signature = nil
        remote.definition = nil
        let prompt = ExplainPromptBuilder.serviceRequest(remote, home: home).prompt
        XCTAssertTrue(prompt.contains("원격 Mac의 스냅샷(정의 파일과 실행 파일은 보지 못함)"))
        XCTAssertTrue(prompt.contains("실행 파일 서명: 확인하지 않음"))
    }

    func testFactsFromAServiceUseMetricsThenPsAndTheFingerprintIgnoresLoad() {
        var service = Service(label: "dev.example.api", domain: "gui/501", runtime: RuntimeEntry(pid: 42, exit: 0))
        service.tcpListeners = [TCPListener(address: "127.0.0.1", port: 8080), TCPListener(address: "[::1]", port: 8080)]
        service.cpu = 9.0
        service.memoryMB = 10
        let provenance = ServiceProvenance(kind: .launched, evidence: "e")
        func metrics(cpu: Double, rss: UInt64) -> ServiceMetrics {
            ServiceMetrics(pid: 42, processStart: nil, sampledAt: Date(), cpuPercent: cpu, cpuQuality: .valid, intervalSeconds: 10, rssBytes: rss, cpuAverage1m: nil, cpuMax1m: nil, cpuCoverage1mSeconds: 60)
        }
        let one = ExplainFacts(service: service, provenance: provenance, metrics: metrics(cpu: 1, rss: 104_857_600), isRemote: false, current: true)
        let two = ExplainFacts(service: service, provenance: provenance, metrics: metrics(cpu: 50, rss: 209_715_200), isRemote: false, current: true)
        XCTAssertEqual(one.cpuPercent, 1)
        XCTAssertEqual(one.rssBytes, 104_857_600)
        XCTAssertEqual(one.tcpPorts, [8080])
        XCTAssertEqual(ExplainFacts(service: service, provenance: provenance, metrics: nil, isRemote: false, current: true).cpuPercent, 9.0, "local-only mode falls back to the ps value")
        XCTAssertEqual(one.stateFingerprint, two.stateFingerprint, "a routine load change is not a change of state")
        var failed = service
        failed.runtime = RuntimeEntry(pid: nil, exit: 78)
        XCTAssertNotEqual(one.stateFingerprint, ExplainFacts(service: failed, provenance: provenance, metrics: nil, isRemote: false, current: true).stateFingerprint)
        XCTAssertNotEqual(one.stateFingerprint, ExplainFacts(service: service, provenance: provenance, metrics: nil, isRemote: false, current: false).stateFingerprint)
    }

    // MARK: Output check

    func testAssertionsAreReplacedByNeutralSentences() {
        let health = ["이 서비스는 정상입니다.", "정상적으로 동작하고 있습니다.", "정상 동작 중입니다.", "안전합니다.", "문제가 없습니다.", "문제없이 실행됩니다.", "이상 없습니다.",
                      "걱정하실 필요 없습니다.", "건강한 상태입니다.", "잘 작동하고 있습니다.", "The service is healthy.", "It is working normally.", "There is no problem."]
        for sentence in health {
            let result = ExplainOutputGuard.soften("앞 문장입니다. \(sentence) 뒤 문장입니다.")
            XCTAssertTrue(result.rewritten, sentence)
            XCTAssertTrue(result.text.contains(ExplainOutputGuard.healthReplacement), sentence)
            XCTAssertFalse(ExplainOutputGuard.containsAssertion(result.text), "the result carries no assertion: \(result.text)")
            XCTAssertTrue(result.text.hasPrefix("앞 문장입니다.") && result.text.hasSuffix("뒤 문장입니다."))
        }
        let removal = ["지워도 됩니다.", "꺼도 괜찮습니다.", "삭제해도 됩니다.", "제거하셔도 무방합니다.", "안전하게 삭제할 수 있습니다.", "불필요한 서비스입니다.", "It is safe to delete.", "This can be removed."]
        for sentence in removal {
            let result = ExplainOutputGuard.soften(sentence)
            XCTAssertTrue(result.rewritten, sentence)
            XCTAssertEqual(result.text, ExplainOutputGuard.removalReplacement, sentence)
        }
    }

    // Codex review #1: wording that gets around the check must be caught, and a negated sentence must not be erased.

    func testRoundaboutHealthWordingIsCaught() {
        let bypass = ["정상으로 보입니다.", "서비스가 정상으로 판단됩니다.", "정상이라고 볼 수 있습니다.", "정상 가동 중입니다.", "문제 없어 보입니다.", "이상 없어 보입니다.",
                      "별다른 문제는 없는 것으로 보입니다.", "안전해 보입니다.", "건강해 보입니다.", "원활하게 동작합니다.", "안정적으로 실행되고 있습니다.", "제대로 작동하고 있습니다.",
                      "괜찮아 보입니다.", "The service looks healthy.", "It appears to be working fine.", "Everything seems normal.", "Everything is running smoothly.", "All good.",
                      "Nothing is wrong."]
        for sentence in bypass {
            let result = ExplainOutputGuard.soften("앞 문장입니다. \(sentence) 뒤 문장입니다.")
            XCTAssertTrue(result.rewritten, sentence)
            XCTAssertEqual(result.text, "앞 문장입니다. \(ExplainOutputGuard.healthReplacement) 뒤 문장입니다.", sentence)
        }
    }

    func testRoundaboutRemovalWordingIsCaught() {
        let bypass = ["정리해도 됩니다.", "없애도 괜찮습니다.", "꺼 버려도 됩니다.", "삭제하셔도 상관없습니다.", "지우셔도 문제 없습니다.", "You can safely delete it.", "It's fine to remove this."]
        for sentence in bypass {
            let result = ExplainOutputGuard.soften(sentence)
            XCTAssertTrue(result.rewritten, sentence)
            XCTAssertEqual(result.text, ExplainOutputGuard.removalReplacement, sentence)
        }
    }

    func testNegatedSentencesAreNotErased() {
        let negated = ["정상적으로 작동하지 않습니다.", "정상적으로 동작하지 못하고 있습니다.", "정상 작동 중이 아닙니다.", "정상으로 보이지 않습니다.", "정상이라고 단정할 수 없습니다.",
                       "잘 동작하지 않는 것으로 보입니다.", "원활하게 동작하지 않습니다.", "안전하지 않습니다.", "삭제해도 괜찮지 않습니다.", "안전하게 삭제할 수 없습니다.",
                       "지워도 되는지는 알 수 없습니다.", "The service is not healthy.", "It is not working properly.", "It doesn't look healthy.", "It cannot be considered safe.",
                       "I can't say it is fine.", "You cannot safely delete it.", "It can't be removed."]
        for sentence in negated {
            let result = ExplainOutputGuard.soften(sentence)
            XCTAssertFalse(result.rewritten, "a negation says the opposite and must reach the reader: \(sentence)")
            XCTAssertEqual(result.text, sentence)
        }
    }

    func testAPositiveClaimNextToANegationElsewhereIsStillCaught() {
        // The negator belongs to another clause, so it does not excuse the claim.
        for sentence in ["정상으로 동작하며 로그는 남지 않습니다.", "정상 동작 중이고 별도 설정이 없습니다.", "It is healthy, but it does not log anything."] {
            XCTAssertTrue(ExplainOutputGuard.soften(sentence).rewritten, sentence)
        }
    }

    func testPlainAndCautiousSentencesPassUnchanged() {
        let fine = ["Sync Studio 앱이 설치한 동기화 도우미로 보입니다.", "마지막 종료 코드는 78이며 이유는 확인되지 않았습니다.", "정상 종료 코드 0으로 끝난 기록이 있습니다.", "프로세스가 없고 마지막 종료가 비정상인 서비스입니다.", "서명이 불안전한 것으로 보입니다.",
                    "끄거나 지우면 앱 업데이트가 멈출 수 있습니다.", "건강 상태는 확인되지 않았습니다.", "com.example.sync 는 8080 포트를 듣고 있습니다.", "정상 여부는 알 수 없습니다."]
        for sentence in fine {
            let result = ExplainOutputGuard.soften(sentence)
            XCTAssertFalse(result.rewritten, sentence)
            XCTAssertEqual(result.text, sentence)
        }
    }

    func testLabelsWithDotsStayInOneSentence() {
        XCTAssertEqual(ExplainOutputGuard.sentences("com.example.sync 서비스입니다. 두 번째 문장입니다!"), ["com.example.sync 서비스입니다.", "두 번째 문장입니다!"])
        XCTAssertEqual(ExplainOutputGuard.soften("com.example.sync 는 앱 서비스입니다.").text, "com.example.sync 는 앱 서비스입니다.")
    }

    func testSoftenIsIdempotentAndRepeatedAssertionsCollapse() {
        let once = ExplainOutputGuard.soften("정상입니다. 안전합니다. 문제 없습니다.")
        XCTAssertEqual(once.text, ExplainOutputGuard.healthReplacement)
        XCTAssertEqual(ExplainOutputGuard.soften(once.text).text, once.text)
        XCTAssertFalse(ExplainOutputGuard.soften(once.text).rewritten)
    }

    func testComposeAssemblesFieldsAndAppliesTheCheckToEveryField() {
        let draft = ServiceExplanationDraft(identity: "Sync Studio 앱의 동기화 도우미로 보입니다", stateMeaning: "지금은 정상 동작 중입니다.", caution: "지워도 됩니다.",
                                            unknowns: ["왜 종료됐는지", "무엇을 동기화하는지", "마지막 실행 시각", "네 번째"], confidence: .medium)
        let result = ServiceExplanation.compose(draft)
        XCTAssertTrue(result.rewritten)
        XCTAssertEqual(result.sentences, ["Sync Studio 앱의 동기화 도우미로 보입니다.", ExplainOutputGuard.healthReplacement, ExplainOutputGuard.removalReplacement,
                                          "모델이 알지 못하는 점: 왜 종료됐는지, 무엇을 동기화하는지, 마지막 실행 시각."])
        XCTAssertEqual(result.confidence, .medium)
        XCTAssertFalse(ExplainOutputGuard.containsAssertion(result.text))
    }

    func testUnknownsThatAreSentencesDoNotDoubleTheFullStop() {
        let result = ServiceExplanation.compose(ServiceExplanationDraft(identity: "도우미입니다", unknowns: ["사용량은 측정되지 않았습니다.", "종료 이유", "  ", "하는 일은 알 수 없습니다!"]))
        XCTAssertEqual(result.sentences.last, "모델이 알지 못하는 점: 사용량은 측정되지 않았습니다, 종료 이유, 하는 일은 알 수 없습니다.")
        XCTAssertFalse(result.text.contains(".."))
        XCTAssertFalse(result.text.contains(".,"))
    }

    func testComposeToleratesPartialDraftsWhileStreaming() {
        XCTAssertTrue(ServiceExplanation.compose(ServiceExplanationDraft()).isEmpty)
        let partial = ServiceExplanation.compose(ServiceExplanationDraft(identity: "동기화 도"))
        XCTAssertEqual(partial.sentences, ["동기화 도."])
        XCTAssertTrue(ServiceExplanation.compose(ServiceExplanationDraft(identity: "  ", unknowns: [""])).isEmpty)
    }

    func testComposeRedactsWhatTheModelEchoesBack() {
        let result = ServiceExplanation.compose(ServiceExplanationDraft(identity: "경로는 /Users/example/Library/x 이고 TOKEN=abc123 를 씁니다."))
        XCTAssertFalse(result.text.contains("/Users/"))
        XCTAssertFalse(result.text.contains("abc123"))
    }

    func testAttentionComposeDropsServicesTheModelInventedAndKeepsThree() {
        let allowed = ["S1": ExplainAllowedItem(label: "dev.example.a", name: "A"), "S2": ExplainAllowedItem(label: "dev.example.b", name: "B"),
                       "S3": ExplainAllowedItem(label: "dev.example.c", name: "C"), "S4": ExplainAllowedItem(label: "dev.example.d", name: "D")]
        let draft = AttentionSummaryDraft(overview: "실패한 서비스가 있습니다. 모두 정상입니다.", priorities: [
            AttentionPriorityDraft(code: "S1", reason: "종료 코드 78입니다"), AttentionPriorityDraft(code: "S99", reason: "없는 서비스"),
            AttentionPriorityDraft(code: "dev.example.a | 실패 | 앱이 설치함", reason: "중복"), AttentionPriorityDraft(code: "S2", reason: "안전합니다."),
            AttentionPriorityDraft(code: "dev.example.c", reason: "서명 무효"), AttentionPriorityDraft(code: "S4", reason: "네 번째")])
        let summary = AttentionSummary.compose(draft, allowed: allowed)
        XCTAssertEqual(summary.priorities.map(\.label), ["dev.example.a", "dev.example.b", "dev.example.c"])
        XCTAssertEqual(summary.priorities.map(\.name), ["A", "B", "C"])
        XCTAssertEqual(summary.priorities[0].reason, "종료 코드 78입니다.")
        XCTAssertEqual(summary.priorities[1].reason, ExplainOutputGuard.healthReplacement)
        XCTAssertEqual(summary.overview, ["실패한 서비스가 있습니다.", ExplainOutputGuard.healthReplacement])
        XCTAssertTrue(summary.rewritten)
    }

    func testAttentionAnswersAreMatchedEvenWhenTheModelRewordsTheCode() {
        let allowed = ["S1": ExplainAllowedItem(label: "dev.example.fail1", name: "F1"), "S2": ExplainAllowedItem(label: "dev.example.fail2", name: "F2"),
                       "S3": ExplainAllowedItem(label: "dev.other.fail2", name: "F3"), "S10": ExplainAllowedItem(label: "dev.example.unknown0", name: "U0")]
        func resolved(_ raw: String) -> String? { AttentionSummary.resolve(raw, in: allowed)?.label }
        XCTAssertEqual(resolved("S1"), "dev.example.fail1")
        XCTAssertEqual(resolved("s2"), "dev.example.fail2")
        XCTAssertEqual(resolved(" 1. S1 | dev.example.fail1 | 실패 | 앱이 설치함"), "dev.example.fail1")
        XCTAssertEqual(resolved("[S10]"), "dev.example.unknown0")
        XCTAssertEqual(resolved("dev.example.fail2"), "dev.example.fail2")
        XCTAssertEqual(resolved("unknown0"), "dev.example.unknown0", "a unique shortened label still names one listed service")
        XCTAssertNil(resolved("fail2"), "a shortened label that fits two services names neither")
        XCTAssertNil(resolved("S11"))
        XCTAssertNil(resolved(""))
        XCTAssertNil(resolved("dev.example.ghost"))
    }

    // Codex review #6: short token-like strings in label, app name and evidence.

    func testShortTokenLikeValuesAreRedactedButLabelsStay() {
        let secrets = ["xK9mQ2vL8nP4wR7tY1", "9f86d081884c7d65", "hunter2x", "abcd1234efgh"]
        let text = "토큰 \(secrets[0]) 값, 해시 \(secrets[1]), password: \(secrets[2]), apikey: \(secrets[3])"
        let clean = ExplainSanitizer.clean(text, limit: 500, home: home)
        for secret in secrets { XCTAssertFalse(clean.contains(secret), "\(secret) must not survive: \(clean)") }
        for legit in ["com.example.sync", "application.com.example.App.1234567.7654321", "com.microsoft.Office365ServiceV2", "homebrew.mxcl.postgresql@14", "org.nixos.nix-daemon",
                      "gui/501", "com.apple.xpc.launchd.oneshot.0x10000012.Finder", "com.googlecode.munki.managedsoftwareupdate", "RunAtLoad: 예, KeepAlive: 조건부(NetworkState)"] {
            XCTAssertEqual(ExplainSanitizer.clean(legit, limit: 200, home: home), legit, "a real label or fact is not a secret")
        }
    }

    func testPromptRedactsShortTokensInLabelAppNameAndEvidence() {
        let facts = ExplainFacts(label: "svc-xK9mQ2vL8nP4wR7tY1", domain: "gui/501", sourceKind: .appInstalled, evidence: "토큰 aB3dE5fG7hJ9kL1mN 을 쓰는 앱 번들 안에 있습니다.",
                                 appName: "App Q7r2T9uX4mB6nC1d", state: .failed, termination: .exitCode(1))
        let prompt = ExplainPromptBuilder.serviceRequest(facts, home: home).prompt
        for secret in ["xK9mQ2vL8nP4wR7tY1", "aB3dE5fG7hJ9kL1mN", "Q7r2T9uX4mB6nC1d"] { XCTAssertFalse(prompt.contains(secret), "\(secret) must not reach the model") }
        let candidate = AttentionCandidate(id: "local|gui/501/svc-xK9mQ2vL8nP4wR7tY1", label: "svc-xK9mQ2vL8nP4wR7tY1", displayName: "App Q7r2T9uX4mB6nC1d", state: .failed,
                                           termination: .exitCode(1), sourceKind: .launched)
        let attention = ExplainPromptBuilder.attentionRequest(AttentionSelector.select([candidate]), home: home)
        for secret in ["xK9mQ2vL8nP4wR7tY1", "Q7r2T9uX4mB6nC1d"] { XCTAssertFalse(attention.prompt.contains(secret) || attention.allowed.values.contains { $0.name.contains(secret) }, secret) }
    }

    // Codex review #4: everything the explanation was made from belongs in the fingerprint.

    func testFingerprintFollowsEveryFactTheExplanationUses() {
        let base = facts()
        var evidence = base; evidence.evidence = "실행 파일이 다른 앱 번들 안에 있습니다."
        var signature = base; signature.signature = .invalid
        var definition = base; definition.definition = ExplainDefinitionSummary(runAtLoad: true, keepAlive: .always)
        var otherDefinition = definition; otherDefinition.definition = ExplainDefinitionSummary(runAtLoad: true, keepAlive: .no)
        var load = base; load.cpuPercent = 90; load.rssBytes = 1 << 30
        let changed = [evidence, signature, definition, otherDefinition].map(\.stateFingerprint)
        XCTAssertEqual(Set(changed + [base.stateFingerprint]).count, 5, "each fact changes the fingerprint on its own")
        XCTAssertEqual(load.stateFingerprint, base.stateFingerprint, "a routine load change is still not a change of state")
    }

    // Codex review #1: an answer in a language the check cannot read is not shown.

    func testLanguageVerdictRecognisesKoreanAndRefusesTheRest() {
        XCTAssertEqual(ExplainLanguage.verdict("Sync Studio 앱의 동기화 도우미로 보입니다."), .korean)
        XCTAssertEqual(ExplainLanguage.verdict("Sync Studio 앱의"), .korean, "the first words of a streaming answer are often a product name")
        XCTAssertEqual(ExplainLanguage.verdict("OK"), .undecided)
        XCTAssertEqual(ExplainLanguage.verdict("Fine."), .notKorean)
        XCTAssertEqual(ExplainLanguage.verdict("It is healthy."), .notKorean, "even a short answer with no Hangul is not Korean")
        XCTAssertEqual(ExplainLanguage.verdict("dev.example.sync.helper.agent 서비스입니다."), .korean, "an identifier is not a word of another language")
        XCTAssertEqual(ExplainLanguage.verdict("This service looks fine and runs in the background."), .notKorean)
        XCTAssertEqual(ExplainLanguage.verdict("このサービスは正常に動作しています。"), .notKorean)
        XCTAssertEqual(ExplainLanguage.verdict("动作正常,没有问题。"), .notKorean)
        XCTAssertEqual(ExplainLanguage.verdict("동기화 도우미입니다. This service is healthy and safe to delete."), .notKorean, "one unreadable sentence is enough")
        for tiny in ["", "78", "TCP", " . "] { XCTAssertEqual(ExplainLanguage.verdict(tiny), .undecided, "'\(tiny)' says too little to judge") }
    }

    func testComposedAnswersJudgeTheLanguageOfWhatTheModelWroteNotOfTheReplacement() {
        // Every English sentence here is swapped for a fixed Korean one, but the model did not answer in Korean.
        let english = ServiceExplanation.compose(ServiceExplanationDraft(identity: "The service is healthy.", caution: "It is safe to delete."))
        XCTAssertEqual(english.language, .notKorean)
        XCTAssertEqual(ServiceExplanation.compose(ServiceExplanationDraft(identity: "동기화 도우미로 보입니다", stateMeaning: "종료 코드는 78입니다")).language, .korean)
        let summary = AttentionSummary.compose(AttentionSummaryDraft(overview: "Everything is fine.", priorities: [AttentionPriorityDraft(code: "S1", reason: "It failed.")]),
                                               allowed: ["S1": ExplainAllowedItem(label: "dev.example.a", name: "A")])
        XCTAssertEqual(summary.language, .notKorean)
    }

    // Codex review #2 and #3: what the attention summary may claim, and which service it means.

    func testAttentionOverviewDropsCountsCodesAndServicesOutsideTheList() {
        let allowed = ["S1": ExplainAllowedItem(label: "dev.example.a", name: "Alpha"), "S2": ExplainAllowedItem(label: "dev.example.b", name: "Beta")]
        let overview = "미분류 서비스가 20개입니다. 실패한 서비스가 있습니다. dev.example.ghost 도 확인이 필요합니다. ‘Ghost Helper’가 반복해서 실패했습니다. "
            + "dev.example.a 는 종료 코드가 있습니다. S3부터 보세요. 스무 개 가까이 됩니다. ‘Alpha’도 실패했습니다. 한 번 확인해 보세요."
        let summary = AttentionSummary.compose(AttentionSummaryDraft(overview: overview), allowed: allowed)
        XCTAssertEqual(summary.overview, ["실패한 서비스가 있습니다.", "dev.example.a 는 종료 코드가 있습니다.", "‘Alpha’도 실패했습니다.", "한 번 확인해 보세요."])
        XCTAssertTrue(summary.dropped, "the person is told sentences were left out")
        XCTAssertFalse(AttentionSummary.compose(AttentionSummaryDraft(overview: "실패한 서비스가 있습니다."), allowed: allowed).dropped)
    }

    func testPriorityReasonsThatNameAnotherServiceAreEmptiedButKeepTheirFacts() {
        let allowed = ["S1": ExplainAllowedItem(label: "dev.example.a", name: "Alpha"), "S2": ExplainAllowedItem(label: "dev.example.b", name: "Beta")]
        let summary = AttentionSummary.compose(AttentionSummaryDraft(priorities: [
            AttentionPriorityDraft(code: "S1", reason: "dev.example.ghost 와 같은 이유로 실패했습니다."), AttentionPriorityDraft(code: "S2", reason: "종료 코드 78로 실패했습니다.")]), allowed: allowed)
        XCTAssertEqual(summary.priorities.map(\.label), ["dev.example.a", "dev.example.b"])
        XCTAssertEqual(summary.priorities.map(\.reason), ["", "종료 코드 78로 실패했습니다."], "an exit code is a fact of the listed service; a foreign name is not")
        XCTAssertTrue(summary.dropped)
    }

    // Codex recheck #1: too short to judge is still not Korean once the answer is final.

    func testTooShortEnglishAnswersAreNeverJudgedKorean() {
        for short in ["OK", "Yes", "N/A"] { XCTAssertEqual(ExplainLanguage.verdict(short), .undecided, "'\(short)' cannot be shown as a final answer") }
        XCTAssertEqual(ServiceExplanation.compose(ServiceExplanationDraft(identity: "Yes")).language, .undecided)
        XCTAssertEqual(AttentionSummary.compose(AttentionSummaryDraft(overview: "OK"), allowed: [:]).language, .undecided)
    }

    // Codex recheck #2: a label with a single dot names a service too; version numbers do not.

    func testOverviewDropsASingleDotLabelOutsideTheListButKeepsListedOnes() {
        let allowed = ["S1": ExplainAllowedItem(label: "com.example", name: "Example"), "S2": ExplainAllowedItem(label: "dev.example.b", name: "Beta")]
        let overview = "dev.ghost 도 확인이 필요합니다. ghost.helper 가 반복해서 실패했습니다. com.example 은 실패했습니다. 실패한 서비스가 있습니다."
        let summary = AttentionSummary.compose(AttentionSummaryDraft(overview: overview), allowed: allowed)
        XCTAssertEqual(summary.overview, ["com.example 은 실패했습니다.", "실패한 서비스가 있습니다."])
        XCTAssertTrue(summary.dropped)
        let reason = AttentionSummary.compose(AttentionSummaryDraft(priorities: [AttentionPriorityDraft(code: "S2", reason: "dev.ghost 와 같은 이유로 실패했습니다.")]), allowed: allowed)
        XCTAssertEqual(reason.priorities.map(\.reason), [""])
    }

    func testVersionNumbersAndDecimalsAreNotServiceNames() {
        let allowed = ["S1": ExplainAllowedItem(label: "com.example", name: "Example")]
        for sentence in ["버전 0.4.0 입니다.", "값은 12.5 입니다.", "1.2.3.4 로 접속합니다."] {
            XCTAssertFalse(AttentionSummary.namesUnlistedService(sentence, allowed: allowed), sentence)
        }
        XCTAssertTrue(AttentionSummary.namesUnlistedService("dev.ghost 가 실패했습니다.", allowed: allowed))
        XCTAssertFalse(AttentionSummary.namesUnlistedService("com.example 이 실패했습니다.", allowed: allowed))
    }

    func testSameLabelOnTwoServersKeepsEachServersID() {
        let first = "local|gui/501/dev.example.sync", second = "server-b|gui/501/dev.example.sync"
        let allowed = ["S1": ExplainAllowedItem(label: "dev.example.sync", name: "Sync", id: first), "S2": ExplainAllowedItem(label: "dev.example.sync", name: "Sync", id: second)]
        let summary = AttentionSummary.compose(AttentionSummaryDraft(priorities: [AttentionPriorityDraft(code: "S2", reason: "실패했습니다"), AttentionPriorityDraft(code: "S1", reason: "미분류입니다"),
                                                                                  AttentionPriorityDraft(code: "S2", reason: "중복")]), allowed: allowed)
        XCTAssertEqual(summary.priorities.map(\.id), [second, first], "the result keeps the server and ID of the listed service the code named, once each")
        XCTAssertNil(AttentionSummary.resolve("dev.example.sync", in: allowed), "a bare label that fits two services names neither")
        XCTAssertEqual(AttentionSummary.resolve("S2", in: allowed)?.id, second)
    }

    func testAttentionRequestAllowsEachServiceByItsRowID() {
        let one = candidate("dev.example.sync", state: .failed, termination: .exitCode(1))
        var two = candidate("dev.example.sync", state: .failed, termination: .exitCode(2))
        two.id = "server-b|gui/501/dev.example.sync"
        let request = ExplainPromptBuilder.attentionRequest(AttentionSelector.select([one, two]), home: home)
        XCTAssertEqual(Set(request.allowed.values.map(\.id)), [one.id, two.id])
    }

    // MARK: Attention selection

    func candidate(_ label: String, state: RunState = .running, termination: Termination? = .success, kind: ServiceSourceKind = .launched, evidence: String = "", current: Bool = true) -> AttentionCandidate {
        AttentionCandidate(id: "local|gui/501/\(label)", label: label, state: state, termination: termination, sourceKind: kind, evidence: evidence, current: current)
    }

    func testAttentionGroupsFollowTheObservedFacts() {
        XCTAssertEqual(AttentionSelector.group(for: candidate("a", state: .failed, termination: .exitCode(1))), .failed)
        XCTAssertEqual(AttentionSelector.group(for: candidate("a", state: .running, termination: .exitCode(1))), .restartTrace)
        XCTAssertEqual(AttentionSelector.group(for: candidate("a", state: .running, termination: .signal(9))), .restartTrace)
        XCTAssertNil(AttentionSelector.group(for: candidate("a", state: .running, termination: .success)))
        XCTAssertNil(AttentionSelector.group(for: candidate("a", state: .waiting, termination: .success)))
        XCTAssertEqual(AttentionSelector.group(for: candidate("a", kind: .unclassified)), .unclassified)
        XCTAssertEqual(AttentionSelector.group(for: candidate("a", kind: .unclassified, evidence: "실행 파일 서명이 유효하지 않아 판단하지 않았습니다.")), .invalidSignature)
        XCTAssertNil(AttentionSelector.group(for: candidate("a", kind: .appInstalled, evidence: "실행 파일 서명이 유효하지 않아")), "only unclassified rows count as invalid-signature")
        XCTAssertEqual(AttentionSelector.group(for: candidate("a", state: .failed, kind: .unclassified)), .failed, "the most pressing group wins")
    }

    func testInvalidSignatureMarkerMatchesWhatTheRealClassifierSays() {
        let fake = FakeInspector()
        fake.signatures["/usr/libexec/example-tool"] = .invalid
        let value = ServiceProvenanceClassifier.classify(DefinitionFacts(label: "dev.example.tool", path: "/Library/LaunchAgents/dev.example.tool.plist", program: "/usr/libexec/example-tool"), environment: fake)
        XCTAssertEqual(value.kind, .unclassified)
        XCTAssertTrue(value.evidence.contains(AttentionSelector.invalidSignatureMarker), "classifier wording changed: \(value.evidence)")
    }

    func testSelectionOrdersByGroupThenLabelAndKeepsTwentyWithFullTotals() {
        var candidates: [AttentionCandidate] = []
        for index in 0..<30 { candidates.append(candidate(String(format: "u%02d", index), kind: .unclassified)) }
        for index in 0..<5 { candidates.append(candidate("f\(index)", state: .failed, termination: .exitCode(1))) }
        candidates.append(candidate("r1", state: .running, termination: .exitCode(2)))
        candidates.append(candidate("s1", kind: .unclassified, evidence: "서명이 유효하지 않아"))
        candidates.append(candidate("ok1"))
        let selection = AttentionSelector.select(candidates)
        XCTAssertEqual(selection.items.count, AttentionSelector.limit)
        XCTAssertEqual(selection.items.prefix(7).map(\.label), ["f0", "f1", "f2", "f3", "f4", "r1", "s1"])
        XCTAssertEqual(selection.items[7].label, "u00")
        XCTAssertEqual(selection.totals, [.failed: 5, .restartTrace: 1, .invalidSignature: 1, .unclassified: 30])
        XCTAssertEqual(selection.candidateCount, 37)
        XCTAssertFalse(selection.items.contains { $0.label == "ok1" })
    }

    func testStaleRowsAreCountedButNeverSummarizedAsCurrent() {
        let selection = AttentionSelector.select([candidate("old", state: .failed, termination: .exitCode(1), current: false), candidate("fresh", state: .failed, termination: .exitCode(1)),
                                                  candidate("old-ok", current: false)])
        XCTAssertEqual(selection.items.map(\.label), ["fresh"])
        XCTAssertEqual(selection.staleExcluded, 1)
        let request = ExplainPromptBuilder.attentionRequest(selection, home: home)
        XCTAssertTrue(request.prompt.contains("지난 관측이라 제외한 서비스: 1개"))
    }

    func testAttentionPromptIsBoundedAndListsOnlyChosenLabels() {
        let candidates = (0..<200).map { candidate("dev.example.very.long.service.label.number.\($0)." + String(repeating: "x", count: 100), state: .failed, termination: .signal(9)) }
        let selection = AttentionSelector.select(candidates)
        let request = ExplainPromptBuilder.attentionRequest(selection, home: home)
        XCTAssertEqual(request.kind, .attention)
        XCTAssertLessThanOrEqual(request.prompt.count, ExplainPromptBuilder.maxAttentionPromptCharacters)
        XCTAssertEqual(request.allowed.count, 20)
        XCTAssertEqual(request.allowed["S1"]?.label, selection.items[0].label)
        XCTAssertTrue(request.prompt.contains("S20 |"))
        XCTAssertFalse(request.prompt.contains("S21"))
        XCTAssertTrue(request.prompt.contains("후보 전체: 실패 200개"))
        XCTAssertTrue(request.prompt.contains("우선순위 상위 20개"))
        XCTAssertTrue(request.prompt.contains("건강 상태는 확인하지 않음(미확인)"))
        XCTAssertTrue(request.instructions.contains("최대 3개"))
        XCTAssertTrue(request.prompt.contains("묶음 뜻 · 실패:"))
        XCTAssertFalse(request.prompt.contains("묶음 뜻 · 미분류"), "the legend names only the groups on the list")
    }

    func testEmptySelectionHasNothingToSummarize() {
        XCTAssertTrue(AttentionSelector.select([candidate("ok")]).isEmpty)
        XCTAssertTrue(AttentionSelector.select([]).isEmpty)
    }

    // MARK: Availability, failures, cache

    func testEveryUnavailableReasonHasAShortSentenceAndAvailableHasNone() {
        XCTAssertNil(ExplainAvailability.available.statusText)
        XCTAssertTrue(ExplainAvailability.available.isAvailable)
        XCTAssertEqual(ExplainAvailability.appleIntelligenceOff.statusText, "Apple Intelligence가 꺼져 있습니다 — 시스템 설정에서 켜세요")
        XCTAssertEqual(ExplainAvailability.preparing.statusText, "모델을 준비하는 중입니다")
        XCTAssertEqual(ExplainAvailability.deviceUnsupported.statusText, "이 Mac에서는 지원되지 않습니다")
        for state in [ExplainAvailability.appleIntelligenceOff, .preparing, .deviceUnsupported, .languageUnsupported, .unavailable] {
            XCTAssertFalse(state.isAvailable)
            XCTAssertFalse(try XCTUnwrap(state.statusText).isEmpty)
            XCTAssertLessThan(try XCTUnwrap(state.statusText).count, 60)
            XCTAssertEqual(ExplainFailure.unavailable(state).message, state.statusText)
        }
    }

    func testFailureMessagesAreShortAndNeverQuoteInput() {
        for failure in [ExplainFailure.contextTooLong, .refused, .unsupportedLanguage, .rateLimited, .decoding, .timedOut, .other] {
            XCTAssertFalse(failure.message.isEmpty)
            XCTAssertLessThan(failure.message.count, 80)
        }
    }

    func testCacheKeepsNewestWithinCapacityAndRemembersTheFacts() {
        var cache = ExplainCache<String>(capacity: 2)
        cache.store("one", key: "a", fingerprint: "f1")
        cache.store("two", key: "b", fingerprint: "f2")
        cache.store("one again", key: "a", fingerprint: "f1b")
        cache.store("three", key: "c", fingerprint: "f3")
        XCTAssertNil(cache.entry(for: "b"), "the least recently stored entry is dropped")
        XCTAssertEqual(cache.entry(for: "a")?.value, "one again")
        XCTAssertEqual(cache.entry(for: "a")?.fingerprint, "f1b")
        XCTAssertEqual(cache.count, 2)
        cache.remove("a")
        XCTAssertEqual(cache.count, 1)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
    }
}
