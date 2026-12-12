#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint32_t v[4]; } Pixel;

static uint32_t input(unsigned index, unsigned lane)
{
    const uint32_t bases[] = { 0x3f800001u, 0x40100003u, 0xbf800005u };
    return bases[lane] + index * (11u + 7u * lane);
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc != 4) {
            fprintf(stderr, "usage: %s <shader.metal> <element count or --reject> <threadgroup bytes>\n", argv[0]);
            return 2;
        }
        const BOOL reject = strcmp(argv[2], "--reject") == 0;
        unsigned count = reject ? 0 : (unsigned)strtoul(argv[2], NULL, 10);
        NSUInteger bytes = strtoul(argv[3], NULL, 10);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) { fprintf(stderr, "FAIL no Metal device\n"); return 1; }
        if ((reject && bytes <= device.maxThreadgroupMemoryLength) ||
            (!reject && bytes > device.maxThreadgroupMemoryLength)) {
            fprintf(stderr, "FAIL expected layout %lu incompatible with device limit %lu\n",
                    (unsigned long)bytes, (unsigned long)device.maxThreadgroupMemoryLength);
            return 1;
        }
        NSError *error = nil;
        NSString *source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
        if (!source) { fprintf(stderr, "FAIL source: %s\n", error.description.UTF8String); return 1; }
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_0;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:options error:&error];
        if (!library) { fprintf(stderr, "FAIL library %s: %s\n", argv[1], error.description.UTF8String); return 1; }
        id<MTLFunction> function = [library newFunctionWithName:@"main0"];
        if (!function) { fprintf(stderr, "FAIL missing main0 in %s\n", argv[1]); return 1; }
        MTLComputePipelineDescriptor *descriptor = [MTLComputePipelineDescriptor new];
        descriptor.computeFunction = function;
        descriptor.maxTotalThreadsPerThreadgroup = 256;
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithDescriptor:descriptor
            options:MTLPipelineOptionNone reflection:nil error:&error];
        if (reject) {
            NSString *expected = [NSString stringWithFormat:@"Threadgroup memory size (%lu)", (unsigned long)bytes];
            if (pipeline || ![error.description containsString:expected]) {
                fprintf(stderr, "FAIL %s expected %s rejection: %s\n", argv[1], expected.UTF8String,
                        pipeline ? "accepted" : error.description.UTF8String);
                return 1;
            }
            printf("PASS %s rejected %lu threadgroup bytes\n", argv[1], (unsigned long)bytes);
            return 0;
        }
        if (!pipeline) { fprintf(stderr, "FAIL pipeline %s: %s\n", argv[1], error.description.UTF8String); return 1; }
        if (pipeline.staticThreadgroupMemoryLength != bytes) {
            fprintf(stderr, "FAIL %s footprint %lu expected %lu\n", argv[1],
                (unsigned long)pipeline.staticThreadgroupMemoryLength, (unsigned long)bytes);
            return 1;
        }

        id<MTLBuffer> data = [device newBufferWithLength:count * sizeof(Pixel) options:MTLResourceStorageModeShared];
        if (!data) { fprintf(stderr, "FAIL allocating result buffer\n"); return 1; }
        Pixel *pixels = data.contents;
        for (unsigned i = 0; i < count; i++) {
            for (unsigned j = 0; j < 3; j++) pixels[i].v[j] = input(i, j);
            pixels[i].v[3] = 0xffffffffu;
        }
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> command = [queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:data offset:0 atIndex:0];
        [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        if (command.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "FAIL dispatch %s: %s\n", argv[1], command.error.description.UTF8String);
            return 1;
        }
        for (unsigned i = 0; i < count; i++) {
            unsigned next = (i + 1u) % count;
            for (unsigned j = 0; j < 4; j++) {
                uint32_t expected = j == 3 ? 0u : input(next, j) ^ (next % 3u == j ? 0x4000u : 0u);
                if (pixels[i].v[j] != expected) {
                    fprintf(stderr, "FAIL %s result[%u][%u] = %08x expected %08x\n",
                        argv[1], i, j, pixels[i].v[j], expected);
                    return 1;
                }
            }
        }
        printf("PASS %s %lu threadgroup bytes; %u zero-initialized, full-width vectors verified\n",
            argv[1], (unsigned long)bytes, count);
        return 0;
    }
}
