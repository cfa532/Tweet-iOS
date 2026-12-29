//
//  TweetHeaderUIView.swift
//  Tweet
//
//  Pure UIKit tweet header replacing SwiftUI TweetItemHeaderView.
//  Shows author name, @username, timestamp, and ellipsis menu button.
//
import UIKit
import Combine
import SwiftUI

class ImmediateMenuButton: UIButton, UIPopoverPresentationControllerDelegate {
    /// Called on each tap. Tweet fields such as `isPrivate` change without redrawing the
    /// row, so a menu built earlier could offer the opposite of what it does.
    var menuActions: () -> [UIAction] = { [] }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addTarget(self, action: #selector(showImmediateMenu), for: .touchUpInside)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        addTarget(self, action: #selector(showImmediateMenu), for: .touchUpInside)
    }

    @objc private func showImmediateMenu() {
        let actions = menuActions()
        guard !actions.isEmpty, let presenter = nearestViewController else { return }
        let controller = ImmediateMenuViewController(actions: actions)
        controller.modalPresentationStyle = .popover
        controller.preferredContentSize = CGSize(width: 210, height: CGFloat(actions.count) * 48)
        guard let popover = controller.popoverPresentationController else { return }
        popover.sourceView = self
        popover.sourceRect = CGRect(x: bounds.maxX, y: bounds.maxY, width: 1, height: 1)
        popover.permittedArrowDirections = []
        popover.backgroundColor = XTheme.secondaryBackground
        popover.delegate = self
        presenter.present(controller, animated: true)
    }

    func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle {
        .none
    }

    private var nearestViewController: UIViewController? {
        sequence(first: next, next: { $0?.next })
            .first { $0 is UIViewController } as? UIViewController
    }
}

private final class ImmediateMenuViewController: UITableViewController {
    private let actions: [UIAction]

    init(actions: [UIAction]) {
        self.actions = actions
        super.init(style: .plain)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.isScrollEnabled = false
        tableView.rowHeight = 48
        tableView.separatorInset = .zero
        tableView.separatorColor = XTheme.border
        tableView.backgroundColor = XTheme.secondaryBackground
        view.backgroundColor = XTheme.secondaryBackground
        view.layer.cornerRadius = 4
        view.layer.borderWidth = 1 / UIScreen.main.scale
        view.layer.borderColor = XTheme.border.cgColor
        view.clipsToBounds = true
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        actions.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let action = actions[indexPath.row]
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = XTheme.secondaryBackground
        cell.textLabel?.text = action.title
        cell.imageView?.image = action.image
        let isDisabled = action.attributes.contains(.disabled)
        cell.tintColor = isDisabled ? .tertiaryLabel
            : action.attributes.contains(.destructive) ? .systemRed : .label
        cell.textLabel?.textColor = cell.tintColor
        if isDisabled { cell.imageView?.tintColor = .tertiaryLabel }
        cell.selectionStyle = .default
        let selectedBackground = UIView()
        selectedBackground.backgroundColor = XTheme.border.withAlphaComponent(0.35)
        cell.selectedBackgroundView = selectedBackground
        cell.isUserInteractionEnabled = !isDisabled
        cell.accessibilityTraits = isDisabled ? [.button, .notEnabled] : [.button]
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let action = actions[indexPath.row]
        dismiss(animated: true) {
            UIButton(primaryAction: action).sendActions(for: .primaryActionTriggered)
        }
    }
}

struct ImmediateMenuButtonView: UIViewRepresentable {
    let actions: () -> [UIAction]

    func makeUIView(context: Context) -> ImmediateMenuButton {
        let button = ImmediateMenuButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        button.setImage(UIImage(systemName: "ellipsis", withConfiguration: config), for: .normal)
        button.tintColor = XTheme.secondaryText
        button.contentHorizontalAlignment = .left
        return button
    }

    func updateUIView(_ button: ImmediateMenuButton, context: Context) {
        button.menuActions = actions
    }
}

class TweetHeaderUIView: UIView {

    private final class MenuButton: ImmediateMenuButton {
        override var isHighlighted: Bool {
            get { false }
            set { super.isHighlighted = false }
        }

        override var isSelected: Bool {
            get { false }
            set { super.isSelected = false }
        }
    }

    private let headerLabel: UILabel = {
        let label = UILabel()
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }()

    private let menuButton: MenuButton = {
        let button = MenuButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        button.setImage(UIImage(systemName: "ellipsis", withConfiguration: config), for: .normal)
        button.tintColor = XTheme.secondaryText
        return button
    }()

