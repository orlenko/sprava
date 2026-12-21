import Shelf
import SwiftUI

/// Pin the sheet to the selected folder even if the Shelf refreshes or reorders.
struct BinderRename: Identifiable {
    let row: ShelfRow
    var id: URL { row.folder }
    init(_ row: ShelfRow) { self.row = row }
}

struct BinderRenameSheet: View {
    let row: ShelfRow
    let save: (String) async throws -> Void
    @State private var name: String
    @State private var saving = false
    @State private var errorMessage: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(row: ShelfRow, save: @escaping (String) async throws -> Void) {
        self.row = row
        self.save = save
        _name = State(initialValue: row.displayName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Binder").font(.title2.bold())
            TextField("Binder name", text: $name).focused($focused)
            Text("Only the name shown in Sprava changes. The folder stays where it is.")
                .foregroundStyle(.secondary)
            Text(verbatim: row.folder.path).font(.callout).textSelection(.enabled).foregroundStyle(.secondary)
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            HStack {
                if row.name != row.displayName {
                    Button("Use Original Name") { name = row.name }
                        .help(row.name)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    saving = true
                    Task {
                        do {
                            try await save(trimmed == row.name ? "" : trimmed)
                            dismiss()
                        } catch {
                            errorMessage = "Could not rename this binder. \(error)"
                            saving = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty || trimmed == row.displayName)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(22)
        .frame(width: 440)
        .onAppear { focused = true }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
}
