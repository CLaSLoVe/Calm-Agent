import Foundation
import Security
import CryptoKit

@objc(FerrilaSelectionService)
nonisolated protocol SelectionServiceProtocol {
    func readSelection(frontmostPID: Int32, reply: @escaping (Bool, String?, String) -> Void)
    func accessibility(prompt: Bool, reply: @escaping (Bool) -> Void)
    func verifySelection(reply: @escaping (Bool, Bool, Int32) -> Void)
}

nonisolated enum SelectionServiceIdentity {
    static let host = FerrilaEdition.identifier
    static let service = host + ".SelectionReader"
    static let sample = "An excerpt · 选区"

    // Both peers must be signed with the same certificate, including local releases.
    static func requirement(for identifier: String) -> String? {
        var code: SecCode?
        var executable: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &executable) == errSecSuccess, let executable,
              SecCodeCopySigningInformation(executable, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let chain = (info as? [String:Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(fingerprint)\""
    }
}
