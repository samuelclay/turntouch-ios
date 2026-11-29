//
//  TTModeTwinklyOptions.swift
//  Turn Touch iOS
//
//  Created by Samuel Clay on 11/28/26.
//  Copyright © 2026 Turn Touch. All rights reserved.
//
//  Options views for Twinkly, built in code so no nibs are needed. The options
//  panel looks up "<Mode>Options" and "<Action>Options" classes by name and
//  passes a nib name, which these classes ignore.
//

import UIKit

let twinklyInk = UIColor.black
let twinklyMuted = UIColor(hex: 0x808AA0)
let twinklyBlue = UIColor(hex: 0x007AFF)

func twinklyFont(_ size: CGFloat) -> UIFont {
    return UIFont(name: "Effra", size: size) ?? .systemFont(ofSize: size)
}

// MARK: - Base

class TTModeTwinklyOptionsBase: TTOptionsDetailViewController {

    let stack = UIStackView()
    private var stackTop: NSLayoutConstraint!
    private var stackBottom: NSLayoutConstraint!
    private var signature: String?
    private var observer: NSObjectProtocol?

    required init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
    }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .white
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        stackTop = stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20)
        stackBottom = view.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 22)
        // An empty stack has no height of its own.
        let collapsed = stack.heightAnchor.constraint(equalToConstant: 0)
        collapsed.priority = UILayoutPriority(1)
        NSLayoutConstraint.activate([
            stackTop, stackBottom, collapsed,
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -2),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observer = NotificationCenter.default.addObserver(forName: TTModeTwinkly.didChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.twinklyDidChange()
        }
        rebuild()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appDelegate().mainViewController.adjustOptionsHeight(view)
    }

    private func twinklyDidChange() {
        if let signature = contentSignature(), signature == self.signature { return }
        rebuild()
    }

    /// Subclasses return a summary of what they display, so status updates that
    /// don't change it leave the controls alone. nil rebuilds on every change.
    func contentSignature() -> String? {
        return nil
    }

    func rebuild() {
        signature = contentSignature()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        buildContent()
        let empty = stack.arrangedSubviews.isEmpty
        stackTop.constant = empty ? 0 : 20
        stackBottom.constant = empty ? 0 : 22
        view.setNeedsLayout()
        if view.window != nil {
            view.layoutIfNeeded()
            appDelegate().mainViewController.adjustOptionsHeight(view)
        }
    }

    func buildContent() {
    }

    // MARK: Views

    func label(_ text: String, size: CGFloat = 13, color: UIColor = twinklyInk, lines: Int = 1) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = twinklyFont(size)
        label.textColor = color
        label.numberOfLines = lines
        label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        return label
    }

    func button(_ title: String, size: CGFloat = 13, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = twinklyFont(size)
        button.titleLabel?.numberOfLines = 0
        button.titleLabel?.textAlignment = .center
        button.addTarget(self, action: action, for: .touchUpInside)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return button
    }

    func spinner() -> UIActivityIndicatorView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = .gray
        spinner.startAnimating()
        return spinner
    }

    /// A view centered in the stack's width at its natural size.
    func centered(_ view: UIView) -> UIView {
        let container = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            view.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            view.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor),
        ])
        return container
    }

    func refreshButtonTitles() {
        appDelegate().mainViewController.actionDiamondView.redraw()
        appDelegate().mainViewController.actionTitleView.setNeedsDisplay()
    }

    /// The front-most controller, for presenting pickers.
    var presenter: UIViewController {
        var presenter: UIViewController = appDelegate().mainViewController
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        return presenter
    }
}

// MARK: - Mode options

private final class TTTwinklyStatusDot: UIView {
    init(color: UIColor) {
        super.init(frame: .zero)
        backgroundColor = color
        layer.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 10).isActive = true
        heightAnchor.constraint(equalToConstant: 10).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Search for lights and show each group's and light's status.
class TTModeTwinklyOptions: TTModeTwinklyOptionsBase {

    override func viewDidLoad() {
        super.viewDidLoad()
        TTModeTwinkly.refreshDevices()
    }

