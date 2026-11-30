import Foundation

/// Extension point prepared for V2 system-level power saving actions
/// (e.g. Low Power Mode, Bluetooth toggle, Display brightness reduction).
public protocol SystemAction: Identifiable, Sendable {
    var id: String { get }
    var title: String { get }
    var subtitle: String { get }
    var symbolName: String { get }
    func isEnabled() async -> Bool
    func setEnabled(_ enabled: Bool) async throws
}
