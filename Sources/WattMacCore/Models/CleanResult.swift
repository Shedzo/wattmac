import Foundation

public enum TerminationMode: String, Sendable {
    case graceful
    case force
}

public struct CleanFailure: Error, Sendable, Equatable {
    public let itemName: String
    public let reason: String

    public init(itemName: String, reason: String) {
        self.itemName = itemName
        self.reason = reason
    }
}

/// Summary displayed after a clean operation.
public struct CleanResult: Sendable, Equatable {
    public let closedNames: [String]
    public let skippedNames: [String]
    public let failures: [CleanFailure]
    public let wattsBefore: Double
    public let estimatedWattsSaved: Double
    public let timestamp: Date

    public init(
        closedNames: [String],
        skippedNames: [String] = [],
        failures: [CleanFailure] = [],
        wattsBefore: Double,
        estimatedWattsSaved: Double,
        timestamp: Date = Date()
    ) {
        self.closedNames = closedNames
        self.skippedNames = skippedNames
        self.failures = failures
        self.wattsBefore = wattsBefore
        self.estimatedWattsSaved = estimatedWattsSaved
        self.timestamp = timestamp
    }

    public var closedCount: Int {
        closedNames.count
    }

    public var summaryText: String {
        let appWord = closedCount > 1 ? "apps fermées" : "app fermée"
        if estimatedWattsSaved >= 0.1 {
            return "\(closedCount) \(appWord) · ~\(String(format: "%.1f", estimatedWattsSaved)) W économisés"
        }
        return "\(closedCount) \(appWord)"
    }
}
