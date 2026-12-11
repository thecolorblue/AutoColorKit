import Foundation
import simd

/// Input interpretation into scene-relative linear DWG (A.3). CPU Double reference.
package struct InputTransform: Sendable {
    package let profile: ColorSpaceProfile
    package let normalization: InputNormalization
    package let toDWG: Mat3
    package let hlgGamma: Double

    package init(profile: ColorSpaceProfile, normalization: InputNormalization) throws {
        try profile.validate(role: .input)
        try normalization.validate()
        self.profile = profile
        self.normalization = normalization
        self.toDWG = ColorMatrices.toDWG(profile.primaries)
        self.hlgGamma = Transfer.resolvedHLGGamma(peakNits: Double(normalization.hlgPeakNits),
                                                  override: normalization.hlgSystemGamma.map(Double.init))
    }

    /// Converts full-range normalized encoded RGB into linear DWG.
    package func toLinearDWG(_ encoded: Vec3) -> Vec3 {
        let refWhite = Double(normalization.referenceWhiteNits)
        let linear: Vec3
        switch profile.transferFunction {
        case .pq:
            linear = Vec3(Transfer.decodePQNits(encoded.x), Transfer.decodePQNits(encoded.y), Transfer.decodePQNits(encoded.z)) / refWhite
        case .hlg:
            let e = Vec3(Transfer.decodeHLGInvOETF(encoded.x), Transfer.decodeHLGInvOETF(encoded.y), Transfer.decodeHLGInvOETF(encoded.z))
            linear = Transfer.hlgOOTF(e, peakNits: Double(normalization.hlgPeakNits), gamma: hlgGamma) / refWhite
        default:
            let tf = profile.transferFunction
            linear = Vec3(Transfer.decode(tf, encoded.x), Transfer.decode(tf, encoded.y), Transfer.decode(tf, encoded.z))
        }
        return toDWG * linear
    }
}
