import AutoColorCore
import Foundation
import Metal

/// Caller-owned handle to the single AutoColor shader library (B.1). Create one per device and reuse it for every
/// compile; the Look layer keeps no global or static caches.
/// Immutable after init (all stored properties are `let`); Metal objects are thread-safe for these uses.
public final class LookShaderLibrary: @unchecked Sendable {
    public let device: MTLDevice
    package let library: MTLLibrary
    package let hdrStatsPipeline: MTLComputePipelineState

    public convenience init(device: MTLDevice) throws {
        try self.init(device: device, library: try MetalShaderLibrary.load(device: device))
    }

    /// Uses a caller-supplied library (for example a precompiled `default.metallib` from an Xcode build, B.1 path 1).
    public init(device: MTLDevice, library: MTLLibrary) throws {
        self.device = device
        self.library = library
        guard let f = library.makeFunction(name: "hdr_stats_reduce") else { throw AutoColorError.shaderCompilationFailed("missing hdr_stats_reduce") }
        hdrStatsPipeline = try device.makeComputePipelineState(function: f)
    }
}

/// How a look is compiled for the GPU (Update Plan §7.1).
public enum LookCompileStrategy: String, Sendable, Hashable {
    /// Specialized uber-kernel evaluating every operation analytically (≤ 16 slots, ≤ 2 sampled ops).
    case analytic
    /// The whole chain collapsed into shaper + 3D LUT (`Look.baked`).
    case bakedLUT
    /// Analytic input conversion → baked 3D LUT → analytic output transform (HDR chains containing LUTs).
    case hybrid
}

public struct LookCompileOptions: Sendable, Hashable {
    /// `nil` = automatic: analytic when possible, hybrid for HDR chains with LUTs, otherwise baked.
    public var strategy: LookCompileStrategy?
    /// Lattice size for baked / hybrid strategies (17 constrained devices, 33 standard; C.4).
    public var lutSize: Int
    /// Also build the YCbCr input/output kernels needed for biplanar `CVPixelBuffer`s.
    public var videoSurfaces: Bool

    public init(strategy: LookCompileStrategy? = nil, lutSize: Int = 33, videoSurfaces: Bool = false) {
        self.strategy = strategy
        self.lutSize = lutSize
        self.videoSurfaces = videoSurfaces
    }
}

/// Immutable, caller-owned compiled look (Update Plan §7.2). Holds the specialized pipeline states, LUT buffers and a
/// uniform buffer that is never mutated after creation, so in-flight frames stay valid.
/// Every stored property is a `let`; the Metal objects it references are never mutated after creation.
public final class CompiledLook: @unchecked Sendable {
    public let look: Look
    public let strategy: LookCompileStrategy
    /// Maximum bake error for baked/hybrid strategies (`nil` for analytic).
    public let bakeError: Float?
    public let warnings: [LookWarning]
    public let device: MTLDevice

    package let library: LookShaderLibrary
    package let options: LookCompileOptions
    package let opTypes: [Int32]
    package let sampledKey: [Int]
    package let uniforms: MTLBuffer
    package let lut3D: [MTLBuffer]
    package let lut1D: [MTLBuffer]
    package let pipelines: Pipelines

    /// Specialized states: input layout (RGBA texture / YCbCr) × output kind (RGBA / YCbCr).
    package struct Pipelines: @unchecked Sendable {
        package let rgbaToRGBA: MTLComputePipelineState
        package let ycbcrToRGBA: MTLComputePipelineState?
        package let rgbaToYCbCr: MTLComputePipelineState?
        package let ycbcrToYCbCr: MTLComputePipelineState?
    }

    package init(look: Look, strategy: LookCompileStrategy, bakeError: Float?, warnings: [LookWarning], library: LookShaderLibrary,
                 options: LookCompileOptions, program: LookGPUProgram, uniforms: MTLBuffer, lut3D: [MTLBuffer], lut1D: [MTLBuffer],
                 pipelines: Pipelines) {
        self.look = look
        self.strategy = strategy
        self.bakeError = bakeError
        self.warnings = warnings
        self.library = library
        device = library.device
        self.options = options
        opTypes = program.opTypes
        sampledKey = program.sampledKey
        self.uniforms = uniforms
        self.lut3D = lut3D
        self.lut1D = lut1D
        self.pipelines = pipelines
    }

