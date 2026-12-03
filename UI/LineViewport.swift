import os
import PlainCore
import SwiftUI
import UIKit

struct LineViewport: UIViewControllerRepresentable {
    let rows: [TextRow]
    let version: Int
    let target: Int?
    let followsTail: Bool
    let tailClipsBeginning: Bool
    let wraps: Bool
    let textPointSize: CGFloat
    let highlights: [Int: [TextHighlight]]
    let onEdge: (Int, Int, Bool) -> Void
    let onContinuation: (TextRow) -> Void
    let onTextPointSize: (CGFloat) -> Void

    func makeUIViewController(context: Context) -> LineTableController {
        LineTableController()
    }

    func updateUIViewController(_ controller: LineTableController, context: Context) {
        controller.update(self)
    }
}

@MainActor
final class LineTableController: UITableViewController, UIGestureRecognizerDelegate {
    private var state: LineViewport?
    private var xOffset: CGFloat = 0
    private var panStart: CGFloat = 0
    private var isUpdating = false
    private var previousScrollY: CGFloat = 0
    private var reportedVisibleText = false
    private let signposter = OSSignposter(subsystem: "Plain", category: "Viewer")
    private var measuredHeights: [Int: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private var pinchStart: CGFloat = 15
    private var currentPointSize: CGFloat = 15
    private var liveTextPointSize: CGFloat?
    private let measuringLabel = UILabel()

    private var activePointSize: CGFloat {
        liveTextPointSize ?? state?.textPointSize ?? 15
    }

    private var contentWidth: CGFloat {
        tableView.insetsContentViewsToSafeArea
            ? max(0, tableView.bounds.width - tableView.safeAreaInsets.left - tableView.safeAreaInsets.right)
            : tableView.bounds.width
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(LineCell.self, forCellReuseIdentifier: LineCell.reuseIdentifier)
        tableView.separatorStyle = .none
        tableView.estimatedRowHeight = 0
        tableView.allowsSelection = true
        tableView.keyboardDismissMode = .onDrag
        tableView.accessibilityLabel = "File contents"
        tableView.accessibilityIdentifier = "lineViewport"

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchText(_:)))
        tableView.addGestureRecognizer(pinch)
        let horizontalPan = UIPanGestureRecognizer(target: self, action: #selector(panHorizontally(_:)))
        horizontalPan.delegate = self
        tableView.addGestureRecognizer(horizontalPan)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (controller: LineTableController, _: UITraitCollection) in
            controller.reloadKeepingPosition()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = contentWidth
        guard width != measuredWidth else { return }
        measuredWidth = width
        if state?.wraps == true { reloadKeepingPosition() }
    }

    func update(_ next: LineViewport) {
        loadViewIfNeeded()
        let previous = state
        let rowsChanged = previous?.version != next.version
        let textSizeChanged = liveTextPointSize == nil && currentPointSize != next.textPointSize
        let shouldReload = rowsChanged || previous?.wraps != next.wraps || textSizeChanged

        if shouldReload {
            let anchor = visibleAnchor()
            if textSizeChanged {
                currentPointSize = next.textPointSize
                measuredHeights.removeAll(keepingCapacity: true)
            } else {
                reuseMeasurements(from: previous, for: next)
            }
            state = next
            xOffset = next.wraps ? 0 : xOffset
            reload(rowsChanged ? next.target : nil, anchor: anchor)
        } else {
            state = next
            if previous?.highlights != next.highlights || previous?.followsTail != next.followsTail
                || previous?.tailClipsBeginning != next.tailClipsBeginning {
                for case let cell as LineCell in tableView.visibleCells {
                    guard let path = tableView.indexPath(for: cell) else { continue }
                    configure(cell, at: path.row)
                }
            }
        }
    }

    private func visibleAnchor() -> (line: Int64, offset: Int64, y: CGFloat)? {
        guard let rows = state?.rows,
              let path = tableView.indexPathsForVisibleRows?.min(),
              rows.indices.contains(path.row) else { return nil }
        let row = rows[path.row]
        return (row.lineNumber, row.byteOffset, tableView.contentOffset.y - tableView.rectForRow(at: path).minY)
    }

    private func reloadKeepingPosition() {
        measuredHeights.removeAll(keepingCapacity: true)
        reload(nil, anchor: visibleAnchor())
    }

    private func reuseMeasurements(from previous: LineViewport?, for next: LineViewport) {
        guard next.wraps, let previous, previous.wraps, !measuredHeights.isEmpty else {
            measuredHeights.removeAll(keepingCapacity: true)
            return
        }
        let oldIndices = Dictionary(uniqueKeysWithValues: previous.rows.enumerated().map { ($0.element.lineNumber, $0.offset) })
        var retained: [Int: CGFloat] = [:]
        for (index, row) in next.rows.enumerated() {
            guard let oldIndex = oldIndices[row.lineNumber], let height = measuredHeights[oldIndex] else { continue }
            let old = previous.rows[oldIndex]
            if old.byteOffset == row.byteOffset, old.text == row.text, old.isTruncated == row.isTruncated {
                retained[index] = height
            }
        }
        measuredHeights = retained
    }

