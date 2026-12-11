import Foundation

/// Error taxonomy (Appendix B.3).
public enum AutoColorError: Error, Sendable, Equatable {
    case unsupportedComposition(String)
    case validationFailed(String)
    case unsupportedProfile(String)
    case ambiguousInputMetadata(String)
    case unsupportedPixelFormat(OSType)
    case unsupportedLUTFormat(String)
    case lutDomainViolation(min: SIMD3<Float>, max: SIMD3<Float>)
    case duplicateOutputTransform
    case staleResidualLUT
    case nonStaticTimelineForLUTExport
    case unsupportedAudioTrack(String)
    case encoderUnavailable(String)
    case shaderCompilationFailed(String)
    case memoryBudgetExceeded(String)
    case invalidConfiguration(String)
    case cancelled
}

extension AutoColorError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedComposition(let m): return "Unsupported composition: \(m)"
        case .validationFailed(let m): return "Validation failed: \(m)"
        case .unsupportedProfile(let m): return "Unsupported color profile: \(m)"
        case .ambiguousInputMetadata(let m): return "Ambiguous input metadata: \(m)"
        case .unsupportedPixelFormat(let f): return "Unsupported pixel format: \(f)"
        case .unsupportedLUTFormat(let m): return "Unsupported LUT format: \(m)"
        case .lutDomainViolation(let lo, let hi): return "LUT domain violation: \(lo)…\(hi)"
        case .duplicateOutputTransform: return "LUT already contains an output transform"
        case .staleResidualLUT: return "Residual LUT is stale for the current grade"
        case .nonStaticTimelineForLUTExport: return "Timeline is not constant; select a time for LUT export"
        case .unsupportedAudioTrack(let m): return "Unsupported audio track: \(m)"
        case .encoderUnavailable(let m): return "Encoder unavailable: \(m)"
        case .shaderCompilationFailed(let m): return "Shader compilation failed: \(m)"
        case .memoryBudgetExceeded(let m): return "Memory budget exceeded: \(m)"
        case .invalidConfiguration(let m): return "Invalid configuration: \(m)"
        case .cancelled: return "Operation cancelled"
        }
    }
}
