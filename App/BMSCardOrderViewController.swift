import UIKit

/// Reorders visible fields without changing the selected metrics or BLE session.
final class BMSCardOrderViewController: UITableViewController {
    private var fields: [ANTBMSCardConfiguration.Field]
    private let onMove: (ANTBMSCardConfiguration.Field, Int) -> Void

    init(fields: [ANTBMSCardConfiguration.Field], onMove: @escaping (ANTBMSCardConfiguration.Field, Int) -> Void) {
        self.fields = fields; self.onMove = onMove
        super.init(style: .plain)
        title = "字段顺序"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = Native.Color.canvas
        tableView.backgroundView = Native.AtmosphereView()
        tableView.separatorStyle = .none
        tableView.setEditing(true, animated: false)
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { fields.count }
    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let label = UILabel()
        label.text = "已显示的字段"
        label.font = Native.Font.label
        label.textColor = Native.Color.ink2
        let container = UIView()
        container.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Native.Space.pageList + Native.Space.panelPad),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Native.Space.pageList),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        return container
    }
    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { 40 }
    override func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? {
        let label = UILabel()
        label.text = "拖动右侧手柄调整顺序，从左到右排布，超过三项自动分为两行。修改后立即生效并保存。"
        label.font = UIFontMetrics.default.scaledFont(for: Native.Font.subline)
        label.textColor = Native.Color.ink2
        label.numberOfLines = 0
        let container = UIView()
        container.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Native.Space.pageList + Native.Space.panelPad),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Native.Space.pageList),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        return container
    }
    override func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat { UITableView.automaticDimension }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let field = fields[indexPath.row]
        var content = cell.defaultContentConfiguration(); content.text = field.title
        cell.contentConfiguration = content
        cell.showsReorderControl = true; cell.selectionStyle = .none
        cell.backgroundColor = .clear
        cell.tintColor = Native.Color.tint
        cell.layoutMargins = UIEdgeInsets(top: 8, left: Native.Space.pageList + Native.Space.panelPad,
                                          bottom: 8, right: Native.Space.pageList + Native.Space.panelPad)
        let position: Native.SectionPosition = fields.count == 1 ? .single
            : indexPath.row == 0 ? .top : indexPath.row == fields.count - 1 ? .bottom : .middle
        cell.backgroundView = Native.sectionBackground(position: position)
        let selectedBackground = Native.sectionBackground(position: position)
        selectedBackground.backgroundColor = Native.Color.well
        cell.selectedBackgroundView = selectedBackground
        if indexPath.row < fields.count - 1 {
            let line = Native.hairline()
            cell.contentView.addSubview(line)
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: Native.Space.pageList + 60),
                line.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -Native.Space.pageList),
                line.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor),
            ])
        }
        cell.accessibilityValue = "第 \(indexPath.row + 1) 项，共 \(fields.count) 项"
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "上移") { [weak self] _ in self?.move(field, offset: -1) ?? false },
            UIAccessibilityCustomAction(name: "下移") { [weak self] _ in self?.move(field, offset: 1) ?? false }
        ]
        return cell
    }
    override func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle { .none }
    override func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }
    override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool { fields.count > 1 }
    override func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
        let field = fields.remove(at: source.row); fields.insert(field, at: destination.row)
        onMove(field, destination.row)
        tableView.reloadData()
    }
    private func move(_ field: ANTBMSCardConfiguration.Field, offset: Int) -> Bool {
        guard let source = fields.firstIndex(of: field), fields.indices.contains(source + offset) else { return false }
        fields.remove(at: source); fields.insert(field, at: source + offset)
        onMove(field, source + offset); tableView.reloadData()
        return true
    }
}
