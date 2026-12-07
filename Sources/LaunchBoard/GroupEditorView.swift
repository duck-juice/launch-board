import SwiftUI
import LaunchBoardCore

struct GroupEditorRequest: Identifiable {
    let id = UUID()
    let group: ServiceGroup?
    let revision: String?
}
struct GroupEditorView: View {
    @ObservedObject var model: BoardModel
    let group: ServiceGroup?
    let revision: String?
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(group == nil ? "새 그룹" : "그룹 이름 변경").font(.headline)
            TextField("그룹 이름", text: $name)
            Text("이 앱에 저장하는 분류입니다. 로컬·원격 서비스를 함께 넣을 수 있으며 실제 launchd 정의는 변경하지 않습니다.")
                .font(.callout).foregroundStyle(.secondary)
            if let error = model.collectionError { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(group == nil ? "추가" : "저장") {
                    if model.editCollections(expectedRevision: revision, { try $0.saveGroup(id: group?.id, name: name) }) { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 360)
        .onAppear { name = group?.name ?? "" }
    }
}

struct RemoteGroupEditorRequest: Identifiable {
    let id = UUID()
    let descriptorID: UUID
    let group: GroupRecord?
    let revision: String
}

struct RemoteGroupEditorView: View {
    @ObservedObject var model: BoardModel
    let request: RemoteGroupEditorRequest
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(request.group == nil ? "서버 그룹 추가" : "서버 그룹 이름 변경").font(.headline)
            TextField("그룹 이름", text: $name)
            Text("선택한 서버의 그룹 파일에 저장합니다. 실제 서비스를 변경하지 않습니다.")
                .font(.callout).foregroundStyle(.secondary)
            if let error = model.collectionError { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.group == nil ? "추가" : "저장") {
                    if let group = request.group { model.editRemoteGroup(request.descriptorID, .rename(id: group.id, name: name), expectedRevision: request.revision) }
                    else { model.editRemoteGroup(request.descriptorID, .create(id: UUID(), name: name), expectedRevision: request.revision) }
                    if model.collectionError == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canEditRemoteGroups(request.descriptorID) || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 360)
        .onAppear { name = request.group?.name ?? "" }
    }
}
