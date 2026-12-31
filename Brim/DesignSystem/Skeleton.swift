import SwiftUI

extension View {
    /// A soft light sweeping across placeholder shapes, so a page that is
    /// still loading looks like it is working rather than empty. Runs only
    /// while the placeholder is on screen, and is still under Reduce Motion.
    func shimmer() -> some View {
        modifier(Shimmer())
    }

    /// Shown only once a wait has lasted 150 ms. A result that arrives
    /// sooner replaces nothing, so a fast load never flashes placeholders.
    /// The words saying what is happening are elsewhere and immediate.
    func appearsAfterBriefWait() -> some View {
        modifier(BriefWait())
    }
}

private struct BriefWait: ViewModifier {
    @State private var waited = false

    func body(content: Content) -> some View {
        content
            .opacity(waited ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                waited = true
            }
    }
}

private struct Shimmer: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let period = 1.6
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: period) / period
                    GeometryReader { proxy in
                        LinearGradient(
                            colors: [.clear, Palette.shimmer, .clear], startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: proxy.size.width * 0.45)
                        .offset(x: proxy.size.width * (1.45 * phase - 0.45))
                    }
                }
                .mask(content)
                .allowsHitTesting(false)
            }
        }
    }
}

/// A placeholder bar for text that has not arrived yet.
struct SkeletonBar: View {
    var width: CGFloat
    var height: CGFloat = 9

    var body: some View {
        Capsule()
            .fill(Palette.well)
            .frame(width: width, height: height)
    }
}

/// Rows in the shape of the real ones while a list is first loading, so
/// nothing moves when content arrives.
struct SkeletonRows: View {
    var count = 7
    var showsTick = true
    var label = "Checking"

    var body: some View {
        rows
            .shimmer()
            .appearsAfterBriefWait()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    var rows: some View {
        VStack(spacing: 0) {
            ForEach(0 ..< count, id: \.self) { index in
                HStack(spacing: 12) {
                    if showsTick {
                        RoundedRectangle(cornerRadius: 4).fill(Palette.well).frame(width: 14, height: 14)
                    }
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Palette.well)
                        .frame(width: Metrics.rowIcon, height: Metrics.rowIcon)
                    VStack(alignment: .leading, spacing: 7) {
                        SkeletonBar(width: [150, 120, 170, 110, 140, 160, 125][index % 7])
                        SkeletonBar(width: [90, 110, 80, 100, 70, 95, 85][index % 7], height: 7)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    SkeletonBar(width: 54)
                }
                .padding(.horizontal, 12)
                .frame(height: Metrics.rowHeight)
            }
        }
    }
}

extension View {
    /// Results from the last scan while a new one runs: greyed and not
    /// clickable, because acting on rows being replaced could act on something
    /// no longer true.
    func refreshing(_ isRefreshing: Bool) -> some View {
        modifier(Refreshing(isRefreshing: isRefreshing))
    }

    /// Like `refreshing`, but the old rows stay usable. Only for pages where no
    /// action trusts the old rows.
    func refreshingBrowsable(_ isRefreshing: Bool) -> some View {
        modifier(BrowsableRefresh(isRefreshing: isRefreshing))
    }
}

extension View {
    /// Shared visual treatment, separate from whether old results are actionable.
    func refreshAppearance(_ isRefreshing: Bool) -> some View {
        modifier(RefreshAppearance(isRefreshing: isRefreshing))
    }
}

private struct RefreshAppearance: ViewModifier {
    let isRefreshing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .saturation(isRefreshing ? 0 : 1)
            .animation(reduceMotion ? nil : Motion.refresh(isRefreshing, reduceMotion: false), value: isRefreshing)
            .opacity(isRefreshing ? 0.4 : 1)
            .animation(Motion.refresh(isRefreshing, reduceMotion: reduceMotion), value: isRefreshing)
            .animation(nil, value: reduceMotion)
    }
}

private struct BrowsableRefresh: ViewModifier {
    let isRefreshing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(isRefreshing ? 0.7 : 1)
            .animation(Motion.refresh(isRefreshing, reduceMotion: reduceMotion), value: isRefreshing)
    }
}

private struct Refreshing: ViewModifier {
    let isRefreshing: Bool

    func body(content: Content) -> some View {
        content
            .refreshAppearance(isRefreshing)
            .disabled(isRefreshing)
            .allowsHitTesting(!isRefreshing)
    }
}
