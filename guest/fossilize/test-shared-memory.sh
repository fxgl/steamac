#!/bin/sh
# Run after guest/fossilize/build.sh; uses the same patched FeatureFilter, without a GPU or a VM.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
src=$root/work/build/guest-fossilize/src
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/shared.comp" <<'GLSL'
#version 450
layout(local_size_x = 1024) in;
layout(binding = 0) buffer Out { vec2 result[]; };
#ifdef SPECIALIZE
layout(constant_id = 7) const uint weights = 2752;
#else
const uint weights = COUNT;
#endif
shared vec2 values[2752];
shared float weight[weights];
void main() {
    uint i = gl_LocalInvocationID.x;
    values[i] = result[i];
    weight[i] = result[i].x;
    barrier();
    uint j = (i + 1) % 1024;
    result[i] = values[j] * weight[j];
}
GLSL
for count in 2752 2688 2689; do
    glslangValidator -V --quiet --target-env vulkan1.3 -DCOUNT=$count --source-entrypoint main -e "size$count" \
        "$tmp/shared.comp" -o "$tmp/$count.spv"
done
glslangValidator -V --quiet --target-env vulkan1.3 -DSPECIALIZE --source-entrypoint main -e specialized \
    "$tmp/shared.comp" -o "$tmp/spec.spv"
spirv-link --target-env vulkan1.3 "$tmp/2752.spv" "$tmp/2688.spv" "$tmp/2689.spv" "$tmp/spec.spv" -o "$tmp/linked.spv"
spirv-val --target-env vulkan1.3 "$tmp/linked.spv"
cat > "$tmp/filter.cpp" <<'CPP'
#include "volk.h"
#include "fossilize_feature_filter.hpp"
#include <cstdio>
#include <fstream>
#include <vector>

int main(int, char **argv)
{
    std::ifstream file(argv[1], std::ios::binary | std::ios::ate);
    if (!file) return 1;
    std::vector<uint32_t> code(size_t(file.tellg()) / 4);
    if (!file.seekg(0).read(reinterpret_cast<char *>(code.data()), code.size() * 4)) return 1;
    VkShaderModuleCreateInfo module = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO };
    module.pCode = code.data();
    module.codeSize = code.size() * 4;
    VkPhysicalDeviceFeatures2 features = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 };
    VkPhysicalDeviceProperties2 props = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2 };
    auto &limits = props.properties.limits;
    limits.maxComputeWorkGroupInvocations = 1024;
    limits.maxComputeWorkGroupSize[0] = 1024;
    limits.maxComputeWorkGroupSize[1] = limits.maxComputeWorkGroupSize[2] = 1;
    uint32_t weights = 1024;
    VkSpecializationMapEntry map = { 7, 0, sizeof(weights) };
    VkSpecializationInfo spec = { 1, &map, sizeof(weights), &weights };
    for (unsigned limit : { 32768u, 65536u }) {
        Fossilize::FeatureFilter filter;
        limits.maxComputeSharedMemorySize = limit;
        VkComputePipelineCreateInfo pipeline = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO };
        pipeline.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        pipeline.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
        pipeline.stage.module = (VkShaderModule)1;
        if (!filter.init(VK_API_VERSION_1_3, nullptr, 0, &features, &props) ||
            !filter.shader_module_is_supported(&module) ||
            !filter.register_shader_module_info(pipeline.stage.module, &module)) return 1;
        struct Case { const char *entry; unsigned bytes; };
        for (Case c : { Case{"size2752", 33024}, Case{"size2688", 32768}, Case{"size2689", 32772}, Case{"specialized", 26112} }) {
            pipeline.stage.pName = c.entry;
            pipeline.stage.pSpecializationInfo = c.bytes == 26112 ? &spec : nullptr;
            bool supported = filter.compute_pipeline_is_supported(&pipeline);
            printf("%s: %u bytes, limit %u: %s\n", c.entry, c.bytes, limit, supported ? "replay" : "skip");
            if (supported != (c.bytes <= limit)) return 1;
        }
        filter.unregister_shader_module_info(pipeline.stage.module);
    }
}
CPP
c++ -std=c++14 -O1 -fno-exceptions -I"$src/cli" -I"$src/cli/volk" -I"$src/khronos" \
    -I"$src/cli/SPIRV-Headers/include/spirv/unified1" -c "$src/cli/fossilize_feature_filter.cpp" -o "$tmp/filter.o"
for test in "$src/test/feature_filter_test.cpp" "$tmp/filter.cpp"; do
    c++ -std=c++14 -I"$src/cli" -I"$src/cli/volk" -I"$src/khronos" "$test" "$tmp/filter.o" -o "$tmp/check"
    "$tmp/check" "$tmp/linked.spv"
done
