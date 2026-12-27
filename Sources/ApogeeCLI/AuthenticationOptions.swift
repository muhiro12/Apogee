import ApogeeCore
import ArgumentParser

struct AuthenticationOptions: ParsableArguments {
    @Option(help: "Use a private team key configuration file instead of environment credentials.")
    var credentialsFile: String?

    func automation(_ configuration: ApogeeConfiguration, secrets: SecretEnvironment = .init()) throws -> ReleaseAutomation {
        let credentials: AppStoreConnectCredentials
        if let credentialsFile {
            credentials = try .loadPrivateFile(at: credentialsFile)
        } else {
            credentials = try .load(credentialEnvironment: configuration.credentials)
        }
        return .init(api: GeneratedAppStoreConnectAPI(credentials: credentials), secretEnvironment: secrets)
    }
}
