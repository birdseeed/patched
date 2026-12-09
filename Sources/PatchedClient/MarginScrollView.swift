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

extension View {
    /// The "…" actions menu on list rows: the bare icon in the accent colour with no button padding, so its edge lines
    /// up with the trailing edge of the controls above the list.
    func moreActionsMenuStyle() -> some View {
        // A 22 pt hit target (the bare icon is smaller) that the icon stays centred in, whole of it clickable.
        // The spacer uses this too, so the widths stay equal.
        menuStyle(.button).buttonStyle(.plain).foregroundStyle(Color.accentColor).menuIndicator(.hidden)
            .frame(minWidth: 22, minHeight: 22).contentShape(Rectangle()).fixedSize()
            .help("More Actions")
    }
}

/// An invisible stand-in for a row's "…" menu, the same width, for a header whose buttons should line up with the
/// rows' buttons rather than with the menu.
struct MoreActionsMenuSpacer: View {
    var body: some View {
        Menu {} label: { Image(systemName: "ellipsis.circle") }
            .moreActionsMenuStyle()
            .hidden().disabled(true).accessibilityHidden(true)
    }
}

extension View {
    /// The row of search and filter controls under a screen's header (Applications, History). One fixed height on
    /// every screen, so Export CSV… at its right-hand end sits in exactly the same place whichever controls share it.
    func listControlsRow() -> some View {
        frame(height: 28)
    }

    /// A tinted line above the list (Patched's own update, What's new, the self-update offer): its buttons end where
    /// the header's and the rows' buttons end, short of the rows' "…" menu, while its background still runs to the margin.
    func bannerInsetsAlignedWithRowButtons() -> some View {
        HStack(spacing: 0) {
            self
            MoreActionsMenuSpacer().padding(.leading, 12)
        }
        .padding(.leading, 10).padding(.vertical, 6)
    }
}
