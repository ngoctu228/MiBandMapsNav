import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let statusLabel = UILabel()
    private let previewLabel = UILabel()
    private let openAppButton = UIButton(type: .system)
    private var extractedPayload: SharedRoutePayload?

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        extractSharedContent()
    }

    private func setupUI() {
        view.backgroundColor = .systemBackground

        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let titleLabel = UILabel()
        titleLabel.text = "MiBand Maps Nav"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.text = "Đang đọc điểm đến từ Google Maps..."
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        previewLabel.text = ""
        previewLabel.font = .preferredFont(forTextStyle: .footnote)
        previewLabel.numberOfLines = 3
        previewLabel.translatesAutoresizingMaskIntoConstraints = false

        openAppButton.setTitle("Mở MiBand Nav", for: .normal)
        openAppButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        openAppButton.isEnabled = false
        openAppButton.addTarget(self, action: #selector(openContainingAppTapped), for: .touchUpInside)
        openAppButton.translatesAutoresizingMaskIntoConstraints = false

        let doneButton = UIButton(type: .system)
        doneButton.setTitle("Đóng", for: .normal)
        doneButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        doneButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonStack = UIStackView(arrangedSubviews: [doneButton, openAppButton])
        buttonStack.axis = .horizontal
        buttonStack.distribution = .fillEqually
        buttonStack.spacing = 12
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(titleLabel)
        card.addSubview(statusLabel)
        card.addSubview(previewLabel)
        card.addSubview(buttonStack)

        NSLayoutConstraint.activate([
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),

            statusLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),

            previewLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            previewLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            previewLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),

            buttonStack.topAnchor.constraint(equalTo: previewLabel.bottomAnchor, constant: 16),
            buttonStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            buttonStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            buttonStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ])
    }

    private func extractSharedContent() {
        guard let extensionItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            statusLabel.text = "Không có dữ liệu chia sẻ."
            return
        }

        let providers = extensionItems.flatMap { $0.attachments ?? [] }
        let urlType = UTType.url.identifier
        let textType = UTType.plainText.identifier

        if let urlProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(urlType) }) {
            urlProvider.loadItem(forTypeIdentifier: urlType, options: nil) { [weak self] item, _ in
                let text = (item as? URL)?.absoluteString ?? (item as? String) ?? ""
                DispatchQueue.main.async {
                    self?.handleExtractedText(text)
                }
            }
            return
        }

        if let textProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(textType) }) {
            textProvider.loadItem(forTypeIdentifier: textType, options: nil) { [weak self] item, _ in
                let text = (item as? String) ?? ""
                DispatchQueue.main.async {
                    self?.handleExtractedText(text)
                }
            }
            return
        }

        statusLabel.text = "Định dạng chia sẻ chưa được hỗ trợ."
    }

    private func handleExtractedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusLabel.text = "Không tìm thấy liên kết hoặc địa chỉ hợp lệ."
            return
        }

        let payload = SharedRoutePayload(rawText: trimmed, createdAt: Date())
        self.extractedPayload = payload
        let saved = SharedRoutePayload.saveToAppGroup(payload)

        statusLabel.text = saved
            ? "Đã lưu điểm đến! Bấm \"Mở MiBand Nav\" để bắt đầu dẫn đường."
            : "Đã nhận điểm đến. Bấm \"Mở MiBand Nav\" để chuyển sang app."
        previewLabel.text = trimmed
        openAppButton.isEnabled = true
    }

    @objc private func openContainingAppTapped() {
        if let url = extractedPayload?.toDeepLinkURL() {
            openURLViaResponderChain(url)
        }
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    @objc private func closeTapped() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    /// Share Extensions cannot reference UIApplication.shared under APPLICATION_EXTENSION_API_ONLY=YES,
    /// so traversing the responder chain for `openURL:` is the standard compatible mechanism.
    private func openURLViaResponderChain(_ url: URL) {
        let selector = NSSelectorFromString("openURL:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector) {
                current.perform(selector, with: url)
                return
            }
            responder = current.next
        }
    }
}
