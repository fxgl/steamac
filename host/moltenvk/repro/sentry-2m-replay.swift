// Replay the private Metal attachments without modifying their source.
// swift sentry-2m-replay.swift 2M-1.metal 2M-0.metal 2Mb-1.metal 2Mb-0.metal
import Foundation
import Metal

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 5 else {
    fail("usage: swift sentry-2m-replay.swift <2M VS> <2M FS> <2Mb VS> <2Mb FS>")
}
guard let device = MTLCreateSystemDefaultDevice() else { fail("no Metal device") }
let options = MTLCompileOptions()
options.languageVersion = .version3_0

func compile(_ source: String, _ label: String) -> MTLFunction {
    do {
        let library = try device.makeLibrary(source: source, options: options)
        guard let function = library.makeFunction(name: "main0") else { fail("\(label): no main0") }
        return function
    } catch {
        fail("\(label): could not compile Metal library: \(error)")
    }
}

func capture(_ index: Int) -> MTLFunction {
    let path = args[index]
    do {
        return compile(try String(contentsOfFile: path, encoding: .utf8), path)
    } catch {
        fail("\(path): \(error)")
    }
}

func replay(_ label: String, vertex: MTLFunction, fragment: MTLFunction,
            control: String, hasInstanceAttribute: Bool, expectedVarying: String) {
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = vertex
    descriptor.fragmentFunction = fragment
    descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
    let layout = MTLVertexDescriptor()
    layout.attributes[0].format = .float3
    if hasInstanceAttribute {
        layout.attributes[1].format = .uint
        layout.attributes[1].offset = 12
    }
    layout.layouts[0].stride = hasInstanceAttribute ? 16 : 12
    descriptor.vertexDescriptor = layout

    do {
        _ = try device.makeRenderPipelineState(descriptor: descriptor)
        fail("\(label): unexpectedly linked rejected pair")
    } catch {
        let diagnostic = (error as NSError).localizedDescription
        guard diagnostic.contains(expectedVarying), diagnostic.contains("Fragment input") else {
            fail("\(label): wrong pipeline error: \(diagnostic)")
        }
        print("\(label): \(diagnostic)")
    }

    descriptor.fragmentFunction = compile(control, "\(label) control")
    do {
        _ = try device.makeRenderPipelineState(descriptor: descriptor)
    } catch {
        fail("\(label): conforming control did not link: \(error)")
    }
}

replay("2M", vertex: capture(1), fragment: capture(2), control: """
#include <metal_stdlib>
using namespace metal;
struct StageIn {
    float4 a [[user(locn1)]];
    float4 b [[user(locn2), centroid_perspective]];
    float4 c [[user(locn3)]];
    uint id [[user(locn4)]];
    float3 d [[user(locn5)]];
};
fragment float4 main0(StageIn in [[stage_in]]) {
    return in.a + in.b + in.c + float4(in.d, float(in.id));
}
""", hasInstanceAttribute: true, expectedVarying: "user(locn3)")
replay("2Mb", vertex: capture(3), fragment: capture(4), control: """
#include <metal_stdlib>
using namespace metal;
fragment float4 main0() { return float4(1.0); }
""", hasInstanceAttribute: false, expectedVarying: "user(locn0)")
print("PASS: original pairs rejected and location-compatible controls linked")