    private var tweetCancellables = Set<AnyCancellable>()
    private var userCancellables = Set<AnyCancellable>()
    private var currentTweetId: String?
    private var currentAuthorId: String?
    private var currentTimestampText = ""
    private var timestampUpdates: AnyCancellable?
    private var timestampTick: AnyCancellable?
    private var headerMenuSpacing: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        addSubview(headerLabel)
        addSubview(menuButton)

        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        headerMenuSpacing = headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: menuButton.leadingAnchor, constant: -4)

        NSLayoutConstraint.activate([
            headerLabel.topAnchor.constraint(equalTo: topAnchor),
            headerLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
            headerMenuSpacing,

            menuButton.topAnchor.constraint(equalTo: topAnchor, constant: -10),
            menuButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            menuButton.widthAnchor.constraint(equalToConstant: 44),
            menuButton.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    func useCompactLayout() {
        menuButton.isHidden = true
        headerLabel.numberOfLines = 1
        headerMenuSpacing.isActive = false
        headerLabel.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
    }

    /// Set the builder that makes the menu each time the button is tapped
    func setMenu(_ makeMenu: @escaping () -> UIMenu?) {
        menuButton.menuActions = { makeMenu()?.children.compactMap { $0 as? UIAction } ?? [] }
    }

    /// Check if a tap location (in header view's coordinate space) is within the menu button
    func containsMenuButton(at point: CGPoint) -> Bool {
        return menuButton.frame.contains(point)
    }

    private weak var currentTweet: Tweet?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        timestampUpdates = nil
        timestampTick = nil
        guard window != nil else { return }

        // Restart on foreground entry; stop while inactive or detached.
        timestampUpdates = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                if notification.name == UIApplication.didBecomeActiveNotification {
                    self?.updateTimestampClock()
                } else {
                    self?.timestampTick = nil
                }
            }
        updateTimestampClock()
    }

    private func updateTimestampClock() {
        timestampTick = nil
        guard window != nil, UIApplication.shared.applicationState == .active,
              currentTweet != nil else { return }
        refreshTimestamp()
        timestampTick = Just(())
            .delay(for: .seconds(TweetRelativeTime.refreshInterval), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateTimestampClock()
            }
    }

    private func refreshTimestamp() {
        guard let tweet = currentTweet else { return }
        let text = Self.timeDifference(from: tweet.timestamp)
        guard text != currentTimestampText else { return }
        currentTimestampText = text
        setHeaderText(name: tweet.displayedAuthor?.name, username: tweet.displayedAuthor?.username)
    }

    func configure(tweet: Tweet) {
        currentTweet = tweet

        // Refresh the age even when the rest of the header can be reused.
        if currentTweetId == tweet.mid, currentAuthorId == tweet.displayedAuthor?.mid {
            refreshTimestamp()
            updateTimestampClock()
            return
        }
        currentTweetId = tweet.mid
        tweetCancellables.removeAll()
        userCancellables.removeAll()
        currentAuthorId = nil

        // Set the initial age; the window-bound clock keeps it current.
        currentTimestampText = Self.timeDifference(from: tweet.timestamp)

        // Set author info
        updateAuthorLabels(user: tweet.displayedAuthor)
        updateTimestampClock()
        if tweet.quotedCommentAuthorId != nil {
            Task { await tweet.loadQuotedCommentAuthor() }
            return
        }

        // Track author attachment/replacement without duplicating per-user subscriptions.
        tweet.$author
            .dropFirst()
            .removeDuplicates(by: { $0?.mid == $1?.mid })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] user in
                self?.updateAuthorLabels(user: user)
            }
            .store(in: &tweetCancellables)
    }

    private func subscribeToUserChanges(_ user: User) {
        userCancellables.removeAll()
        currentAuthorId = user.mid

        Publishers.CombineLatest(user.$name, user.$username)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] name, username in
                self?.setHeaderText(name: name, username: username)
            }
            .store(in: &userCancellables)
    }

    private func updateAuthorLabels(user: User?) {
        if let user = user {
            setHeaderText(name: user.name, username: user.username)
            if currentAuthorId != user.mid {
                subscribeToUserChanges(user)
            }
        } else {
            userCancellables.removeAll()
            currentAuthorId = nil
            setHeaderText(name: nil, username: nil)
        }
    }

    private func setHeaderText(name: String?, username: String?) {
        let displayName = name?.isEmpty == false ? name! : "No one"
        let usernameText = username?.isEmpty == false
            ? username!
            : NSLocalizedString("username", comment: "Default username")

        headerLabel.attributedText = Self.makeHeaderText(
            name: displayName,
            username: usernameText,
            timestamp: currentTimestampText
        )
    }

    private static func makeHeaderText(name: String, username: String, timestamp: String) -> NSAttributedString {
        let text = NSMutableAttributedString(
            string: name,
            attributes: [
                .font: UIFont.preferredFont(forTextStyle: .headline),
                .foregroundColor: XTheme.text
            ]
        )

        text.append(
            NSAttributedString(
                string: " @\(username) · \(timestamp)",
                attributes: [
                    .font: UIFont.preferredFont(forTextStyle: .subheadline),
                    .foregroundColor: XTheme.secondaryText
                ]
            )
        )

        return text
    }

    func prepareForReuse() {
        timestampTick = nil
        tweetCancellables.removeAll()
        userCancellables.removeAll()
        currentTweetId = nil
        currentAuthorId = nil
        currentTweet = nil
        currentTimestampText = ""
        headerLabel.attributedText = nil
        menuButton.menuActions = { [] }
    }

    // MARK: - Shared relative-time formatting

    static func timeDifference(from timestamp: Date) -> String {
        TweetRelativeTime.text(from: timestamp)
    }
}
