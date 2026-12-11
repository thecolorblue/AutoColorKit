import Foundation
import simd

/// A loaded look LUT plus its declared semantics.
public struct LoadedLUT: Sendable {
    public let descriptor: LUTDescriptor
    public let lut: LUT3D

    public init(descriptor: LUTDescriptor, lut: LUT3D) throws {
        try descriptor.validate()
        guard lut.size == descriptor.size else { throw AutoColorError.unsupportedLUTFormat("descriptor size mismatch") }
        self.descriptor = descriptor
        self.lut = lut
    }
}

/// Converts between DI `v` and a scene-referred look-LUT profile's encoding (A.4 step 9).
package struct LookSpaceConverter: Sendable {
    package let profile: ColorSpaceProfile
    package let fromDWG: Mat3
    package let toDWG: Mat3
    package var isDWGDI: Bool { profile.primaries == .dwg && profile.transferFunction == .davinciIntermediate }

    package init(profile: ColorSpaceProfile) {
        self.profile = profile
        fromDWG = ColorMatrices.fromDWG(profile.primaries)
        toDWG = ColorMatrices.toDWG(profile.primaries)
    }

    package func encode(fromDI v: Vec3) -> Vec3 {
        if isDWGDI { return v }
        let lin = fromDWG * PrimaryGrade.decodeDI(v)
        let tf = profile.transferFunction
        return Vec3(Transfer.encode(tf, lin.x), Transfer.encode(tf, lin.y), Transfer.encode(tf, lin.z))
    }

    package func decode(toDI e: Vec3) -> Vec3 {
        if isDWGDI { return e }
        let tf = profile.transferFunction
        let lin = toDWG * Vec3(Transfer.decode(tf, e.x), Transfer.decode(tf, e.y), Transfer.decode(tf, e.z))
        return PrimaryGrade.encodeDI(lin)
    }
}

/// Full CPU reference render: grade → user look → residual blend → ODT (A.4, G.3, A.6).
package struct CPURenderPipeline: Sendable {
    package let grade: PrimaryGrade
    package let userLook: LoadedLUT?
    package let lookConverter: LookSpaceConverter?
    package let residualLeft: LUT3D?
    package let residualRight: LUT3D?
    package let residualMix: Double
    package let output: OutputTransform

    package init(parameters: GradeParameters, output: OutputTransform, userLook: LoadedLUT? = nil,
                 residualLeft: LUT3D? = nil, residualRight: LUT3D? = nil, residualMix: Double = 0) {
        grade = PrimaryGrade(parameters)
        self.userLook = userLook
        lookConverter = userLook.map { LookSpaceConverter(profile: $0.descriptor.inputProfile) }
        self.residualLeft = residualLeft
        self.residualRight = residualRight
        self.residualMix = residualMix
        self.output = output
    }

    /// Applies a residual LUT with `.preserveInput` semantics outside its domain.
    private func residual(_ lut: LUT3D?, _ v: Vec3) -> Vec3 {
        guard let lut else { return v }
        return lut.inDomain(v) ? lut.sample(v) : v
    }

    /// Graded DI after steps 1–9.
    package func gradedDI(_ rgb: Vec3) -> Vec3 {
        var v = grade.applyToDI(rgb)
        if let look = userLook, let conv = lookConverter, look.descriptor.placement == .postPrimaryLook {
            let e = conv.encode(fromDI: v)
            let inside = look.lut.inDomain(e)
            let out = (inside || look.descriptor.outOfDomainBehavior == .clampWithDiagnostic) ? look.lut.sample(e) : e
            let k = Double(look.descriptor.intensity * grade.parameters.userLUTIntensity)
            v = conv.decode(toDI: simd_mix(e, out, Vec3(repeating: k)))
        }
        if residualLeft != nil || residualRight != nil {
            let a = residual(residualLeft, v)
            let b = residual(residualRight, v)
            v = simd_mix(a, b, Vec3(repeating: residualMix))
        }
        return v
    }

    /// Graded linear DWG (step 10).
    package func gradedLinear(_ rgb: Vec3) -> Vec3 { PrimaryGrade.decodeDI(gradedDI(rgb)) }

    package func render(_ rgb: Vec3) -> OutputTransform.Result { output.render(gradedLinear(rgb)) }
}
