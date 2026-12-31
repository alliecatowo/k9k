import SwiftUI

/// Compact wrapping button-row layout so recovery action bars never clip inside
/// narrow inspectors or compact browser widths.
struct WrappingHStackLayout: Layout {
    enum Alignment: Sendable {
        case leading
        case center
        case trailing
    }

    var alignment: Alignment = .leading
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = computeRows(proposalWidth: proposal.width, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.enumerated().reduce(CGFloat(0)) { total, item in
            total + item.element.height + (item.offset > 0 ? verticalSpacing : 0)
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(proposalWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x: CGFloat
            switch alignment {
            case .leading:
                x = bounds.minX
            case .center:
                x = bounds.minX + max(0, (bounds.width - row.width) / 2)
            case .trailing:
                x = bounds.maxX - row.width
            }
            for item in row.items {
                let itemY = y + (row.height - item.size.height) / 2
                item.subview.place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(proposalWidth: CGFloat?, subviews: Subviews) -> [Row] {
        let maxWidth: CGFloat = if let width = proposalWidth, width.isFinite {
            max(0, width)
        } else {
            .infinity
        }
        var rows: [Row] = []
        var current = Row()

        for subview in subviews {
            let idealSize = subview.sizeThatFits(.unspecified)
            let effectiveSize: CGSize = if maxWidth.isFinite, idealSize.width > maxWidth {
                subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            } else {
                idealSize
            }
            let neededWidth = current.items.isEmpty ? effectiveSize.width : (current.width + horizontalSpacing + effectiveSize.width)

            if !current.items.isEmpty, neededWidth > maxWidth {
                rows.append(current)
                current = Row()
            }
            if !current.items.isEmpty {
                current.width += horizontalSpacing
            }
            current.items.append(RowItem(subview: subview, size: effectiveSize))
            current.width += effectiveSize.width
            current.height = max(current.height, effectiveSize.height)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}
