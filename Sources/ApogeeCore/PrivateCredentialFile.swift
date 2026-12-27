import Darwin
import Foundation

extension AppStoreConnectCredentials {
    // A launch option selects the complete account. Never merge a partial file
    // with inherited credentials or load it from repository configuration.
    package static func loadPrivateFile(at path: String) throws -> Self {
        struct Account: Decodable {
            let keyID: String
            let issuerID: String
            let privateKeyPath: String
        }

        let invalidAccount = ApogeeError.invalidPrivateKey(
            "Check the private credentials JSON, file ownership and permissions (0600)."
        )
        guard let data = try? privateData(at: path),
              let account = try? JSONDecoder().decode(Account.self, from: data),
              !account.keyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !account.issuerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              account.privateKeyPath.hasPrefix("/") else {
            throw invalidAccount
        }
        guard let key = try? privateData(at: account.privateKeyPath),
              let pem = String(data: key, encoding: .utf8), !pem.isEmpty else {
            throw ApogeeError.invalidPrivateKey("Check the absolute key path, file ownership and permissions (0600).")
        }
        return .init(keyID: account.keyID, issuerID: account.issuerID, privateKeyPEM: pem)
    }

    private static func privateData(at path: String) throws -> Data? {
        guard !path.utf8.contains(0) else {
            return nil
        }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            return nil
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            return nil
        }
        let limit = 64 * 1024
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            return nil
        }
        return data
    }
}
