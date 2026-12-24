import SwiftUI

/// The window's one repeated form: a card with a machine-stamped label.
///
/// Card anatomy from the design system - elevated surface, generous radius, hairline
/// seam, uppercase eyebrow. No shadow: the system says never to separate a surface with
/// shadow alone, and the border plus elevation already do it.
struct Panel<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Brand.Space.s3) {
            Text(title.uppercased())
                .font(Brand.mono(11, .semibold))
                .tracking(1.4)
                .foregroundStyle(Brand.accent)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Brand.Space.s5)
        .background(Brand.panel, in: RoundedRectangle(cornerRadius: Brand.Radius.lg))
        .overlay(
            RoundedRectangle(cornerRadius: Brand.Radius.lg)
                .strokeBorder(Brand.hairline, lineWidth: 1)
        )
    }
}

/// One reading on the cluster. Tabular figures so a live number does not jitter.
struct Readout: View {
    var label: String
    var value: String

    var body: some View {
        HStack {
            Text(label)
                .font(Brand.mono(12))
                .foregroundStyle(Brand.textSubtle)
            Spacer()
            Text(value)
                .font(Brand.mono(13, .medium))
                .foregroundStyle(Brand.text)
        }
    }
}
