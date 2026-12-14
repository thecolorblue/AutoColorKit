import Foundation
import simd

// Pure bridges between the pipeline (normative engine) and the Look interchange layer (UPDATES §0.2).
// No file I/O, no Kit dependency. The pipeline consumes looks only through `pipelineUserLUT`.

extension GradeParameters {
    /// The A.4 primary grade as a DWG/DI → DWG/DI look.
    public func toLook() -> Look {
        Look(name: "Primary grade", inputSpace: .dwgDI, outputSpace: .dwgDI, operations: [.primaryGrade(self)])
    }
}

extension LookLUT3D {
    /// Wraps a pipeline LUT with its descriptor's out-of-domain semantics (`.preserveInput`/`.reject` pass through).
    public init(pipelineLUT lut: LUT3D, behavior: LUTOutOfDomainBehavior) throws {
        try self.init(lut: lut, interpolation: .tetrahedral, outOfDomain: behavior == .clampWithDiagnostic ? .clamp : .passThrough)
    }
}

extension GradeTimeline {
    /// The look the pipeline renders at `time` (G.3 render state).
    ///
    /// Emits `.primaryGrade`, the user look LUT (a `.blend` when the effective intensity is below 1, evaluated in the
    /// LUT's own encoding exactly like A.4 step 9), the residual (a `.blend` of left/right LUTs when `residualMix` is
    /// strictly between 0 and 1) and, when `output` is supplied, `Look.outputTransform(from: .dwgDI, to: output)`.
    /// LUT payloads are caller-supplied; a missing residual ID throws `LookError.missingLUTAsset`.
    public func look(at time: MediaTimestamp, residualLUTs: [UUID: LookLUT3D],
                     userLUT: (descriptor: LUTDescriptor, lut: LookLUT3D)? = nil,
                     output: OutputConfiguration? = nil) throws -> Look {
        let state = try renderState(at: time.seconds)
        var ops: [ColorOperation] = [.primaryGrade(state.parameters)]
        let completeOutput = userLUT?.descriptor.placement == .completeOutputTransform
        if completeOutput && output != nil { throw AutoColorError.duplicateOutputTransform }
        if let user = userLUT, !completeOutput {
            ops += try Self.userLUTOps(user.descriptor, user.lut, gradeIntensity: state.parameters.userLUTIntensity)
        }
        func residual(_ id: UUID?) throws -> [ColorOperation] {
            guard let id else { return [] }
            guard let l = residualLUTs[id] else { throw LookError.missingLUTAsset(id) }
            return [.lut3D(l)]
        }
        let left = try residual(state.leftResidualLUT), right = try residual(state.rightResidualLUT)
        let mix = state.residualMix
        if !left.isEmpty || !right.isEmpty {
            if mix <= 0 { ops += left } else if mix >= 1 { ops += right } else {
                ops.append(.blend(Blend(a: left, b: right, amount: mix)))
            }
        }
        var outSpace = ColorSpace.dwgDI
        if let user = userLUT, completeOutput {
            ops += try Self.userLUTOps(user.descriptor, user.lut, gradeIntensity: state.parameters.userLUTIntensity)
        }
        if let output {
            let ot = try Look.outputTransform(from: .dwgDI, to: output)
            ops += ot.operations
            outSpace = ot.outputSpace
        }
        if let user = userLUT, user.descriptor.placement == .completeOutputTransform {
            outSpace = ColorSpace(profile: user.descriptor.outputProfile)
        }
        return Look(name: "Timeline @ \(time.seconds)s", inputSpace: .dwgDI, outputSpace: outSpace, operations: ops)
    }

    static func userLUTOps(_ d: LUTDescriptor, _ lut: LookLUT3D, gradeIntensity: Float) throws -> [ColorOperation] {
        let lookSpace = ColorSpace(profile: d.inputProfile)
        let toLookSpace = try ColorSpace.conversion(from: .dwgDI, to: lookSpace)
        let k = d.intensity * gradeIntensity
        let sample = LookLUT3D.withBehavior(lut, d.outOfDomainBehavior)
        if d.placement == .completeOutputTransform { return toLookSpace + [.lut3D(sample)] }
        let back = try ColorSpace.conversion(from: lookSpace, to: .dwgDI)
        let mid: [ColorOperation] = k >= 1 ? [.lut3D(sample)] : (k <= 0 ? [] : [.blend(Blend(a: [], b: [.lut3D(sample)], amount: k))])
        return toLookSpace + mid + back
    }
}

extension LookLUT3D {
    static func withBehavior(_ l: LookLUT3D, _ b: LUTOutOfDomainBehavior) -> LookLUT3D {
        let wanted: LUTDomainBehavior = b == .clampWithDiagnostic ? .clamp : .passThrough
        if l.outOfDomain == wanted { return l }
        return (try? LookLUT3D(lut: l.lut, shaper: l.shaper, interpolation: l.interpolation, outOfDomain: wanted)) ?? l
    }
}

