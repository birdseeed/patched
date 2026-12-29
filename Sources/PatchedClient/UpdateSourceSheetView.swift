import SwiftUI
import UpdateSources

/// "Add Update Source": one field for a Sparkle feed or a GitHub repository. The source is looked up before it is
/// saved, so a wrong address is reported here rather than at the next check.
@_spi(Testing) public struct UpdateSourceSheetView: View {
    @ObservedObject private var controller: AppUpdatesController
    @State private var address = ""

    public init(controller: AppUpdatesController) { self.controller = controller }

    public var body: some View {
        if let sheet = controller.sourceSheet { content(sheet) }
    }

    private func content(_ sheet: UpdateSourceSheet) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Update source for \(sheet.name)").font(.headline)
            Text("Paste the app's Sparkle feed address or its GitHub repository. It only tells Patched where to look: updates must still be signed by the app's developer.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Feed address or github.com/owner/name", text: $address)
                .textFieldStyle(.roundedBorder).disabled(sheet.isBusy)
                .accessibilityLabel(Text("Update source address"))
                .onSubmit { controller.saveSource(address) }
            if let current = sheet.current {
                Text("Now using \(current.locator)").font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
            if let problem = sheet.problem {
                Text(verbatim: problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if sheet.current != nil {
                    Button("Remove Source") { controller.removeSource() }.disabled(sheet.isBusy)
                }
                Spacer(minLength: 0)
                if sheet.isBusy { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { controller.cancelSourceEdit() }.keyboardShortcut(.cancelAction)
                Button("Save") { controller.saveSource(address) }.keyboardShortcut(.defaultAction)
                    .disabled(sheet.isBusy || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
