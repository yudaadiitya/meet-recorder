import RecorderCore
import SwiftUI

/// "Semua action item": every kept action item from every summary, by due date or by person, ticked off here.
struct ActionItemsView: View {
    @ObservedObject var model: LibraryModel
    @State private var byPerson = false
    @State private var showDone = false
    @State private var query = ""

    private var visible: [BoardItem] {
        model.boardItems.filter { entry in
            (showDone || !entry.item.done) && (query.isEmpty || [entry.item.title, entry.item.description,
                ActionItemBoard.owner(entry.item), entry.meetingTitle].joined(separator: " ")
                .localizedCaseInsensitiveContains(query))
        }
    }

    private var groups: [(String, [BoardItem])] {
        if byPerson {
            let names = Dictionary(grouping: visible) { ActionItemBoard.owner($0.item) }
            return names.keys.sorted { a, b in
                (a == L("Saya") ? 0 : a == L("Belum ada penanggung jawab") ? 2 : 1, a) < (b == L("Saya") ? 0 : b == L("Belum ada penanggung jawab") ? 2 : 1, b)
            }.map { ($0, names[$0]!) }
        }
        let buckets = Dictionary(grouping: visible) { ActionItemBoard.bucket($0.item) }
        return ActionItemBoard.Bucket.allCases.compactMap { b in buckets[b].map { (b.title, $0) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Semua action item").font(.title2).bold()
                    Text("\(model.openActionItemCount) belum selesai dari \(Set(model.boardItems.map(\.meetingID)).count) meeting")
                        .font(.caption).foregroundStyle(Theme.text2)
                }
                Spacer()
                Picker("", selection: $byPerson) {
                    Text("Per tenggat").tag(false)
                    Text("Per orang").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(16)
            HStack {
                TextField("Cari action item, orang, atau meeting", text: $query).textFieldStyle(.roundedBorder)
                Toggle("Tampilkan yang selesai", isOn: $showDone).toggleStyle(.checkbox)
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
            Divider()
            if visible.isEmpty {
                ContentUnavailableView(model.boardItems.isEmpty ? L("Belum ada action item") : L("Tidak ada yang cocok"),
                                       systemImage: "checklist",
                                       description: Text(model.boardItems.isEmpty ? L("Action item muncul di sini setelah ringkasan meeting dibuat.") : ""))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(groups, id: \.0) { title, entries in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(title) · \(entries.count)").font(.subheadline.weight(.semibold))
                                    .foregroundStyle(title == ActionItemBoard.Bucket.overdue.title ? Theme.danger : Theme.text2)
                                ForEach(entries) { entry in BoardRow(entry: entry, showOwner: !byPerson, model: model) }
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .onAppear { model.loadBoard() }
    }
}

struct BoardRow: View {
    let entry: BoardItem
    let showOwner: Bool
    @ObservedObject var model: LibraryModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { entry.item.done }, set: { model.setDone($0, for: entry) }))
                .toggleStyle(.checkbox).labelsHidden()
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.item.title).strikethrough(entry.item.done).foregroundStyle(entry.item.done ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if showOwner { Text(ActionItemBoard.owner(entry.item)) }
                    if let due = entry.item.due {
                        Text("tenggat \(due)").foregroundStyle(ActionItemBoard.bucket(entry.item) == .overdue ? Theme.danger : Theme.text2)
                    }
                    if let priority = entry.item.priority { Text(priority) }
                    Button {
                        model.openMeeting(entry.meetingID)
                    } label: {
                        Text("\(entry.meetingTitle) · \(Clock.longDate.string(from: entry.meetingDate))").underline()
                    }
                    .buttonStyle(.plain)
                    .help("Buka meeting ini")
                }
                .font(.caption).foregroundStyle(Theme.text2)
            }
            Spacer()
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
    }
}