    /// A new handle for an edited look that shares this one's pipeline states and LUT buffers, with a freshly allocated
    /// uniform buffer — or `nil` when the op-type sequence or sampled payloads changed (recompile instead).
    /// Only analytic compiles can be updated this way.
    public func updating(look newLook: Look) -> CompiledLook? {
        guard strategy == .analytic, let program = try? LookGPUEncoder.encode(newLook.operations),
              program.opTypes == opTypes, program.sampledKey == sampledKey,
              let buffer = LookCompiler.makeUniformBuffer(program, device: device) else { return nil }
        return CompiledLook(look: newLook, strategy: .analytic, bakeError: nil, warnings: newLook.validate(), library: library, options: options,
                            program: program, uniforms: buffer, lut3D: lut3D, lut1D: lut1D, pipelines: pipelines)
    }
}

/// Stateless look compiler (Update Plan §7.1).
public enum LookCompiler {
    /// Compiles with a caller-owned shader library (fast path: specialization only).
    public static func compile(_ look: Look, library: LookShaderLibrary, options: LookCompileOptions = LookCompileOptions()) throws -> CompiledLook {
        var warnings = look.validate()
        let plan = try plan(look, options: options, warnings: &warnings)
        guard let uniforms = makeUniformBuffer(plan.program, device: library.device) else {
            throw AutoColorError.memoryBudgetExceeded("look uniform buffer")
        }
        let device = library.device
        func buffer(_ nodes: [SIMD4<Float>]) throws -> MTLBuffer {
            guard let b = device.makeBuffer(bytes: nodes, length: max(nodes.count, 1) * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared) else {
                throw AutoColorError.memoryBudgetExceeded("look LUT buffer")
            }
            return b
        }
        let placeholder = try buffer([SIMD4<Float>](repeating: .zero, count: 8))
        let l3 = try (0..<LookGPUProgram.maxSampled).map { k in
            k < plan.program.lut3D.count ? try buffer(plan.program.lut3D[k].table.map { SIMD4($0, 1) }) : placeholder
        }
        let l1 = try (0..<LookGPUProgram.maxSampled).map { k -> MTLBuffer in
            guard k < plan.program.lut1D.count, let l = plan.program.lut1D[k] else { return placeholder }
            return try buffer(l.table.map { SIMD4($0, 1) })
        }
        let pipelines = try makePipelines(plan.program.opTypes, library: library, video: options.videoSurfaces)
        return CompiledLook(look: look, strategy: plan.strategy, bakeError: plan.bakeError, warnings: warnings, library: library, options: options,
                            program: plan.program, uniforms: uniforms, lut3D: l3, lut1D: l1, pipelines: pipelines)
    }

    /// Convenience that loads the shader library first (slow: compiles the shader source under `swift test`).
    public static func compile(_ look: Look, device: MTLDevice, options: LookCompileOptions = LookCompileOptions()) throws -> CompiledLook {
        try compile(look, library: LookShaderLibrary(device: device), options: options)
    }

    struct Plan {
        var strategy: LookCompileStrategy
        var program: LookGPUProgram
        var bakeError: Float?
    }