    override func buildContent() {
        let state = TTModeTwinkly.twinklyState
        let devices = TTModeTwinkly.devices

        // Shown in place of an action's options until a light is found; switch over once one is.
        if !devices.isEmpty && menuType == .menu_ACTION && action?.batchActionKey == nil {
            DispatchQueue.main.async {
                appDelegate().mainViewController.optionsView.redrawOptions()
            }
        }

        if devices.isEmpty {
            if state == .searching {
                stack.addArrangedSubview(centered(spinner()))
                stack.addArrangedSubview(centeredLabel(TTText("Searching for Twinkly lights..."), size: 15, color: twinklyInk))
                stack.addArrangedSubview(centeredLabel(TTText("Looking on your Wi-Fi network."), size: 13, color: twinklyMuted))
            } else {
                let title = TTModeTwinkly.lastSearchMessage ?? TTText("Find your Twinkly lights")
                let hint = UIDevice.current.userInterfaceIdiom == .pad ?
                    TTText("Make sure your Twinkly lights are plugged in and connected to the same Wi-Fi network as this iPad.") :
                    TTText("Make sure your Twinkly lights are plugged in and connected to the same Wi-Fi network as this iPhone.")
                stack.addArrangedSubview(centeredLabel(title, size: 15, color: twinklyInk))
                stack.addArrangedSubview(centeredLabel(hint, size: 13, color: twinklyMuted))
                let search = button(TTText("Search for Twinkly lights"), size: 15, action: #selector(search(_:)))
                search.accessibilityIdentifier = "twinkly-search"
                stack.addArrangedSubview(search)
            }
            return
        }

        let groups = TTModeTwinkly.groups()
        if !groups.isEmpty {
            stack.addArrangedSubview(section(TTText("Groups"), rows: groups.map { row(for: $0) }))
        }
        stack.addArrangedSubview(section(groups.isEmpty ? nil : TTText("Lights"), rows: devices.map { row(for: $0) }))

        if state == .searching {
            let searching = UIStackView(arrangedSubviews: [spinner(), label(TTText("Searching for Twinkly lights..."), color: twinklyMuted)])
            searching.spacing = 8
            searching.alignment = .center
            stack.addArrangedSubview(centered(searching))
        } else {
            let search = button(TTText("Search for new lights"), action: #selector(search(_:)))
            search.accessibilityIdentifier = "twinkly-search"
            let newGroup = button(TTText("New group..."), action: #selector(newGroup(_:)))
            newGroup.accessibilityIdentifier = "twinkly-new-group"
            let buttons = UIStackView(arrangedSubviews: [search, newGroup])
            buttons.distribution = .fillEqually
            buttons.spacing = 12
            stack.addArrangedSubview(buttons)
        }
    }

    private func centeredLabel(_ text: String, size: CGFloat, color: UIColor) -> UILabel {
        let label = self.label(text, size: size, color: color, lines: 0)
        label.textAlignment = .center
        return label
    }

    private func section(_ title: String?, rows: [UIView]) -> UIStackView {
        let section = UIStackView()
        section.axis = .vertical
        section.spacing = 4
        if let title = title {
            let header = label(title, color: twinklyMuted)
            header.accessibilityTraits = .header
            section.addArrangedSubview(header)
        }
        rows.forEach { section.addArrangedSubview($0) }
        return section
    }

    private func status(for device: TTModeTwinklyDevice) -> String {
        if !device.reachable {
            return device.checked ? TTText("Not responding") : TTText("Checking...")
        }
        if !device.isOn { return TTText("Off") }
        var parts = [TTText("On")]
        if let effect = device.currentEffectName, !effect.isEmpty { parts.append(effect) }
        if device.brightness >= 0 { parts.append("\(device.brightness)%") }
        return parts.joined(separator: " · ")
    }

    private func status(for group: TTTwinklyGroup) -> String {
        let members = TTModeTwinkly.devices(in: group)
        let count = TTText("Lights: {0}", members.count)
        if members.isEmpty { return count }
        let on = members.filter { $0.reachable && $0.isOn }.count
        let state = on == 0 ? TTText("Off") : on == members.count ? TTText("On") : TTText("Partly on")
        return [count, state].joined(separator: " · ")
    }

    private func rowButton(_ title: String, hint: String? = nil, handler: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = twinklyFont(13)
        button.tintColor = twinklyMuted
        button.accessibilityHint = hint
        button.addAction(UIAction { _ in handler() }, for: .touchUpInside)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func statusRow(color: UIColor, title: String, status: String, buttons: [UIButton]) -> UIView {
        let dot = TTTwinklyStatusDot(color: color)
        let name = label(title, size: 15)
        let detail = label(status, size: 12, color: twinklyMuted)
        let text = UIStackView(arrangedSubviews: [name, detail])
        text.axis = .vertical
        text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [dot, text] + buttons)
        row.alignment = .center
        row.spacing = 12
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        row.isAccessibilityElement = false
        text.isAccessibilityElement = true
        // VoiceOver reads the name, then its status.
        text.accessibilityLabel = title
        text.accessibilityValue = status
        return row
    }

    private func row(for group: TTTwinklyGroup) -> UIView {
        let members = TTModeTwinkly.devices(in: group)
        let anyOn = members.contains { $0.reachable && $0.isOn }
        let allMissing = !members.isEmpty && members.allSatisfy { !$0.reachable && $0.checked }
        let color: UIColor = anyOn ? .systemGreen : allMissing ? .systemRed : UIColor(white: 0.78, alpha: 1)
        var buttons: [UIButton] = []
        if group.isCustom {
            buttons.append(rowButton(TTText("Edit")) { [weak self] in self?.showEditor(for: group) })
            buttons.append(rowButton(TTText("Delete")) { TTModeTwinkly.deleteGroup(group) })
        } else {
            buttons.append(rowButton(TTText("Rename"), hint: TTText("These lights are synced as a group in the Twinkly app.")) { [weak self] in
                self?.showEditor(for: group)
            })
        }
        return statusRow(color: color, title: group.name.isEmpty ? TTText("Group") : group.name,
                         status: status(for: group), buttons: buttons)
    }

    private func row(for device: TTModeTwinklyDevice) -> UIView {
        let color: UIColor = !device.reachable ? (device.checked ? .systemRed : UIColor(white: 0.78, alpha: 1)) :
                             device.isOn ? .systemGreen : UIColor(white: 0.78, alpha: 1)
        let forget = rowButton(TTText("Forget"), hint: TTText("Stop controlling this light. Searching again finds it.")) {
            TTModeTwinkly.forgetDevice(device)
        }
        forget.accessibilityIdentifier = device.identifier
        return statusRow(color: color, title: device.name, status: status(for: device), buttons: [forget])
    }

    private func showEditor(for group: TTTwinklyGroup?) {
        let navigation = UINavigationController(rootViewController: TTTwinklyGroupEditor(group: group))
        navigation.modalPresentationStyle = .formSheet
        presenter.present(navigation, animated: true)
    }

    @objc private func search(_ sender: Any) {
        TTModeTwinkly.searchForDevices()
    }

    @objc private func newGroup(_ sender: Any) {
        showEditor(for: nil)
    }
}

// MARK: - Checklist rows

private final class TTTwinklyCheckRow: UIControl {
    let identifier: String
    private let title = UILabel()
    private let check = UIImageView(image: UIImage(systemName: "checkmark"))

    init(title text: String, identifier: String, checked: Bool, detail: String? = nil) {
        self.identifier = identifier
        super.init(frame: .zero)
        title.text = text
        title.font = twinklyFont(15)
        title.textColor = twinklyInk
        let labels = UIStackView(arrangedSubviews: [title])
        labels.axis = .vertical
        labels.spacing = 2
        if let detail = detail {
            let detailLabel = UILabel()
            detailLabel.text = detail
            detailLabel.font = twinklyFont(12)
            detailLabel.textColor = twinklyMuted
            detailLabel.numberOfLines = 0
            labels.addArrangedSubview(detailLabel)
        }
        check.tintColor = twinklyBlue
        check.contentMode = .scaleAspectFit
        check.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [labels, check])
        row.alignment = .center
        row.spacing = 12
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        isAccessibilityElement = true
        accessibilityLabel = text
        accessibilityHint = detail
        // Property observers don't run for assignments in the class's own initializer.
        isChecked = checked
        update()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isChecked = false {
        didSet { update() }
    }

    override var isEnabled: Bool {
        didSet { update() }
    }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? UIColor(white: 0.95, alpha: 1) : .clear }
    }

    private func update() {
        check.alpha = isChecked ? (isEnabled ? 1 : 0.4) : 0
        title.alpha = isEnabled ? 1 : 0.5
        var traits: UIAccessibilityTraits = [.button]
        if isChecked { traits.insert(.selected) }
        if !isEnabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }
}

// MARK: - Group editor

/// Names a group and, for groups made in Turn Touch, chooses its lights.
private final class TTTwinklyGroupEditor: UIViewController, UITextFieldDelegate {
    private let group: TTTwinklyGroup?
    private let nameField = UITextField()
    private var rows: [TTTwinklyCheckRow] = []
    private var isCustom: Bool { return group?.isCustom ?? true }

