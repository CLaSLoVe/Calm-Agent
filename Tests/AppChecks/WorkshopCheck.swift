#if DEBUG
import CryptoKit
import Foundation

@MainActor
enum WorkshopCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Workshop-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reviewer = Curve25519.Signing.PrivateKey()
        let installer = WorkshopInstaller(reviewKey: reviewer.publicKey, directory: folder)
        func signed(_ value: String, using key: Curve25519.Signing.PrivateKey) throws -> Data {
            let payload = Data(value.utf8)
            return try JSONEncoder().encode(["payload": payload, "signature": key.signature(for: payload)])
        }
        let theme = """
        {"format":1,"id":"paper","version":1,"name":"Paper","author":"Example",
         "content":{"theme":{"background":"#F5F2EB","foreground":"#222222","accent":"#953D35","cornerRadius":16}}}
        """
        let card = """
        {"format":1,"id":"reading","version":1,"name":"Reading","author":"Example",
         "content":{"card":{"fields":["Title","Pages"],"skill":"Ask for the book title and current page."}}}
        """
        let original = try signed(theme, using: reviewer)
        let paper = try await installer.install(original)
        try await installer.install(original)
        let reading = try await installer.install(signed(card, using: reviewer))
        let reopened = WorkshopInstaller(reviewKey: reviewer.publicKey, directory: folder)
        let items = try await reopened.installed()
        try StateMachineCheck.require(items == [paper, reading]
            && reading.content == .card(fields: ["Title", "Pages"], skill: "Ask for the book title and current page."),
            "Workshop reinstalls idempotently and preserves the card guide as text across restarts", &checks)

        let update = theme.replacingOccurrences(of: #""version":1"#, with: #""version":2"#)
        let revised = try await installer.install(signed(update, using: reviewer))
        let badPackages = [
            try signed(update, using: Curve25519.Signing.PrivateKey()),
            try signed(theme.replacingOccurrences(of: "paper", with: "../paper"), using: reviewer),
            try signed(update.replacingOccurrences(of: "#953D35", with: "url(image)"), using: reviewer),
            try signed(update.replacingOccurrences(of: "16}", with: "16,\"script\":\"run\"}"), using: reviewer),
            try signed(card.replacingOccurrences(of: "Ask for the book title and current page.", with: ""), using: reviewer),
            try signed(card.replacingOccurrences(of: #""format":1"#, with: #""format":2"#), using: reviewer),
            Data(repeating: 0, count: 65_537), original,
        ]
        for bytes in badPackages {
            do {
                try await installer.install(bytes)
                throw AppError.message("Workshop accepted a rejected package")
            } catch is WorkshopError {}
        }
        let afterRejection = try await installer.installed()
        try StateMachineCheck.require(revised.version == 2 && afterRejection == [revised, reading],
            "Untrusted, incompatible, invalid and older packages leave installed versions intact", &checks)
        try Data("broken".utf8).write(to: folder.appendingPathComponent("paper.orvlet"))
        let verified = try await reopened.installed()
        try StateMachineCheck.require(verified == [reading], "A damaged theme cannot hide a valid card or load as installed", &checks)
        try await installer.uninstall("paper")
        try await installer.uninstall("paper")
        try await installer.uninstall("reading")
        let remaining = try await reopened.installed()
        try StateMachineCheck.require(remaining.isEmpty, "Workshop removes packages independently and tolerates repeated removal", &checks)
        return checks
    }
}
#endif
