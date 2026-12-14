import AutoColorCore
import Foundation

/// Semantic advisor protocol (B.2, E.3). Advice is optional and never required for correction.
/// The request/response value models live in `AutoColorCore` (G.2).
public protocol ColorAdvisorProvider: Sendable {
    var capabilities: AdvisorCapabilities { get }
    func advise(_ request: AdvisorRequest) async throws -> AdvisorResponse
}