    private func reload(_ target: Int?, anchor: (line: Int64, offset: Int64, y: CGFloat)?) {
        isUpdating = true
        defer {
            previousScrollY = tableView.contentOffset.y
            isUpdating = false
        }
        tableView.reloadData()
        tableView.layoutIfNeeded()
        guard let rows = state?.rows, !rows.isEmpty else { return }

        if let target, rows.indices.contains(target) {
            let position: UITableView.ScrollPosition = state?.followsTail == true ? .bottom : .top
            tableView.scrollToRow(at: IndexPath(row: target, section: 0), at: position, animated: false)
        } else if let anchor,
                  let index = rows.firstIndex(where: { $0.lineNumber == anchor.line && $0.byteOffset == anchor.offset }) {
            let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
            let inset = tableView.adjustedContentInset
            let top = -inset.top
            let bottom = max(top, tableView.contentSize.height - tableView.bounds.height + inset.bottom)
            tableView.contentOffset.y = min(bottom, max(top, rect.minY + min(anchor.y, rect.height)))
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        state?.rows.count ?? 0
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: LineCell.reuseIdentifier, for: indexPath)
        if let lineCell = cell as? LineCell { configure(lineCell, at: indexPath.row) }
        return cell
    }

    override func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        let font = LineCell.font(pointSize: activePointSize, compatibleWith: traitCollection)
        let minimum = ceil(font.lineHeight) + LineCell.verticalPadding * 2
        let gutter = LineCell.gutterWidth(for: font)
        let availableWidth = contentWidth
        guard let state, state.wraps, state.rows.indices.contains(indexPath.row),
              availableWidth > gutter + 32 else { return minimum }
        if let height = measuredHeights[indexPath.row] { return height }
        measuringLabel.font = font
        measuringLabel.numberOfLines = 0
        measuringLabel.lineBreakMode = .byCharWrapping
        measuringLabel.text = LineCell.displayText(state.rows[indexPath.row])
        let height = max(minimum, ceil(measuringLabel.sizeThatFits(CGSize(
            width: availableWidth - gutter - LineCell.trailingPadding,
            height: .greatestFiniteMagnitude
        )).height) + LineCell.verticalPadding * 2)
        measuredHeights[indexPath.row] = height
        return height
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let state, state.rows.indices.contains(indexPath.row) else { return }
        let row = state.rows[indexPath.row]
        if row.isTruncated { state.onContinuation(row) }
    }

    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard !reportedVisibleText, let rows = state?.rows,
              rows.indices.contains(indexPath.row), !rows[indexPath.row].text.isEmpty else { return }
        reportedVisibleText = true
        signposter.emitEvent("FirstVisibleText")
    }

    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isUpdating, tableView.isTracking || tableView.isDecelerating,
              let visible = tableView.indexPathsForVisibleRows, let first = visible.min(), let last = visible.max() else { return }
        let position = tableView.contentOffset.y
        let movingDown = position > previousScrollY
        defer { previousScrollY = position }
        guard position != previousScrollY else { return }
        state?.onEdge(first.row, last.row, movingDown)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard state?.wraps == false, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: tableView)
        return abs(velocity.x) > abs(velocity.y)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer === tableView.panGestureRecognizer
    }

    @objc private func pinchText(_ pinch: UIPinchGestureRecognizer) {
        guard let state else { return }
        switch pinch.state {
        case .began:
            pinchStart = activePointSize
        case .changed:
            let next = min(32, max(11, (pinchStart * pinch.scale * 2).rounded() / 2))
            guard next != activePointSize else { return }
            liveTextPointSize = next
            reloadKeepingPosition()
        case .ended:
            let finalSize = min(32, max(11, (pinchStart * pinch.scale * 2).rounded() / 2))
            liveTextPointSize = nil
            let changed = currentPointSize != finalSize
            currentPointSize = finalSize
            if changed { reloadKeepingPosition() }
            if finalSize != state.textPointSize { state.onTextPointSize(finalSize) }
        case .cancelled, .failed:
            let baseline = state.textPointSize
            let changed = currentPointSize != baseline || liveTextPointSize != nil
            liveTextPointSize = nil
            currentPointSize = baseline
            if changed { reloadKeepingPosition() }
        default:
            break
        }
    }

    @objc private func panHorizontally(_ pan: UIPanGestureRecognizer) {
        let visibleCells = tableView.visibleCells.compactMap { $0 as? LineCell }
        let maximum = visibleCells.map(\.maximumHorizontalOffset).max() ?? 0
        if pan.state == .began {
            panStart = visibleCells.map(\.effectiveHorizontalOffset).max() ?? xOffset
        }
        xOffset = min(maximum, max(0, panStart - pan.translation(in: tableView).x))
        for cell in visibleCells { cell.setHorizontalOffset(xOffset) }
    }

    private func configure(_ cell: LineCell, at index: Int) {
        guard let state, state.rows.indices.contains(index) else { return }
        cell.configure(
            state.rows[index],
            font: LineCell.font(pointSize: activePointSize, compatibleWith: traitCollection),
            wraps: state.wraps,
            highlights: state.highlights[index] ?? [],
            horizontalOffset: state.followsTail && state.tailClipsBeginning && index == state.rows.count - 1
                ? .greatestFiniteMagnitude : xOffset
        )
    }
}

