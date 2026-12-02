import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let status = UILabel()
    private let saveButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var transfer: ShareInbox.Transfer?
    private var providerProgress: Progress?
    private var cancelling = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        isModalInPresentation = true
        preferredContentSize = CGSize(width: 400, height: 280)

        let title = UILabel()
        title.text = "Opening in Plain"
        title.font = .preferredFont(forTextStyle: .title2)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0

        status.text = "Saving a copy…"
        status.font = .preferredFont(forTextStyle: .body)
        status.adjustsFontForContentSizeCategory = true
        status.numberOfLines = 0
        status.accessibilityTraits.insert(.updatesFrequently)

        saveButton.configuration = .filled()
        saveButton.setTitle("Save File", for: .normal)
        saveButton.addTarget(self, action: #selector(save), for: .touchUpInside)
        saveButton.isHidden = true
        cancelButton.configuration = .plain()
        cancelButton.setTitle("Cancel", for: .normal)
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [title, status, spinner, saveButton, cancelButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let safeArea = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: safeArea.centerYAnchor)
        ])
        if singleProvider == nil {
            status.text = "Share one file at a time."
        } else {
            save()
        }
    }

    private var singleProvider: NSItemProvider? {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem],
              items.count == 1,
              let attachments = items.first?.attachments,
              attachments.count == 1
        else { return nil }
        return attachments.first
    }

    @objc private func save() {
        guard transfer == nil, let provider = singleProvider else { return }
        let transfer = ShareInbox.Transfer()
        self.transfer = transfer
        saveButton.isEnabled = false
        status.text = "Saving the file…"
        spinner.startAnimating()
        loadFile(from: provider, transfer: transfer)
    }

    private func loadFile(from provider: NSItemProvider, transfer: ShareInbox.Transfer) {
        // Request document bytes only through a file representation.
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let log = UTType("public.log")
        let typedFile = types.first { type in
            type.conforms(to: .plainText) || log.map { type.conforms(to: $0) } == true
        }
        let genericFile = types.first { type in
            type == .data || type == .item || type.isDynamic
        }

        let suggestedName = provider.suggestedName
        let representationTypes = [typedFile, genericFile].compactMap { $0 }
        let received: @Sendable (URL?, Error?) -> Void = { [weak self] url, error in
            if let url {
                let result = Result {
                    try ShareInbox.enqueue(file: url, suggestedName: suggestedName, transfer: transfer)
                }
                DispatchQueue.main.async { self?.finish(result, transfer: transfer) }
            } else {
                DispatchQueue.main.async {
                    self?.finish(.failure(error ?? ShareInbox.ImportError.unsupportedFile), transfer: transfer)
                }
            }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { [weak self] item, error in
                if let url = Self.offeredFileURL(item) {
                    received(url, error)
                } else {
                    DispatchQueue.main.async {
                        guard let self, self.transfer === transfer else { return }
                        self.loadRepresentation(from: provider, types: representationTypes, transfer: transfer, received: received)
                    }
                }
            }
        } else {
            loadRepresentation(from: provider, types: representationTypes, transfer: transfer, received: received)
        }
    }

    private nonisolated static func offeredFileURL(_ item: NSSecureCoding?) -> URL? {
        if let url = item as? URL, url.isFileURL { return url }
        // Some hosts vend the public.file-url representation as its encoded URL bytes.
        if let data = item as? Data, data.count <= 16_384,
           let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
            return url
        }
        return nil
    }

    private func loadRepresentation(
        from provider: NSItemProvider,
        types: [UTType],
        transfer: ShareInbox.Transfer,
        received: @escaping @Sendable (URL?, Error?) -> Void
    ) {
        guard let type = types.first else {
            finish(.failure(ShareInbox.ImportError.unsupportedFile), transfer: transfer)
            return
        }
        providerProgress = provider.loadFileRepresentation(for: type, openInPlace: true) { [weak self] url, _, error in
            if url != nil || types.count == 1 {
                received(url, error)
            } else {
                DispatchQueue.main.async {
                    guard let self, self.transfer === transfer else { return }
                    self.loadRepresentation(from: provider, types: Array(types.dropFirst()), transfer: transfer, received: received)
                }
            }
        }
    }

    private func finish(_ result: Result<UUID, Error>, transfer: ShareInbox.Transfer) {
        guard self.transfer === transfer else { return }
        self.transfer = nil
        providerProgress = nil
        spinner.stopAnimating()
        if cancelling {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        switch result {
        case .success(let id):
            try? ShareInbox.notePendingOpen(id)
            status.text = "Opening Plain…"
            saveButton.isHidden = true
            UIAccessibility.post(notification: .announcement, argument: status.text)
            openContainingApp(for: id)
        case .failure(let error):
            status.text = ShareInbox.errorMessage(for: error)
            saveButton.isHidden = false
            saveButton.isEnabled = true
            UIAccessibility.post(notification: .announcement, argument: status.text)
        }
    }

    private func openContainingApp(for id: UUID) {
        guard let url = ShareInbox.hostOpenURL(for: id) else {
            showManualOpen()
            return
        }
        // Share extensions cannot open URLs through NSExtensionContext. The host
        // UIApplication is still on the responder chain and can foreground Plain.
        openThroughResponder(url)
    }

    private func openThroughResponder(_ url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { [weak self] opened in
                    DispatchQueue.main.async {
                        if opened {
                            self?.extensionContext?.completeRequest(returningItems: nil)
                        } else {
                            self?.showManualOpen()
                        }
                    }
                }
                return
            }
            responder = current.next
        }
        showManualOpen()
    }

    private func showManualOpen() {
        status.text = "File saved. Open Plain to read it."
        cancelButton.isHidden = false
        cancelButton.setTitle("Done", for: .normal)
        UIAccessibility.post(notification: .announcement, argument: status.text)
    }

    @objc private func cancel() {
        switch transfer?.cancel() ?? .close {
        case .alreadyCommitted:
            return
        case .waitForCleanup:
            cancelling = true
            cancelButton.isEnabled = false
            status.text = "Cancelling…"
        case .close:
            providerProgress?.cancel()
            transfer = nil
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
