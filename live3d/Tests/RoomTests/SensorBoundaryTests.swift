import Metal
import XCTest
@testable import LiveSplat

final class SensorBoundaryTests: XCTestCase {
    func testMarkDistinguishesSensorBoundaryFromAnActualMatteEdge() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal hardware unavailable")
        }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: MetalEdgeShader.source, options: nil)
        let mark = try XCTUnwrap(library.makeFunction(name: "mark"))
        let pipeline = try device.makeComputePipelineState(function: mark)

        // Both far edges end inside their last tile. The short tiles still
        // have room for a corner hole and its one-pixel neighbourhood.
        let width = 39, height = 41
        let tileSize = 16
        let columns = (width + tileSize - 1) / tileSize
        let rows = (height + tileSize - 1) / tileSize
        let tileCount = columns * rows
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Float, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let matte = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let flags = try XCTUnwrap(device.makeBuffer(
            length: tileCount * MemoryLayout<UInt32>.stride, options: .storageModeShared
        ))
        let flagValues = flags.contents().bindMemory(to: UInt32.self, capacity: tileCount)
        let region = MTLRegionMake2D(0, 0, width, height)
        let threadgroup = MTLSize(width: tileSize, height: tileSize, depth: 1)
        let grid = MTLSize(width: columns, height: rows, depth: 1)

        func classify(_ pixels: [Float16], params: SIMD4<Float>, label: String) throws -> [UInt32] {
            pixels.withUnsafeBytes {
                matte.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!,
                              bytesPerRow: width * MemoryLayout<Float16>.stride)
            }
            for index in 0..<tileCount {
                flagValues[index] = .max
            }
            var dims = SIMD2<UInt32>(UInt32(width), UInt32(height))
            var maskParams = params
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(matte, index: 2)
            encoder.setBuffer(flags, offset: 0, index: 3)
            encoder.setBytes(&maskParams, length: MemoryLayout<SIMD4<Float>>.size, index: 11)
            encoder.setBytes(&dims, length: MemoryLayout<SIMD2<UInt32>>.size, index: 12)
            encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: threadgroup)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed, "\(label): \(String(describing: command.error))")
            return Array(UnsafeBufferPointer(start: flagValues, count: tileCount))
        }

        // Bit 1 means covered. Bit 0 means that covered tile also has an open sample.
        let covered: UInt32 = 2, mixed: UInt32 = 3
        let expectedOpaque = [UInt32](repeating: covered, count: tileCount)
        let opaque = [Float16](repeating: 1, count: width * height)
        for inset: Float in [0, 4.5] {
            let first = Int(inset)
            for flipped in [false, true] {
                let label = "inset \(inset), flipped \(flipped)"
                let params = SIMD4<Float>(inset, inset, inset > 0 ? 1 : 0, flipped ? 1 : 0)
                XCTAssertEqual(try classify(opaque, params: params, label: label), expectedOpaque, label)

                for corner in [(x: first, y: first, tile: 0),
                               (x: width - 1 - first, y: height - 1 - first, tile: tileCount - 1)] {
                    var punctured = opaque
                    let row = flipped ? height - 1 - corner.y : corner.y
                    punctured[row * width + corner.x] = 0
                    var expected = expectedOpaque
                    expected[corner.tile] = mixed
                    let probe = "\(label), hole in tile \(corner.tile)"
                    XCTAssertEqual(try classify(punctured, params: params, label: probe), expected, probe)
                }
            }
        }
    }
}