private final class LineCell: UITableViewCell {
    static let reuseIdentifier = "LineCell"
    static let trailingPadding: CGFloat = 12
    static let verticalPadding: CGFloat = 3
    private let numberLabel = UILabel()
    private let textClip = UIView()
    private let lineLabel = UILabel()
    private var horizontalOffset: CGFloat = 0
    private var naturalWidth: CGFloat = 0
    private var wraps = false
    private var gutterWidth: CGFloat = 78

    var maximumHorizontalOffset: CGFloat { max(0, naturalWidth - textClip.bounds.width) }
    var effectiveHorizontalOffset: CGFloat { wraps ? 0 : min(horizontalOffset, maximumHorizontalOffset) }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        numberLabel.textAlignment = .right
        numberLabel.textColor = .secondaryLabel
        numberLabel.adjustsFontSizeToFitWidth = true
        numberLabel.minimumScaleFactor = 0.55
        textClip.clipsToBounds = true
        contentView.addSubview(numberLabel)
        contentView.addSubview(textClip)
        textClip.addSubview(lineLabel)
        isAccessibilityElement = true
        numberLabel.isAccessibilityElement = false
        lineLabel.isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func font(pointSize: CGFloat, compatibleWith traits: UITraitCollection) -> UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedSystemFont(ofSize: pointSize, weight: .regular),
            compatibleWith: traits
        )
    }

    static func gutterWidth(for font: UIFont) -> CGFloat {
        max(72, min(128, ceil(font.lineHeight * 4)))
    }

    static func displayText(_ row: TextRow) -> String {
        row.isTruncated ? row.text + "  …" : row.text
    }

    func configure(_ row: TextRow, font: UIFont, wraps: Bool, highlights: [TextHighlight], horizontalOffset: CGFloat) {
        self.wraps = wraps
        self.horizontalOffset = horizontalOffset
        gutterWidth = Self.gutterWidth(for: font)
        numberLabel.font = font
        numberLabel.text = String(row.lineNumber + 1)
        lineLabel.numberOfLines = wraps ? 0 : 1
        lineLabel.lineBreakMode = wraps ? .byCharWrapping : .byClipping
        let display = Self.displayText(row)
        let attributed = NSMutableAttributedString(string: display, attributes: [
            .font: font,
            .foregroundColor: UIColor.label
        ])
        for highlight in highlights where NSMaxRange(highlight.range) <= attributed.length {
            attributed.addAttribute(.foregroundColor, value: highlight.kind.color, range: highlight.range)
        }
        lineLabel.attributedText = attributed
        naturalWidth = wraps ? 0 : ceil(attributed.size().width)
        accessibilityLabel = "Line \(row.lineNumber + 1)"
        accessibilityIdentifier = "fileLine-\(row.lineNumber + 1)"
        accessibilityValue = row.text
        accessibilityTraits = row.isTruncated ? [.staticText, .button] : .staticText
        accessibilityHint = row.isTruncated ? "Double-tap to read the next part of this line." : nil
        selectionStyle = row.isTruncated ? .default : .none
        setNeedsLayout()
    }

    func setHorizontalOffset(_ offset: CGFloat) {
        horizontalOffset = offset
        positionText()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = contentView.bounds.height
        let baselineHeight = min(height, ceil(numberLabel.font.lineHeight) + Self.verticalPadding * 2)
        numberLabel.frame = CGRect(x: 4, y: 0, width: gutterWidth - 14, height: baselineHeight)
        textClip.frame = CGRect(
            x: gutterWidth, y: Self.verticalPadding,
            width: max(0, contentView.bounds.width - gutterWidth - Self.trailingPadding),
            height: max(0, height - Self.verticalPadding * 2)
        )
        positionText()
    }

    private func positionText() {
        let width = textClip.bounds.width
        lineLabel.frame = CGRect(
            x: -effectiveHorizontalOffset, y: 0, width: max(width, naturalWidth), height: textClip.bounds.height
        )
    }
}