extension Look {
    /// Output rendering as a look.
    ///
    /// For an `OutputConfiguration` this emits exactly the A.6 sequence the pipeline runs — tone map
    /// (`.filmicRolloff` / `.hdrToSDR`, or nothing for `.bypass`) → gamut → negative desaturation → clamp → transfer
    /// encode → clamp — calling the same Core functions, so it matches the pipeline at the function level.
    /// `options.toneMapping` may substitute an interchange-only operator (BT.2390 etc., L4); `options.gamutMapping`
    /// may substitute soft gamut compression. The output RGB is full-range normalized.
    public static func outputTransform(from source: ColorSpace, to output: OutputConfiguration,
                                       options: ConversionOptions? = nil) throws -> Look {
        let ot = try OutputTransform(output)
        var ops = [ColorOperation]()
        if !source.transfer.isLinear { ops.append(.transfer(source.transfer, .decode)) }
        if source.primaries != .dwg { ops.append(.gamut(from: source.primaries, to: .dwg, adaptation: options?.adaptation ?? .bradford)) }
        let w = output.referenceWhiteNits, p = output.peakNits
        let target = ColorSpace(output: output)
        let tm: ToneMapOperator? = options?.toneMapping ?? {
            switch output.toneMappingMode {
            case .bypass: return nil
            case .filmicRolloff: return .filmicRolloff(referenceWhiteNits: w, peakNits: p)
            case .hdrToSDR: return .hdrToSDR
            }
        }()
        if let tm, tm != .bypass { ops.append(.toneMap(tm)) }
        ops.append(.gamut(from: .dwg, to: target.primaries, adaptation: .bradford))
        if tm != nil && tm != .bypass {
            ops.append(.gamutMap(options?.gamutMapping ?? .desaturateNegative(luminance: target.primaries)))
        } else if let gm = options?.gamutMapping {
            ops.append(.gamutMap(gm))
        }
        ops.append(.clamp(ClampOp(lower: 0, upper: Float(ot.clampLimit))))
        ops.append(.transfer(target.transfer, .encode))
        ops.append(.clamp(ClampOp(lower: 0, upper: 1)))
        return Look(name: "Output transform", inputSpace: source, outputSpace: target, operations: ops)
    }

    /// Converts this look to a pipeline user LUT. This is the only way a look enters the pipeline.
    ///
    /// - `size` must be 17 or 33 (B.2); callers pass the C.4 tier default explicitly.
    /// - `.postPrimaryLook` requires `!containsOutputTransform`; the look is retargeted to DWG/DI on both sides
    ///   (throwing `.toneMappingRequired` if that would need tone mapping) and baked.
    /// - `.completeOutputTransform` requires `containsOutputTransform` and an `outputSpace` matching `output.profile`
    ///   (H.3); otherwise `.duplicateOutputTransform` / `.invalidConfiguration`. The input is retargeted to DWG/DI.
    /// Larger source LUTs are resampled; the error is reported in `bake`.
    public func pipelineUserLUT(placement: LUTPlacement, size: Int, id: UUID, output: OutputConfiguration? = nil) throws
        -> (descriptor: LUTDescriptor, data: LoadedLUT, bake: BakeResult) {
        guard size == 17 || size == 33 else { throw AutoColorError.unsupportedLUTFormat("pipeline LUT size must be 17 or 33") }
        let retargeted: Look
        let outProfile: ColorSpaceProfile
        switch placement {
        case .postPrimaryLook:
            guard !containsOutputTransform else { throw AutoColorError.duplicateOutputTransform }
            retargeted = try self.retargeted(input: .dwgDI, output: .dwgDI)
            outProfile = .dwgDI
        case .completeOutputTransform:
            guard containsOutputTransform else {
                throw AutoColorError.invalidConfiguration("complete-output LUT requires a look containing an output transform")
            }
            guard let output else { throw AutoColorError.invalidConfiguration("complete-output LUT requires the output configuration") }
            guard outputSpace.matchesEncoding(ColorSpace(output: output)) else {
                throw AutoColorError.invalidConfiguration("look outputSpace does not match the delivery profile")
            }
            retargeted = try self.retargeted(input: .dwgDI, output: outputSpace)
            outProfile = output.profile
        }
        let bake = try retargeted.baked(size: size)
        let desc = LUTDescriptor(id: id, size: size, inputProfile: .dwgDI, outputProfile: outProfile, domainMin: .zero, domainMax: .one,
                                 shaper: .none, placement: placement, outOfDomainBehavior: .clampWithDiagnostic, intensity: 1)
        var lut = bake.lut.lut
        lut = try LUT3D(size: lut.size, domainMin: lut.domainMin, domainMax: lut.domainMax, table: lut.table,
                        title: "AutoColorKit \(id.uuidString.lowercased())")
        return (desc, try LoadedLUT(descriptor: desc, lut: lut), bake)
    }

    /// Re-expresses the look between new input/output spaces by wrapping it in conversions. Throws
    /// `.toneMappingRequired` under the same rule as `then`.
    public func retargeted(input: ColorSpace, output: ColorSpace, options: ConversionOptions = ConversionOptions()) throws -> Look {
        let pre = input == inputSpace ? [] : try ColorSpace.conversion(from: input, to: inputSpace, options: options)
        let post = output == outputSpace ? [] : try ColorSpace.conversion(from: outputSpace, to: output, options: options)
        var l = self
        l.inputSpace = input
        l.outputSpace = output
        l.operations = pre + operations + post
        return l
    }
}
