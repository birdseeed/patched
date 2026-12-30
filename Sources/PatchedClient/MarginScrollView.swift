import SwiftUI

/// A vertical list that runs into its screen's margin, so its scroll bar sits in the margin instead of narrowing the
/// rows. The rows keep the margin inside it, less the width of a shown scroll bar (legacy scroll bars, which show with
/// a mouse or with "Show scroll bars: Always", take their width from the content), so the rows' trailing edge lines up
/// with the controls above the list whether or not a scroll bar is showing.
struct MarginScrollView<Content: View>: View {
    /// The screen's padding: every list screen uses `MarginScrollView.margin`.
    static var margin: CGFloat { 20 }

    private let content: Content
    @State private var frameWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    /// The width a shown scroll bar takes from the content: the scroll view's width less its content's.
    private var scrollerInset: CGFloat {
        guard frameWidth > 0, contentWidth > 0 else { return 0 }
        return min(Self.margin, max(0, frameWidth - contentWidth))
    }

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, Self.margin)
                .padding(.trailing, max(0, Self.margin - scrollerInset))
                .background(GeometryReader { inner in
                    Color.clear.preference(key: MarginScrollContentWidthKey.self, value: inner.size.width)
                })
        }
        // Measured on the scroll view itself, before it is widened into the margin.
        .background(GeometryReader { outer in
            Color.clear.preference(key: MarginScrollFrameWidthKey.self, value: outer.size.width)
        })
        .padding(.horizontal, -Self.margin)
        .onPreferenceChange(MarginScrollContentWidthKey.self) { contentWidth = $0 }
        .onPreferenceChange(MarginScrollFrameWidthKey.self) { frameWidth = $0 }
    }
}

private struct MarginScrollFrameWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct MarginScrollContentWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The label of a row's "…" menu: a 22 pt hit target, all of it clickable, with the smaller icon at its trailing end. The
/// symbol has a point of empty space around its circle, which is taken off so that the circle itself ends on the line.
struct MoreActionsIcon: View {
    var body: some View {
        Image(systemName: "ellipsis.circle").padding(.trailing, -1)
            .frame(minWidth: 22, minHeight: 22, alignment: .trailing).contentShape(Rectangle())
    }
}

extension View {
    /// The "…" actions menu on list rows, labelled with `MoreActionsIcon`: the bare icon in the accent colour, drawn right up to the trailing edge, where the
    /// divider and the buttons above the list end too. Everything on the right of a list screen ends on that one line.
    func moreActionsMenuStyle() -> some View {
        menuStyle(.button).buttonStyle(.plain).foregroundStyle(Color.accentColor).menuIndicator(.hidden).fixedSize()
            .help("More Actions")
    }

    /// The row of search and filter controls under a screen's header (Applications, History). One fixed height on
    /// every screen, so Export CSV… at its right-hand end sits in exactly the same place whichever controls share it.
    func listControlsRow() -> some View {
        frame(height: 28)
    }

    /// A tinted panel above the list. Its text starts and its buttons end where everything else on the screen does; only the
    /// tint reaches a little further, into the margin.
    func bannerPanel(_ tint: Color, verticalPadding: CGFloat = 10) -> some View {
        padding(.vertical, verticalPadding)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint).padding(.horizontal, -10))
    }
}
