import SwiftUI

struct SheetHeading<Subtitle: View, Trailing: View>: View {
    enum Size: Sendable {
        case regular
        case compact

        var badgeSize: CGFloat {
            switch self {
            case .regular: 42
            case .compact: 40
            }
        }

        var iconSize: CGFloat {
            switch self {
            case .regular: 20
            case .compact: 18
            }
        }

        var spacing: CGFloat {
            switch self {
            case .regular: 14
            case .compact: 12
            }
        }
    }

    let title: String
    let symbol: String
    let size: Size
    let badgeStyle: AnyShapeStyle?
    let showsDivider: Bool
    @ViewBuilder let subtitle: Subtitle
    @ViewBuilder let trailing: Trailing

    init(
        title: String,
        symbol: String,
        size: Size = .regular,
        badgeStyle: AnyShapeStyle? = nil,
        showsDivider: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.symbol = symbol
        self.size = size
        self.badgeStyle = badgeStyle
        self.showsDivider = showsDivider
        self.subtitle = subtitle()
        self.trailing = trailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: size.spacing) {
                Image(systemName: symbol)
                    .font(.system(size: size.iconSize, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: size.badgeSize, height: size.badgeSize)
                    .background(badgeStyle ?? AnyShapeStyle(Color.accentColor.gradient),
                                in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(size == .compact ? .title3.bold() : .title2.bold())
                    subtitle
                        .font(size == .compact ? .callout : .body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if Trailing.self != EmptyView.self {
                    Spacer(minLength: 8)
                    trailing
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsDivider {
                Divider()
            }
        }
    }
}

extension SheetHeading where Subtitle == Text, Trailing == EmptyView {
    init(
        title: String,
        symbol: String,
        detail: String,
        size: Size = .regular,
        badgeStyle: AnyShapeStyle? = nil,
        showsDivider: Bool = false
    ) {
        self.init(title: title, symbol: symbol, size: size, badgeStyle: badgeStyle, showsDivider: showsDivider) {
            Text(detail)
        } trailing: {
            EmptyView()
        }
    }
}

struct PanelFooter<Leading: View, Actions: View>: View {
    let showsDivider: Bool
    let spacing: CGFloat
    @ViewBuilder let leading: Leading
    @ViewBuilder let actions: Actions

    init(
        showsDivider: Bool = true,
        spacing: CGFloat = 14,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder actions: () -> Actions
    ) {
        self.showsDivider = showsDivider
        self.spacing = spacing
        self.leading = leading()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: spacing) {
            if showsDivider {
                Divider()
            }
            #if os(iOS) || os(visionOS)
            ViewThatFits(in: .horizontal) {
                actionRow.fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                VStack(alignment: .leading, spacing: 10) {
                    leading
                    HStack(spacing: 10) { actions }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            #else
            actionRow
            #endif
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            leading
            Spacer(minLength: 8)
            actions
        }
    }
}

extension PanelFooter where Leading == EmptyView {
    init(
        showsDivider: Bool = true,
        spacing: CGFloat = 14,
        @ViewBuilder actions: () -> Actions
    ) {
        self.init(showsDivider: showsDivider, spacing: spacing, leading: { EmptyView() }, actions: actions)
    }
}

extension View {
    func panelForm(width: CGFloat) -> some View {
        #if os(visionOS)
        ScrollView {
            self.frame(maxWidth: width, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationSizing(.form)
        #elseif os(iOS)
        ScrollView {
            self.frame(maxWidth: width, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .presentationSizing(.form)
        #else
        padding(24).frame(width: width)
        #endif
    }
}