    init(group: TTTwinklyGroup?) {
        self.group = group
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = .white
        title = group == nil ? TTText("New group") : isCustom ? TTText("Edit group") : TTText("Rename group")
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: TTText("Cancel"), style: .plain, target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: TTText("Save"), style: .prominent, target: self, action: #selector(save))

        let message = UILabel()
        message.text = isCustom ? TTText("Name the group and choose its lights.") :
                                  TTText("These lights are synced as a group in the Twinkly app, which manages its lights.")
        message.font = twinklyFont(14)
        message.textColor = twinklyMuted
        message.numberOfLines = 0

        nameField.text = group?.name
        nameField.placeholder = TTText("Group name")
        nameField.font = twinklyFont(16)
        nameField.borderStyle = .roundedRect
        nameField.clearButtonMode = .whileEditing
        nameField.returnKeyType = .done
        nameField.delegate = self
        nameField.accessibilityIdentifier = "twinkly-group-name"
        nameField.heightAnchor.constraint(equalToConstant: 44).isActive = true

        let content = UIStackView(arrangedSubviews: [message, nameField])
        content.axis = .vertical
        content.spacing = 16
        if isCustom {
            let lights = UIStackView()
            lights.axis = .vertical
            let header = UILabel()
            header.text = TTText("Lights")
            header.font = twinklyFont(13)
            header.textColor = twinklyMuted
            header.accessibilityTraits = .header
            lights.addArrangedSubview(header)
            for device in TTModeTwinkly.devices {
                let row = TTTwinklyCheckRow(title: device.name, identifier: device.identifier,
                                            checked: group?.lights.contains(device.identifier) ?? false)
                row.addTarget(self, action: #selector(toggle(_:)), for: .touchUpInside)
                rows.append(row)
                lights.addArrangedSubview(row)
            }
            content.addArrangedSubview(lights)
        }

        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(content)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            content.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
        updateSave()
    }

    private var chosenLights: [String] {
        return rows.filter { $0.isChecked }.map { $0.identifier }
    }

    private func updateSave() {
        // A group made in Turn Touch needs at least one light.
        navigationItem.rightBarButtonItem?.isEnabled = !isCustom || !chosenLights.isEmpty
    }

    @objc private func toggle(_ sender: TTTwinklyCheckRow) {
        sender.isChecked.toggle()
        updateSave()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    @objc private func cancel() {
        dismiss(animated: true)
    }

    @objc private func save() {
        let lights = chosenLights
        if isCustom && lights.isEmpty {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        let name = (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        TTModeTwinkly.saveGroup(named: name.isEmpty ? (isCustom ? TTText("Group") : "") : name,
                                lights: lights, groupId: group?.id)
        dismiss(animated: true)
    }
}

// MARK: - Action options

/// Choose which groups and lights an action controls.
class TTModeTwinklyActionOptions: TTModeTwinklyOptionsBase {

    override func contentSignature() -> String? {
        // Rebuild when lights, groups or effects change, not on every status update.
        var parts: [String] = []
        for device in TTModeTwinkly.devices {
            parts.append(device.identifier)
            parts.append(device.name)
            parts.append(contentsOf: device.effects.map { $0.id })
        }
        for group in TTModeTwinkly.groups() {
            parts.append(group.id)
            parts.append(group.name)
            parts.append(contentsOf: group.lights)
        }
        return parts.joined(separator: "|")
    }

    func selectedDevices() -> [TTModeTwinklyDevice] {
        return TTModeTwinkly.devices(forSelection: action.optionValue(TTModeTwinkly.kSelectedDevices))
    }

    override func buildContent() {
        buildActionContent()

        let devices = TTModeTwinkly.devices
        let groups = TTModeTwinkly.groups()
        if devices.count < 2 && groups.isEmpty { return }

        let selection = TTModeTwinkly.savedSelection(action.optionValue(TTModeTwinkly.kSelectedDevices))
        var viaGroups = Set<String>()
        let rows = UIStackView()
        rows.axis = .vertical
        if !groups.isEmpty {
            rows.addArrangedSubview(sectionLabel(TTText("Groups")))
            for group in groups {
                let selected = selection?.contains(group.id) ?? false
                if selected { viaGroups.formUnion(group.lights) }
                rows.addArrangedSubview(checkRow(title: group.name.isEmpty ? TTText("Group") : group.name,
                                                 identifier: group.id, checked: selected))
            }
            if let last = rows.arrangedSubviews.last { rows.setCustomSpacing(12, after: last) }
        }
        rows.addArrangedSubview(sectionLabel(TTText("Lights")))
        for device in devices {
            let inGroup = viaGroups.contains(device.identifier) && !(selection?.contains(device.identifier) ?? false)
            let checked = selection == nil || selection!.contains(device.identifier) || inGroup
            let row = checkRow(title: device.name, identifier: device.identifier, checked: checked,
                               detail: inGroup ? TTText("Included in a selected group.") : nil)
            row.isEnabled = !inGroup
            rows.addArrangedSubview(row)
        }
        stack.addArrangedSubview(rows)
    }

    private func sectionLabel(_ text: String) -> UILabel {
        let header = label(text, color: twinklyMuted)
        header.accessibilityTraits = .header
        return header
    }

    private func checkRow(title: String, identifier: String, checked: Bool, detail: String? = nil) -> TTTwinklyCheckRow {
        let row = TTTwinklyCheckRow(title: title, identifier: identifier, checked: checked, detail: detail)
        row.addTarget(self, action: #selector(toggleItem(_:)), for: .touchUpInside)
        return row
    }

    func buildActionContent() {
    }

    @objc private func toggleItem(_ sender: TTTwinklyCheckRow) {
        switch TTModeTwinkly.selection(action.optionValue(TTModeTwinkly.kSelectedDevices),
                                       setting: sender.identifier, on: !sender.isChecked) {
        case .rejected:
            // A button always controls at least one light.
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        case .everyLight:
            // Saving no selection means every light, including lights found later.
            action.removeActionOption(TTModeTwinkly.kSelectedDevices)
        case .items(let items):
            action.changeActionOption(TTModeTwinkly.kSelectedDevices, to: items)
        }
        rebuild()
    }
}

class TTModeTwinklyToggleOptions: TTModeTwinklyActionOptions {}
class TTModeTwinklyTurnOnOptions: TTModeTwinklyActionOptions {}
class TTModeTwinklyTurnOffOptions: TTModeTwinklyActionOptions {}
class TTModeTwinklyNextEffectOptions: TTModeTwinklyActionOptions {}
class TTModeTwinklyRaiseBrightnessOptions: TTModeTwinklyActionOptions {}
class TTModeTwinklyLowerBrightnessOptions: TTModeTwinklyActionOptions {}

/// A row like the Nanoleaf options: tap icon, label, control, and an accessory column.
private func tapRow(image: String, title: UILabel, labelWidth: CGFloat, control: UIView, accessory: UIView?) -> UIStackView {
    let icon = UIImageView(image: UIImage(named: image))
    icon.contentMode = .scaleAspectFit
    icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 30).isActive = true
    title.widthAnchor.constraint(equalToConstant: ceil(labelWidth)).isActive = true
    control.setContentHuggingPriority(.defaultLow, for: .horizontal)
    control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    var views: [UIView] = [icon, title, control]
    if let accessory = accessory { views.append(accessory) }
    let row = UIStackView(arrangedSubviews: views)
    row.alignment = .center
    row.spacing = 8
    row.setCustomSpacing(12, after: title)
    row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    return row
}

// MARK: - Effect options

class TTModeTwinklyEffectOptions: TTModeTwinklyActionOptions, UITextFieldDelegate, UIPopoverPresentationControllerDelegate,
                                  UIPickerViewDelegate, UIPickerViewDataSource, TTPickerViewControllerDelegate {

    private var refreshing = false
    private var singleField: UITextField!
    private var doubleField: UITextField!
    private var pickerVC: TTPickerViewController?
    private var pickerChoices: [TTTwinklyEffect] = []
    private var pickerIsDouble = false

    override func contentSignature() -> String? {
        return (super.contentSignature() ?? "") + "|\(refreshing)"
    }

    private func effects() -> [TTTwinklyEffect] {
        return TTModeTwinkly.effects(for: selectedDevices())
    }

    private func savedEffect(double: Bool) -> TTTwinklyEffect? {
        let option = double ? TTModeTwinkly.kDoubleTapEffect : TTModeTwinkly.kEffect
        let titleOption = double ? TTModeTwinkly.kDoubleTapEffectTitle : TTModeTwinkly.kEffectTitle
        guard let id = TTModeTwinklyDevice.stringValue(action.optionValue(option)) else { return nil }
        return TTTwinklyEffect(id: id, name: action.optionValue(titleOption) as? String ?? "")
    }

    /// The effects the picker offers, keeping a saved choice that the selected lights no longer list.
    private func choices(double: Bool) -> [TTTwinklyEffect] {
        let effects = self.effects()
        if let saved = savedEffect(double: double), !effects.contains(where: { $0.id == saved.id }) {
            return [TTTwinklyEffect(id: saved.id, name: saved.displayName)] + effects
        }
        return effects
    }

    private func save(_ effect: TTTwinklyEffect, double: Bool) {
        action.changeActionOption(double ? TTModeTwinkly.kDoubleTapEffect : TTModeTwinkly.kEffect, to: effect.id)
        action.changeActionOption(double ? TTModeTwinkly.kDoubleTapEffectTitle : TTModeTwinkly.kEffectTitle, to: effect.name)
    }

    private func assignDefaultEffects(_ effects: [TTTwinklyEffect]) {
        guard !effects.isEmpty else { return }
        var changed = false
        if savedEffect(double: false) == nil {
            save(effects[0], double: false)
            changed = true
        }
        if savedEffect(double: true) == nil {
            save(effects[min(1, effects.count - 1)], double: true)
            changed = true
        }
        if changed { refreshButtonTitles() }
    }

    override func buildActionContent() {
        let effects = self.effects()
        assignDefaultEffects(effects)

        singleField = field(double: false, hasEffects: !effects.isEmpty)
        doubleField = field(double: true, hasEffects: !effects.isEmpty)

        let accessory: UIView
        if refreshing {
            accessory = spinner()
        } else {
            // The 18 pt refresh icon of the Nanoleaf options, with a full-size touch target.
            let refresh = UIButton(type: .custom)
            if let image = UIImage(named: "refresh.png") {
                let size = CGSize(width: 18, height: 18)
                refresh.setImage(UIGraphicsImageRenderer(size: size).image { _ in
                    image.draw(in: CGRect(origin: .zero, size: size))
                }, for: .normal)
            }
            refresh.accessibilityLabel = TTText("Refresh")
            refresh.addTarget(self, action: #selector(refreshEffects(_:)), for: .touchUpInside)
            accessory = refresh
        }
        let slot = UIView()
        accessory.translatesAutoresizingMaskIntoConstraints = false
        slot.addSubview(accessory)
        NSLayoutConstraint.activate([
            slot.widthAnchor.constraint(equalToConstant: 44),
            slot.heightAnchor.constraint(equalToConstant: 44),
            accessory.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
            accessory.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
            accessory.widthAnchor.constraint(lessThanOrEqualToConstant: 44),
            accessory.heightAnchor.constraint(lessThanOrEqualToConstant: 44),
        ])
        if !refreshing {
            accessory.widthAnchor.constraint(equalToConstant: 44).isActive = true
            accessory.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        // Both rows reserve the accessory column so their fields line up.
        let emptySlot = UIView()
        emptySlot.widthAnchor.constraint(equalToConstant: 44).isActive = true

        let singleLabel = label(TTText("Single tap"))
        let doubleLabel = label(TTText("Double tap"))
        let labelWidth = max(singleLabel.intrinsicContentSize.width, doubleLabel.intrinsicContentSize.width)
        stack.addArrangedSubview(tapRow(image: "single_tap.png", title: singleLabel, labelWidth: labelWidth,
                                        control: singleField, accessory: slot))
        stack.addArrangedSubview(tapRow(image: "double_tap.png", title: doubleLabel, labelWidth: labelWidth,
                                        control: doubleField, accessory: emptySlot))

        let hint = effects.isEmpty ?
            TTText("No effects found yet. Make sure your lights are on the network, then refresh.") :
            TTText("Effects saved on your lights in the Twinkly app appear here.")
        stack.addArrangedSubview(label(hint, size: 12, color: twinklyMuted, lines: 0))
    }

    private func field(double: Bool, hasEffects: Bool) -> UITextField {
        let field = UITextField()
        field.borderStyle = .roundedRect
        field.font = twinklyFont(14)
        field.textColor = twinklyInk
        field.delegate = self
        field.accessibilityIdentifier = double ? "twinkly-double-effect" : "twinkly-single-effect"
        let saved = savedEffect(double: double)
        if let saved = saved {
            field.text = saved.displayName
        } else if !hasEffects {
            field.text = TTText("No effects found")
            field.isEnabled = false
            field.textColor = twinklyMuted
        }
        field.heightAnchor.constraint(equalToConstant: 34).isActive = true
        return field
    }

    @objc private func refreshEffects(_ sender: Any) {
        refreshing = true
        rebuild()

        let group = DispatchGroup()
        for device in selectedDevices() {
            group.enter()
            device.fetchEffects { _ in group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            self?.refreshing = false
            self?.rebuild()
        }
    }

    // MARK: Picker

    func textFieldShouldBeginEditing(_ textField: UITextField) -> Bool {
        if pickerVC != nil { return false }
        let double = textField === doubleField
        let choices = self.choices(double: double)
        if choices.isEmpty { return false }

        pickerChoices = choices
        pickerIsDouble = double
        let picker = TTPickerViewController()
        picker.delegate = self
        picker.textField = textField
        picker.modalPresentationStyle = .popover
        picker.preferredContentSize = CGSize(width: 240, height: 180)
        picker.picker.delegate = self
        picker.picker.dataSource = self
        guard let popover = picker.popoverPresentationController else { return false }
        popover.sourceView = textField
        popover.sourceRect = CGRect(origin: CGPoint(x: textField.bounds.midX, y: -8), size: .zero)
        popover.delegate = self
        popover.permittedArrowDirections = [.up, .down]
        pickerVC = picker
        presenter.present(picker, animated: true)

        let selectedId = savedEffect(double: double)?.id
        picker.picker.selectRow(choices.firstIndex { $0.id == selectedId } ?? 0, inComponent: 0, animated: false)
        return false
    }

    func pickerDismissed(_ row: Int, textField: UITextField) {
        pickerVC = nil
        choose(row)
        rebuild()
    }

    private func choose(_ row: Int) {
        guard pickerChoices.indices.contains(row) else { return }
        let effect = pickerChoices[row]
        if effect.id == savedEffect(double: pickerIsDouble)?.id { return }
        save(effect, double: pickerIsDouble)
        refreshButtonTitles()
    }

    func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle {
        return .none
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        return 1
    }

    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
        return pickerChoices.count
    }

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        choose(row)
        (pickerIsDouble ? doubleField : singleField)?.text = pickerChoices.indices.contains(row) ? pickerChoices[row].name : nil
    }

    func pickerView(_ pickerView: UIPickerView, viewForRow row: Int, forComponent component: Int, reusing view: UIView?) -> UIView {
        let pickerLabel = view as? UILabel ?? UILabel()
        let hue = CGFloat(row) / CGFloat(max(pickerChoices.count, 1))
        pickerLabel.backgroundColor = UIColor(hue: hue, saturation: 1.0, brightness: 1.0, alpha: 1.0)
        pickerLabel.attributedText = NSAttributedString(string: pickerChoices[row].name, attributes: [
            .font: twinklyFont(18),
            .foregroundColor: UIColor.black,
        ])
        pickerLabel.textAlignment = .center
        return pickerLabel
    }

    func pickerView(_ pickerView: UIPickerView, rowHeightForComponent component: Int) -> CGFloat {
        return 36.0
    }
}

// MARK: - Sleep options

class TTModeTwinklySleepOptions: TTModeTwinklyActionOptions {

    private var singleSlider: UISlider!
    private var doubleSlider: UISlider!
    private var singleDuration: UILabel!
    private var doubleDuration: UILabel!

    override func buildActionContent() {
        singleSlider = slider(option: TTModeTwinkly.kDuration)
        doubleSlider = slider(option: TTModeTwinkly.kDoubleTapDuration)
        singleDuration = durationLabel()
        doubleDuration = durationLabel()
        updateDurationLabels()

        let singleLabel = label(TTText("Single tap"))
        let doubleLabel = label(TTText("Double tap"))
        let labelWidth = max(singleLabel.intrinsicContentSize.width, doubleLabel.intrinsicContentSize.width)
        stack.addArrangedSubview(tapRow(image: "single_tap.png", title: singleLabel, labelWidth: labelWidth,
                                        control: singleSlider, accessory: singleDuration))
        stack.addArrangedSubview(tapRow(image: "double_tap.png", title: doubleLabel, labelWidth: labelWidth,
                                        control: doubleSlider, accessory: doubleDuration))
    }

    private func slider(option: String) -> UISlider {
        let slider = UISlider()
        slider.minimumValue = 0
        slider.maximumValue = 120
        slider.value = Float((action.optionValue(option) as? NSNumber)?.intValue ?? 0)
        slider.addTarget(self, action: #selector(changeDuration(_:)), for: .valueChanged)
        return slider
    }

    private func durationLabel() -> UILabel {
        let label = self.label("")
        label.widthAnchor.constraint(equalToConstant: 74).isActive = true
        return label
    }

    private func durationString(_ duration: Int) -> String {
        switch duration {
        case 0:
            return TTText("Immediate")
        case 1:
            return TTText("1 second")
        case 2..<60:
            return TTText("{0} seconds", duration)
        case 60..<60 * 2:
            return TTText("1 minute")
        default:
            return TTText("{0} minutes", duration / 60)
        }
    }

    private func updateDurationLabels() {
        singleDuration.text = durationString(Int(singleSlider.value))
        doubleDuration.text = durationString(Int(doubleSlider.value))
        singleSlider.accessibilityValue = singleDuration.text
        doubleSlider.accessibilityValue = doubleDuration.text
    }

    @objc private func changeDuration(_ sender: UISlider) {
        let option = sender === singleSlider ? TTModeTwinkly.kDuration : TTModeTwinkly.kDoubleTapDuration
        action.changeActionOption(option, to: NSNumber(value: Int(sender.value)))
        updateDurationLabels()
    }
}
