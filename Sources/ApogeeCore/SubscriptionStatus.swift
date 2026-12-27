import Foundation

/// A read-only snapshot of one existing product. App distribution and review readiness are separate.
public struct SubscriptionStatus: Sendable, Hashable {
    /// Group localizations may have a custom app name. Product localizations may have a description.
    public struct Localization: Sendable, Hashable {
        public let id: String
        public let locale: String
        public let name: String?
        public let customAppName: String?
        public let description: String?
        public let state: String?
    }

    /// One price record, including scheduled and preserved prices when returned by Apple.
    public struct Price: Sendable, Hashable {
        public let id: String
        public let territory: String
        public let pricePointID: String
        public let currency: String
        /// Apple's decimal string, with no conversion or rounding.
        public let customerPrice: String
        /// Payment terms for this price, independent of the subscription period.
        public let planType: String?
        public let startDate: String?
        public let preserved: Bool?
    }

    public let app: AppStoreConnectApp
    public let groupID: String
    public let groupReferenceName: String?
    public let groupLocalizations: [Localization]
    public let subscriptionID: String
    public let productID: String
    public let name: String?
    public let state: String?
    public let subscriptionPeriod: String?
    public let localizations: [Localization]
    public let availableInNewTerritories: Bool?
    public let availableTerritories: [String]
    public let prices: [Price]
}

/// A subscription could not be selected or its configuration was inconsistent.
public enum SubscriptionStatusError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedAdapter
    case invalidProductID
    case notFound
    case ambiguous
    case incompleteInventory

    public var errorDescription: String? {
        switch self {
        case .unsupportedAdapter:
            "The adapter does not support subscription status."
        case .invalidProductID:
            "Provide one exact subscription product ID."
        case .notFound:
            "No subscription matched this product ID in the selected app."
        case .ambiguous:
            "Multiple subscriptions matched this product ID. Check the selected app and product."
        case .incompleteInventory:
            "Subscription data was incomplete or inconsistent. Check the product and its price relationships."
        }
    }
}

protocol SubscriptionStatusAPI: Sendable {
    func subscriptionStatus(app: AppStoreConnectApp, productID: String) async throws -> SubscriptionStatus
}
