import SwiftUI

struct StudioPrivacyTrackEditor: View {
    private struct Row: Identifiable {
        let id: String
        var start: String, end: String, x: String, y: String, w: String, h: String

        init(_ mask: StudioPrivacyMask) {
            id = mask.id
            start = String(mask.startMs); end = String(mask.endMs)
            x = String(mask.bbox.x); y = String(mask.bbox.y)
            w = String(mask.bbox.w); h = String(mask.bbox.h)
        }

        func mask(duration: Int) throws -> StudioPrivacyMask {
            guard let s = Int(start), let e = Int(end), let x = Double(x), let y = Double(y),
                  let w = Double(w), let h = Double(h) else {
                throw CaptureBridgeError.processFailed("遮罩 \(id)：时间需为整数，区域需为数字。")
            }
            let mask = StudioPrivacyMask(id: id, startMs: s, endMs: e, bbox: StudioRectBox(x: x, y: y, w: w, h: h))
            try mask.validate(duration: duration)
            return mask
        }
    }

    let track: StudioPrivacyTrack
    let duration: Int
    let save: (StudioPrivacyTrack) throws -> Void
    @MainActor private final class Fields: ObservableObject {
        @Published var rows: [Row]
        @Published var problem: String?
        init(_ masks: [StudioPrivacyMask]) { rows = masks.map(Row.init) }
    }
    @StateObject private var fields: Fields
    @Environment(\.dismiss) private var dismiss

    init(track: StudioPrivacyTrack, duration: Int, save: @escaping (StudioPrivacyTrack) throws -> Void) {
        self.track = track; self.duration = duration; self.save = save
        _fields = StateObject(wrappedValue: Fields(track.masks))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("脱敏轨").font(.title2.bold())
            Text("按原片时间填写毫秒（0–\(duration)）。区域以左上角为原点，横纵坐标、宽高均为画面的 0–1 比例。保存后应用于本会话的导出。")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach($fields.rows) { $row in
                        VStack(alignment: .leading) {
                            HStack {
                                Text(row.id).lineLimit(1).font(.caption.monospaced())
                                Spacer()
                                Button("删除", role: .destructive) { fields.rows.removeAll { $0.id == row.id } }
                            }
                            HStack {
                                field("起点 ms", $row.start); field("终点 ms", $row.end)
                                field("左", $row.x); field("上", $row.y); field("宽", $row.w); field("高", $row.h)
                            }
                        }
                        Divider()
                    }
                }
            }
            .frame(minHeight: 110, maxHeight: 280)
            if let problem = fields.problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("添加遮罩") {
                    fields.rows.append(Row(StudioPrivacyMask(id: UUID().uuidString, startMs: 0, endMs: duration,
                                                      bbox: StudioRectBox(x: 0.25, y: 0.25, w: 0.5, h: 0.5))))
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("校验并保存") {
                    do {
                        var candidate = track
                        candidate.masks = try fields.rows.map { try $0.mask(duration: duration) }
                        try save(candidate)
                        dismiss()
                    } catch { fields.problem = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 600)
    }

    private func field(_ label: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.caption)
            TextField(label, text: text).labelsHidden()
        }
    }
}
