import Foundation
import ServiceManagement
import LaunchBoardCore

/// Registration state of a login item as macOS reports it. Read-only until the person clicks a register/unregister button;
/// launching the app never registers or unregisters anything.
enum LoginItemStatus: Equatable {
    case notRegistered, enabled, requiresApproval, notFound, unknown(Int)

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        @unknown default: self = .unknown(status.rawValue)
        }
    }

    var title: String {
        switch self {
        case .notRegistered: "등록 안 됨"
        case .enabled: "등록됨 · 허용됨"
        case .requiresApproval: "허용 필요"
        case .notFound: "등록 상태 미확인"
        case let .unknown(raw): "알 수 없는 상태 (\(raw))"
        }
    }
    var symbol: String {
        switch self {
        case .enabled: "checkmark.circle.fill"
        case .requiresApproval: "exclamationmark.triangle.fill"
        case .notFound, .unknown: "questionmark.circle"
        case .notRegistered: "circle"
        }
    }
    /// macOS reports requiresApproval both right after registering and after the person turned the item off in Login Items,
    /// so the text does not assume which one happened.
    var explanation: String {
        switch self {
        case .notRegistered: "아직 등록하지 않았거나 등록을 해제했습니다."
        case .enabled: "시스템 설정에서 허용된 상태입니다."
        case .requiresApproval: "등록됐지만 실행이 허용되지 않았습니다. 처음 등록한 직후이거나 시스템 설정 > 일반 > 로그인 항목에서 꺼진 경우입니다."
        case .notFound: "처음 등록하기 전에도 나타날 수 있습니다. 등록을 시도해 macOS의 응답을 확인하세요."
        case .unknown: "macOS가 이 버전에서 알 수 없는 상태를 보고했습니다."
        }
    }
    var canRegister: Bool { self == .notRegistered || self == .notFound }
    var canUnregister: Bool { self == .enabled || self == .requiresApproval }
}

/// The two independent login items: the background collector agent and the board UI itself.
enum LoginItemKind: String, CaseIterable, Identifiable {
    case collector, app
    var id: String { rawValue }
    var service: SMAppService {
        switch self {
        case .collector: SMAppService.agent(plistName: CollectorAgent.plistName)
        case .app: SMAppService.mainApp
        }
    }

    /// A missing service can also report notFound before its first registration.
    /// Check the installed bundle before offering that first attempt.
    func registrationIssue(in bundleURL: URL = Bundle.main.bundleURL) -> String? {
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let info = contents.appendingPathComponent("Info.plist")
        guard bundleURL.pathExtension == "app",
              let data = try? Data(contentsOf: info),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "dev.launchboard.app",
              let executable = plist["CFBundleExecutable"] as? String, !executable.isEmpty,
              FileManager.default.isExecutableFile(atPath: contents.appendingPathComponent("MacOS/" + executable).path) else {
            return "이 앱의 설치 번들과 실행 파일을 확인할 수 없습니다. 응용 프로그램 폴더의 앱을 다시 여세요."
        }
        if self == .collector {
            let agent = contents.appendingPathComponent("Library/LaunchAgents/" + CollectorAgent.plistName)
            let helper = contents.appendingPathComponent("Helpers/launchboard-collector")
            guard let data = try? Data(contentsOf: agent),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  plist["Label"] as? String == CollectorAgent.label,
                  plist["BundleProgram"] as? String == "Contents/Helpers/launchboard-collector",
                  FileManager.default.isExecutableFile(atPath: helper.path) else {
                return "앱에 포함된 수집기 정의나 실행 파일을 확인할 수 없습니다. 앱을 다시 설치한 뒤 시도하세요."
            }
        }
        return nil
    }
}

@MainActor
final class LoginItemsModel: ObservableObject {
    @Published private(set) var status: [LoginItemKind: LoginItemStatus] = [:]
    @Published private(set) var message: [LoginItemKind: String] = [:]
    @Published private(set) var working: Set<LoginItemKind> = []

    /// Reads current status only. Never registers.
    func reload() {
        for kind in LoginItemKind.allCases { status[kind] = LoginItemStatus(kind.service.status) }
    }
    /// Called only from an explicit button press.
    func register(_ kind: LoginItemKind) { change(kind, register: true) }
    func unregister(_ kind: LoginItemKind) { change(kind, register: false) }
    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    private func change(_ kind: LoginItemKind, register: Bool) {
        guard !working.contains(kind) else { return }
        if register, let issue = kind.registrationIssue() { message[kind] = issue; return }
        working.insert(kind); message[kind] = nil
        let service = kind.service
        Task {
            var registered = false
            do {
                if register { try service.register(); registered = true } else { try await service.unregister() }
            } catch {
                message[kind] = (register ? "등록하지 못했습니다: " : "등록 해제하지 못했습니다: ") + error.localizedDescription
                    + (register ? " 앱 설치 위치와 로그인 항목 허용 상태를 확인하세요." : "")
            }
            status[kind] = LoginItemStatus(service.status)
            if registered, status[kind] == .requiresApproval {
                message[kind] = "등록했습니다. 실행하려면 로그인 항목 설정에서 허용하세요."
            } else if registered, status[kind] == .notFound {
                message[kind] = "등록 요청 뒤에도 상태를 확인할 수 없습니다. 상태를 다시 확인하거나 로그인 항목 설정을 살펴보세요."
            }
            working.remove(kind)
        }
    }
}
