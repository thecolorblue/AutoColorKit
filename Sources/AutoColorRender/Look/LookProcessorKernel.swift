import AutoColorCore
import CoreImage
import Foundation
import Metal

/// Core Image bridge: runs the compiled look's compute pipeline on the CI-provided command buffer and textures, so
/// Core Image output matches the `MTLTexture` path (same kernel, tetrahedral; no `CIColorCube`).
package final class LookProcessorKernel: CIImageProcessorKernel {
    package static let argumentKey = "AutoColorKit.CompiledLook"

    override package class var outputFormat: CIFormat { .RGBAh }

    override package class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }

    override package class var synchronizeInputs: Bool { false }

    override package class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override package class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?,
                                        output: CIImageProcessorOutput) throws {
        guard let compiled = arguments?[argumentKey] as? CompiledLook else {
            throw AutoColorError.invalidConfiguration("missing compiled look")
        }
        guard let input = inputs?.first, let src = input.metalTexture, let dst = output.metalTexture, let cb = output.metalCommandBuffer else {
            throw AutoColorError.invalidConfiguration("Core Image did not provide Metal textures")
        }
        try LookRenderer.encode(compiled, source: src, destination: dst, commandBuffer: cb)
    }
}

extension CIImage {
    /// Applies a compiled look. The image is converted from the Core Image working space into `look.inputSpace` and
    /// back from `look.outputSpace` through their `CGColorSpace`s; when a space has no `CGColorSpace` equivalent
    /// (e.g. DWG/DI), working-space values are passed to the kernel unchanged. Returns an empty image on failure.
    public func applying(_ compiled: CompiledLook) -> CIImage {
        var input = self
        if let cs = compiled.look.inputSpace.cgColorSpace { input = input.matchedFromWorkingSpace(to: cs) ?? input }
        do {
            var out = try LookProcessorKernel.apply(withExtent: input.extent, inputs: [input],
                                                    arguments: [LookProcessorKernel.argumentKey: compiled])
            if let cs = compiled.look.outputSpace.cgColorSpace { out = out.matchedToWorkingSpace(from: cs) ?? out }
            return out
        } catch {
            return CIImage.empty()
        }
    }
}