    static func plan(_ look: Look, options: LookCompileOptions, warnings: inout [LookWarning]) throws -> Plan {
        guard LookLUT3D.sizeRange.contains(options.lutSize) else { throw LookError.invalidOperation("lutSize must be in 2...129") }
        let analytic = try? LookGPUEncoder.encode(look.operations)
        let hdr = look.inputSpace.isHDR || look.outputSpace.isHDR
        let hasLUT = look.operations.contains(where: \.isSampled)
        let chosen: LookCompileStrategy = options.strategy ?? (analytic != nil ? .analytic : (hdr && hasLUT ? .hybrid : .bakedLUT))
        switch chosen {
        case .analytic:
            guard let analytic else { throw LookError.invalidOperation("look cannot run analytically (> 16 slots, > 2 sampled ops or sampled blends)") }
            return Plan(strategy: .analytic, program: analytic, bakeError: nil)
        case .bakedLUT:
            let shaper = ExportBaking.needsShaper(look) ? try Look.logShaper(maxValue: look.inputSpace.isHDR ? 50 : 64) : nil
            let bake = try look.baked(size: options.lutSize, shaper: shaper)
            warnings.append(LookWarning(code: "gpuBaked", message: "compiled as a baked \(options.lutSize)³ LUT (max error \(bake.maxError))"))
            return Plan(strategy: .bakedLUT, program: try encodeOrThrow([.lut3D(bake.lut)]), bakeError: bake.maxError)
        case .hybrid:
            let (prefix, middle, suffix) = hybridSplit(look.operations)
            var ops = prefix
            var err: Float = 0
            if !middle.isEmpty {
                let linearMiddle = prefix.contains { if case .transfer(_, .decode) = $0 { return true }; return false } || look.inputSpace.transfer.isLinear
                let shaper = linearMiddle ? try Look.logShaper(maxValue: 64) : nil
                let bake = try Look(inputSpace: look.inputSpace, outputSpace: look.outputSpace, operations: middle).baked(size: options.lutSize, shaper: shaper)
                ops.append(.lut3D(bake.lut))
                err = bake.maxError
            }
            ops += suffix
            warnings.append(LookWarning(code: "gpuHybrid", message: "analytic in/out transforms around a baked \(options.lutSize)³ core (max error \(err))"))
            return Plan(strategy: .hybrid, program: try encodeOrThrow(ops), bakeError: err)
        }
    }

    static func encodeOrThrow(_ ops: [ColorOperation]) throws -> LookGPUProgram {
        do { return try LookGPUEncoder.encode(ops) } catch {
            throw LookError.invalidOperation("cannot encode GPU program: \(error)")
        }
    }

    /// Prefix of input-conversion ops and suffix of output-transform ops kept analytic in the hybrid strategy.
    static func hybridSplit(_ ops: [ColorOperation]) -> ([ColorOperation], [ColorOperation], [ColorOperation]) {
        func isInput(_ op: ColorOperation) -> Bool {
            switch op {
            case .transfer, .gamut, .range, .matrix, .exposure: return true
            default: return false
            }
        }
        func isOutput(_ op: ColorOperation) -> Bool {
            switch op {
            case .toneMap, .gamut, .gamutMap, .clamp, .transfer, .range: return true
            default: return false
            }
        }
        var start = 0
        while start < ops.count && isInput(ops[start]) { start += 1 }
        var end = ops.count
        while end > start && isOutput(ops[end - 1]) { end -= 1 }
        return (Array(ops[..<start]), Array(ops[start..<end]), Array(ops[end...]))
    }

    package static func makeUniformBuffer(_ p: LookGPUProgram, device: MTLDevice) -> MTLBuffer? {
        device.makeBuffer(bytes: p.uniforms, length: p.uniforms.count * MemoryLayout<Float>.stride, options: .storageModeShared)
    }

    static func makePipelines(_ types: [Int32], library: LookShaderLibrary, video: Bool) throws -> CompiledLook.Pipelines {
        func state(_ name: String, input: Int32) throws -> MTLComputePipelineState {
            let cv = MTLFunctionConstantValues()
            var count = Int32(types.count)
            cv.setConstantValue(&count, type: .int, index: 0)
            for i in 0..<LookGPUProgram.maxSlots {
                var t: Int32 = i < types.count ? types[i] : 0
                cv.setConstantValue(&t, type: .int, index: 1 + i)
            }
            var inp = input
            cv.setConstantValue(&inp, type: .int, index: 17)
            do {
                let f = try library.library.makeFunction(name: name, constantValues: cv)
                return try library.device.makeComputePipelineState(function: f)
            } catch {
                throw AutoColorError.shaderCompilationFailed("\(name): \(error.localizedDescription)")
            }
        }
        return CompiledLook.Pipelines(
            rgbaToRGBA: try state("look_apply_rgba", input: 0),
            ycbcrToRGBA: video ? try state("look_apply_rgba", input: 1) : nil,
            rgbaToYCbCr: video ? try state("look_apply_ycbcr", input: 0) : nil,
            ycbcrToYCbCr: video ? try state("look_apply_ycbcr", input: 1) : nil)
    }
}
