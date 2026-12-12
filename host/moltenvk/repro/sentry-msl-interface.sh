#!/bin/sh
# Reduced translator inputs, not Vulkan conformance cases. Exercise the shapes of
# the reported MSL failures even when the generating application is unavailable.
# Usage: sh sentry-msl-interface.sh <patched spirv-cross CLI>
set -eu
spvc=${1:?SPIRV-Cross CLI required}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# FN: stage bool2 -> short2. GD: widened normal -> packed_float3 beside a uint.
# G9/GA: SPIR-V 1.4 with a referenced descriptor missing from OpEntryPoint.
# HV: copying a local array whose element struct has explicit member offsets.
spirv-as --target-env spv1.4 -o "$work/interface.spv" - <<'ASM'
OpCapability Shader
OpMemoryModel Logical GLSL450
OpEntryPoint Vertex %main "main" %position %flags
OpDecorate %position BuiltIn Position
OpDecorate %flags Location 0
OpDecorate %flags Flat
OpDecorate %output DescriptorSet 0
OpDecorate %output Binding 0
OpDecorate %data Block
OpMemberDecorate %data 0 Offset 0
OpMemberDecorate %data 1 Offset 12
OpMemberDecorate %elem 0 Offset 0
%void = OpTypeVoid
%fn = OpTypeFunction %void
%bool = OpTypeBool
%u = OpTypeInt 32 0
%f = OpTypeFloat 32
%v2b = OpTypeVector %bool 2
%v3 = OpTypeVector %f 3
%v4 = OpTypeVector %f 4
%zero = OpConstant %u 0
%one = OpConstant %u 1
%two = OpConstant %u 2
%f1 = OpConstant %f 1
%v = OpConstantComposite %v4 %f1 %f1 %f1 %f1
%yes = OpConstantTrue %bool
%no = OpConstantFalse %bool
%bits = OpConstantComposite %v2b %yes %no
%data = OpTypeStruct %v3 %u
%elem = OpTypeStruct %v4
%array = OpTypeArray %elem %two
%local = OpTypePointer Function %array
%localV = OpTypePointer Function %v4
%outV = OpTypePointer Output %v4
%outB = OpTypePointer Output %v2b
%ssbo = OpTypePointer StorageBuffer %data
%normal = OpTypePointer StorageBuffer %v3
%position = OpVariable %outV Output
%flags = OpVariable %outB Output
%output = OpVariable %ssbo StorageBuffer
%main = OpFunction %void None %fn
%entry = OpLabel
%tmp = OpVariable %local Function
%item = OpCompositeConstruct %elem %v
%pair = OpCompositeConstruct %array %item %item
OpStore %tmp %pair
%p = OpAccessChain %localV %tmp %one %zero
%value = OpLoad %v4 %p
OpStore %position %value
OpStore %flags %bits
%field = OpAccessChain %normal %output %zero
OpStore %field %value
OpReturn
OpFunctionEnd
ASM
# FP: GLSL does not encode the leaf's imageStore on its callers' image
# variables. The same helper must accept both write and read_write images.
glslangValidator -V --quiet --stdin -S comp -o "$work/nested.spv" <<'GLSL'
#version 450
#extension GL_EXT_shader_image_load_formatted : require
layout(local_size_x=1) in;
layout(binding=0) uniform image2D dest;
layout(binding=1) uniform readonly image2D src;
layout(binding=2) uniform image2D mixed;
void put(image2D dst, vec4 v) { imageStore(dst, ivec2(0), v); }
void wrapper(image2D dst, readonly image2D value) { put(dst, imageLoad(value, ivec2(0))); }
void main() {
    wrapper(dest, src);
    put(mixed, imageLoad(mixed, ivec2(1)));
}
GLSL
spirv-val --target-env vulkan1.0 "$work/nested.spv"
for version in 20400 30000; do
    case $version in 20400) std=macos-metal2.4 ;; 30000) std=metal3.0 ;; esac
    "$spvc" "$work/interface.spv" --msl --msl-version "$version" --msl-argument-buffers --output "$work/interface.metal"
    xcrun -sdk macosx metal "-std=$std" -c "$work/interface.metal" -o "$work/interface.air"
    for binding in direct arguments; do
        set --
        if [ "$binding" = arguments ]; then set -- --msl-argument-buffers; fi
        "$spvc" "$work/nested.spv" --msl --msl-version "$version" "$@" --output "$work/nested.metal"
        xcrun -sdk macosx metal "-std=$std" -c "$work/nested.metal" -o "$work/nested.air"
        # Successful compilation alone would also allow over-promoting every resource.
        grep -Fq 'texture2d<float, access::write> dest ' "$work/nested.metal"
        grep -Fq 'texture2d<float, access::read_write> mixed ' "$work/nested.metal"
        grep -Fq 'texture2d<float> src ' "$work/nested.metal"
    done
done
echo 'PASS: MSL stage flags, packed normal, local struct array, referenced descriptor and nested image access'
