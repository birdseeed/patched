import SwiftUI
import PatchedShell
import UpdateInstaller

// The sheet for moving an app from the App Store: the question, then the progress, then how it went. Hiding it does not
// stop a move.

@_spi(Testing) public enum AppStoreMoveStage: Equatable, Sendable {
    case prompt(AppStoreMovePrompt)
    /// The path of the app being moved.
    case moving(String)
}

/// One identity for every stage, so that the sheet changes in place, and keeps its last content while it closes.
private struct AppStoreMoveSheetItem: Identifiable {
    let id = "app-store-move"
    let stage: AppStoreMoveStage
}

extension View {
    /// The questions, progress and results of moving an app, on whichever screen its button or … menu was used.
    func appStoreMoveSheet(_ controller: AppUpdatesController) -> some View {
        sheet(item: Binding(get: { controller.appStoreMoveStage.map(AppStoreMoveSheetItem.init) }, set: { if $0 == nil { controller.closeAppStoreMoveSheet() } })) {
            AppStoreMoveSheet(stage: $0.stage, controller: controller)
        }
    }
}

extension AppUpdatesController {
    /// Escape, Cancel, Done and Hide: never a yes, and never a stop once the move is under way.
    func closeAppStoreMoveSheet() {
        if appStoreMoveShown != nil { hideAppStoreMove() } else { dismissAppStorePrompt() }
    }
}

/// The steps the sheet ticks off. Pure, so it can be checked without a view.
@_spi(Testing) public enum AppStoreMoveSteps {
    public static var titles: [String] {
        [String(localized: "Download the developer's version"), String(localized: "Check that it's genuine"),
         String(localized: "Save the App Store copy and replace it")]
    }
    /// The step under way; the ones before it are done.
    public static func current(_ progress: UpdateProgress?) -> Int {
        switch progress {
        case nil, .downloading?: return 0
        case .verifying?: return 1
        case .installing?: return 2
        }
    }
    /// The line under the bar. Only the download has an amount; the other steps say that they can be slow.
    public static func detail(_ row: AppUpdateRow) -> String {
        switch row.progress {
        case nil: return String(localized: "Finding the latest version…")
        case .downloading?: return row.progressText ?? ""
        case .verifying?, .installing?: return String(localized: "This can take a few minutes for a large app.")
        }
    }
}

@_spi(Testing) public struct AppStoreMoveSheet: View {
    let stage: AppStoreMoveStage
    @ObservedObject var controller: AppUpdatesController
    @_spi(Testing) public init(stage: AppStoreMoveStage, controller: AppUpdatesController) { self.stage = stage; self.controller = controller }

    @_spi(Testing) public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch stage {
            case .prompt(let prompt): promptBody(prompt)
            case .moving(let path): if let row = row(path) { movingBody(row) }
            }
        }
        .frame(width: 460)
        .brandAccent()
        .onExitCommand { controller.closeAppStoreMoveSheet() }
    }

    private func row(_ path: String) -> AppUpdateRow? { controller.rows.first { $0.id == path } }

    // MARK: The question and the result

    @ViewBuilder private func promptBody(_ prompt: AppStoreMovePrompt) -> some View {
        header(prompt.path, title: prompt.title, tone: prompt.tone, route: prompt.route)
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: prompt.lead).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(prompt.points.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: point.symbol).frame(width: 20)
                        .foregroundStyle(point.isWarning ? Color.orange : BrandAccent.color).accessibilityHidden(true)
                    Text(verbatim: point.text).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !prompt.footnotes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(prompt.footnotes, id: \.self) { Text(verbatim: $0).fixedSize(horizontal: false, vertical: true) }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        footer {
            switch prompt.kind {
            case .move:
                cancelButton
                yesButton(prompt.quits ? Text("Quit and Move") : Text("Move"), prompt)
            case .goBack:
                cancelButton
                yesButton(Text("Continue"), prompt)
            case .notice:
                Button { controller.dismissAppStorePrompt() } label: { prompt.tone == .success ? Text("Done") : Text("OK") }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var cancelButton: some View {
        Button("Cancel") { controller.dismissAppStorePrompt() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
    }
    private func yesButton(_ title: Text, _ prompt: AppStoreMovePrompt) -> some View {
        Button { controller.confirmAppStorePrompt(prompt) } label: { title }
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
    }

    // MARK: The progress

    @ViewBuilder private func movingBody(_ row: AppUpdateRow) -> some View {
        header(row.path, title: String(localized: "Moving \(row.name)"), tone: .plain, route: .toDeveloper)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    if let fraction = row.downloadFraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
                }
                .accessibilityLabel(Text("Moving \(row.name)"))
                Text(verbatim: AppStoreMoveSteps.detail(row)).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                let current = AppStoreMoveSteps.current(row.progress)
                ForEach(Array(AppStoreMoveSteps.titles.enumerated()), id: \.offset) { index, title in
                    HStack(spacing: 10) {
                        Image(systemName: index < current ? "checkmark.circle.fill" : (index == current ? "circle.inset.filled" : "circle"))
                            .frame(width: 20).foregroundStyle(index <= current ? BrandAccent.color : Color.secondary.opacity(0.5))
                            .accessibilityLabel(Text("Done")).accessibilityHidden(index >= current)
                        Text(verbatim: title).fontWeight(index == current ? .medium : .regular)
                            .foregroundStyle(index <= current ? Color.primary : Color.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if let note = row.quitNote {
                Text(verbatim: note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        footer {
            Text("The move carries on if you hide this.").font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Hide") { controller.hideAppStoreMove() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
        }
    }

    // MARK: Shared

    private func header(_ path: String, title: String, tone: AppStoreMovePrompt.Tone, route: AppStoreMovePrompt.Route?) -> some View {
        HStack(spacing: 14) {
            if let row = row(path) {
                AppIconView(path: row.path, fallback: row.icon, provider: controller.iconProvider, size: 56, revision: row.installedVersion)
                    .overlay(alignment: .bottomTrailing) { badge(tone).offset(x: 4, y: 4) }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: title).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let route {
                    HStack(spacing: 6) {
                        capsule(route == .toDeveloper ? Text("App Store") : Text("Developer's version"), filled: false)
                        Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
                        capsule(route == .toDeveloper ? Text("Developer's version") : Text("App Store"), filled: true)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(BrandAccent.color.opacity(0.08))
    }

    @ViewBuilder private func badge(_ tone: AppStoreMovePrompt.Tone) -> some View {
        switch tone {
        case .plain: EmptyView()
        case .success:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, Color.green).accessibilityHidden(true)
        case .problem:
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 20)).symbolRenderingMode(.palette)
                .foregroundStyle(Color.white, Color.orange).accessibilityHidden(true)
        }
    }

    private func capsule(_ text: Text, filled: Bool) -> some View {
        text.font(.caption.weight(.medium)).foregroundStyle(filled ? BrandAccent.color : Color.secondary)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Capsule().fill(filled ? BrandAccent.color.opacity(0.15) : Color.secondary.opacity(0.15)))
    }

    private func footer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }.frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 20).padding(.bottom, 20)
    }
}
