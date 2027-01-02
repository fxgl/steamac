// Mirror's Edge (#176, Dozen 0007). A successful draw could still fetch every bone index as zero.
#include <catch_amalgamated.hpp>
#define VULKAN_HPP_NO_CONSTRUCTORS
// The pinned Vulkan headers generate invalid comparisons for 32-bit handles.
#define VULKAN_HPP_NO_SPACESHIP_OPERATOR
#include <vulkan/vulkan.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <span>

#include "scaled_vertex_fetch_BONES.h"
#include "scaled_vertex_fetch_SSCALED.h"
#include "scaled_vertex_fetch_UINT.h"
#include "scaled_vertex_fetch_UNORM.h"
#include "scaled_vertex_fetch_USCALED.h"
#include "scaled_vertex_fetch_frag.h"

namespace {
constexpr uint32_t side = 64;
constexpr uint32_t imageBytes = side * side * 4;
constexpr vk::Format target = vk::Format::eR8G8B8A8Unorm;
constexpr vk::DeviceSize vertexOffset = 16;
constexpr uint32_t stride = 8;

struct VertexCase {
    vk::Format format;
    std::span<const uint32_t> shader;
    std::array<int8_t, stride> bytes;
};

void checkFetch(std::initializer_list<VertexCase> inputs);

TEST_CASE("Dozen preserves R8G8B8A8_USCALED bone indices in a vertex shader lookup",
          "[graphics][games][mirrors-edge][dozen][vertex-fetch]")
{
    checkFetch({{vk::Format::eR8G8B8A8Uscaled, BONES_vert, {1, 2, 3, 4}}});
}

TEST_CASE("Dozen converts 8-bit and 16-bit USCALED and SSCALED vertex inputs to floats",
          "[graphics][games][mirrors-edge][dozen][vertex-fetch]")
{
    using enum vk::Format;
    checkFetch({
        // UNORM and UINT were unaffected in the original reproducer.
        {eR8G8B8A8Unorm, UNORM_vert, {1, 2, 3, 4}},
        {eR8G8B8A8Uint, UINT_vert, {1, 2, 3, 4}},
        {eR8G8B8A8Uscaled, USCALED_vert, {1, 2, 3, 4}},
        {eR16G16B16A16Uscaled, USCALED_vert, {1, 0, 2, 0, 3, 0, 4, 0}},
        {eR8G8B8A8Sscaled, SSCALED_vert, {-1, 2, -3, 4}},
        {eR16G16B16A16Sscaled, SSCALED_vert, {-1, -1, 2, 0, -3, -1, 4, 0}},
    });
}

vk::UniquePipeline makePipeline(vk::Device device, vk::PipelineLayout layout,
                                vk::RenderPass pass, const VertexCase& input)
{
    auto vertex = device.createShaderModuleUnique({
        .codeSize = input.shader.size_bytes(), .pCode = input.shader.data()});
    auto fragment = device.createShaderModuleUnique({.codeSize = sizeof(colour_frag), .pCode = colour_frag});
    const vk::PipelineShaderStageCreateInfo stages[] = {
        {.stage = vk::ShaderStageFlagBits::eVertex, .module = *vertex, .pName = "main"},
        {.stage = vk::ShaderStageFlagBits::eFragment, .module = *fragment, .pName = "main"},
    };
    const vk::VertexInputBindingDescription binding{.stride = stride};
    const vk::VertexInputAttributeDescription attribute{.location = 3, .format = input.format};
    const vk::PipelineVertexInputStateCreateInfo fetch{
        .vertexBindingDescriptionCount = 1, .pVertexBindingDescriptions = &binding,
        .vertexAttributeDescriptionCount = 1, .pVertexAttributeDescriptions = &attribute};
    const vk::PipelineInputAssemblyStateCreateInfo assembly{.topology = vk::PrimitiveTopology::eTriangleList};
    const vk::Viewport viewport{.width = side, .height = side, .maxDepth = 1};
    const vk::Rect2D area{.extent = {side, side}};
    const vk::PipelineViewportStateCreateInfo view{
        .viewportCount = 1, .pViewports = &viewport, .scissorCount = 1, .pScissors = &area};
    const vk::PipelineRasterizationStateCreateInfo raster{.lineWidth = 1};
    const vk::PipelineMultisampleStateCreateInfo samples{.rasterizationSamples = vk::SampleCountFlagBits::e1};
    const vk::PipelineColorBlendAttachmentState write{.colorWriteMask = vk::ColorComponentFlags(0xf)};
    const vk::PipelineColorBlendStateCreateInfo blend{.attachmentCount = 1, .pAttachments = &write};
    return device.createGraphicsPipelineUnique({}, {
        .stageCount = 2, .pStages = stages, .pVertexInputState = &fetch, .pInputAssemblyState = &assembly,
        .pViewportState = &view, .pRasterizationState = &raster, .pMultisampleState = &samples,
        .pColorBlendState = &blend, .layout = layout, .renderPass = pass}).value;
}

vk::UniqueRenderPass makeRenderPass(vk::Device device)
{
    const vk::AttachmentDescription attachment{
        .format = target, .samples = vk::SampleCountFlagBits::e1, .loadOp = vk::AttachmentLoadOp::eClear,
        .storeOp = vk::AttachmentStoreOp::eStore, .finalLayout = vk::ImageLayout::eTransferSrcOptimal};
    const vk::AttachmentReference colour{.layout = vk::ImageLayout::eColorAttachmentOptimal};
    const vk::SubpassDescription subpass{.colorAttachmentCount = 1, .pColorAttachments = &colour};
    const vk::SubpassDependency copyAfterDraw{
        .srcSubpass = 0, .dstSubpass = VK_SUBPASS_EXTERNAL,
        .srcStageMask = vk::PipelineStageFlagBits::eColorAttachmentOutput,
        .dstStageMask = vk::PipelineStageFlagBits::eTransfer,
        .srcAccessMask = vk::AccessFlagBits::eColorAttachmentWrite,
        .dstAccessMask = vk::AccessFlagBits::eTransferRead};
    return device.createRenderPassUnique({
        .attachmentCount = 1, .pAttachments = &attachment, .subpassCount = 1, .pSubpasses = &subpass,
        .dependencyCount = 1, .pDependencies = &copyAfterDraw});
}

void drawAndCopy(vk::CommandBuffer cmd, vk::RenderPass pass, vk::Framebuffer framebuffer,
                 vk::Pipeline pipeline, vk::Buffer vertices, vk::Image image, vk::Buffer readback, auto record)
{
    cmd.begin(vk::CommandBufferBeginInfo{});
    const vk::ClearValue clear{};
    cmd.beginRenderPass({.renderPass = pass, .framebuffer = framebuffer,
                         .renderArea = {.extent = {side, side}}, .clearValueCount = 1, .pClearValues = &clear},
                        vk::SubpassContents::eInline);
    cmd.bindPipeline(vk::PipelineBindPoint::eGraphics, pipeline);
    cmd.bindVertexBuffers(0, vertices, vertexOffset);
    record(cmd);
    cmd.endRenderPass();
    const vk::BufferImageCopy copy{
        .imageSubresource = {vk::ImageAspectFlagBits::eColor, 0, 0, 1}, .imageExtent = {side, side, 1}};
    cmd.copyImageToBuffer(image, vk::ImageLayout::eTransferSrcOptimal, readback, copy);
    const vk::MemoryBarrier barrier{.srcAccessMask = vk::AccessFlagBits::eTransferWrite,
                                    .dstAccessMask = vk::AccessFlagBits::eHostRead};
    cmd.pipelineBarrier(vk::PipelineStageFlagBits::eTransfer, vk::PipelineStageFlagBits::eHost,
                        {}, barrier, {}, {});
    cmd.end();
}

void checkPixels(const uint8_t* pixels, const std::array<int, 4>& expected, int tolerance = 0)
{
    unsigned i = 0;
    while (i < imageBytes && std::abs(pixels[i] - expected[i % 4]) <= tolerance)
        ++i;
    if (i < imageBytes)
        UNSCOPED_INFO("pixel " << i / 4 << ", channel " << i % 4 << " expected "
                      << expected[i % 4] << " +/- " << tolerance << ", got " << int(pixels[i]));
    CHECK(i == imageBytes);
}

void withTarget(auto test)
{
    const vk::ApplicationInfo app{.apiVersion = VK_API_VERSION_1_2};
    auto instance = vk::createInstanceUnique({.pApplicationInfo = &app});
    auto adapters = instance->enumeratePhysicalDevices();
    REQUIRE(adapters.size() == 1);
    auto gpu = adapters.front();
    auto props = gpu.getProperties2<vk::PhysicalDeviceProperties2, vk::PhysicalDeviceDriverProperties>();
    REQUIRE(props.get<vk::PhysicalDeviceDriverProperties>().driverID == vk::DriverId::eMesaDozen);

    auto families = gpu.getQueueFamilyProperties();
    uint32_t family = 0;
    while (family < families.size() && !(families[family].queueFlags & vk::QueueFlagBits::eGraphics))
        ++family;
    REQUIRE(family < families.size());
    const float priority = 1;
    const vk::DeviceQueueCreateInfo queueInfo{.queueFamilyIndex = family, .queueCount = 1,
                                               .pQueuePriorities = &priority};
    vk::DeviceCreateInfo deviceInfo{};
    deviceInfo.queueCreateInfoCount = 1;
    deviceInfo.pQueueCreateInfos = &queueInfo;
    auto device = gpu.createDeviceUnique(deviceInfo);
    auto queue = device->getQueue(family, 0);
    auto pool = device->createCommandPoolUnique({.queueFamilyIndex = family});
    auto layout = device->createPipelineLayoutUnique({});

    const auto memory = gpu.getMemoryProperties();
    auto allocate = [&](vk::MemoryRequirements req, vk::MemoryPropertyFlags flags) {
        uint32_t i = 0;
        while (i < memory.memoryTypeCount &&
               (!(req.memoryTypeBits & (1u << i)) || (memory.memoryTypes[i].propertyFlags & flags) != flags))
            ++i;
        REQUIRE(i < memory.memoryTypeCount);
        return device->allocateMemoryUnique({.allocationSize = req.size, .memoryTypeIndex = i});
    };
    // Declare allocations first so the bound resources are destroyed before their memory.
    vk::UniqueDeviceMemory imageMemory, readbackMemory;
    auto image = device->createImageUnique({
        .imageType = vk::ImageType::e2D, .format = target, .extent = {side, side, 1},
        .mipLevels = 1, .arrayLayers = 1, .samples = vk::SampleCountFlagBits::e1,
        .usage = vk::ImageUsageFlagBits::eColorAttachment | vk::ImageUsageFlagBits::eTransferSrc});
    imageMemory = allocate(device->getImageMemoryRequirements(*image), vk::MemoryPropertyFlagBits::eDeviceLocal);
    device->bindImageMemory(*image, *imageMemory, 0);
    auto view = device->createImageViewUnique({
        .image = *image, .viewType = vk::ImageViewType::e2D, .format = target,
        .subresourceRange = {vk::ImageAspectFlagBits::eColor, 0, 1, 0, 1}});
    auto pass = makeRenderPass(*device);
    auto framebuffer = device->createFramebufferUnique({
        .renderPass = *pass, .attachmentCount = 1, .pAttachments = &*view, .width = side, .height = side, .layers = 1});

    auto buffer = [&](vk::UniqueDeviceMemory& storage, vk::DeviceSize bytes, vk::BufferUsageFlags usage) {
        auto b = device->createBufferUnique({.size = bytes, .usage = usage});
        storage = allocate(device->getBufferMemoryRequirements(*b),
                           vk::MemoryPropertyFlagBits::eHostVisible | vk::MemoryPropertyFlagBits::eHostCoherent);
        device->bindBufferMemory(*b, *storage, 0);
        return b;
    };
    auto readback = buffer(readbackMemory, imageBytes, vk::BufferUsageFlagBits::eTransferDst);
    auto* pixels = static_cast<uint8_t*>(device->mapMemory(*readbackMemory, 0, VK_WHOLE_SIZE));

    auto upload = [&](vk::UniqueDeviceMemory& storage, vk::BufferUsageFlags usage, const auto& data) {
        auto b = buffer(storage, sizeof(data), usage);
        std::memcpy(device->mapMemory(*storage, 0, VK_WHOLE_SIZE), &data, sizeof(data));
        device->unmapMemory(*storage);
        return b;
    };
    auto submit = [&](const VertexCase& input, vk::Buffer vertices, auto record) {
        auto pipeline = makePipeline(*device, *layout, *pass, input);
        auto commands = device->allocateCommandBuffersUnique({.commandPool = *pool, .commandBufferCount = 1});
        auto cmd = *commands.front();
        drawAndCopy(cmd, *pass, *framebuffer, *pipeline, vertices, *image, *readback, record);
        const vk::SubmitInfo submit{.commandBufferCount = 1, .pCommandBuffers = &cmd};
        // A missing copy must not leave the previous draw looking correct.
        std::fill_n(pixels, imageBytes, 0);
        queue.submit(submit);
        queue.waitIdle();
        return pixels;
    };
    test(upload, submit);
    device->unmapMemory(*readbackMemory);
}

void checkFetch(std::initializer_list<VertexCase> inputs)
{
    withTarget([&](auto upload, auto submit) {
        for (const auto& input : inputs) {
            CAPTURE(vk::to_string(input.format));
            vk::UniqueDeviceMemory memory;
            std::array<int8_t, vertexOffset + 3 * stride> data{};
            for (int i = 0; i < 3; ++i)
                std::copy(input.bytes.begin(), input.bytes.end(), data.begin() + vertexOffset + i * stride);
            auto vertices = upload(memory, vk::BufferUsageFlagBits::eVertexBuffer, data);
            const auto* pixels = submit(input, *vertices, [](vk::CommandBuffer cmd) { cmd.draw(3, 1, 0, 0); });
            // The shader outputs (1, 2, 3, 4) / 4. Allow one UNORM step for rounding.
            checkPixels(pixels, {64, 128, 191, 255}, 1);
        }
    });
}

TEST_CASE("Dozen retains an index buffer bound before a non-indexed draw",
          "[graphics][dozen][index-buffer]")
{
    enum class Draw { skip, direct, indirect };
    using enum Draw;
    withTarget([](auto upload, auto submit) {
        // The UINT shader divides by four. Its corner pattern repeats every four vertex IDs.
        using Vertex = std::array<int8_t, stride>;
        constexpr Vertex red{4, 0, 0, 4}, green{0, 4, 0, 4}, blue{0, 0, 4, 4};
        static_assert(vertexOffset == 2 * stride);
        constexpr Vertex data[]{
            {}, {}, red, red, red, {}, green, green, green, {}, blue, blue, blue};
        constexpr std::array<uint16_t, 3> a{0, 1, 2}, b{4, 5, 6};
        vk::UniqueDeviceMemory vertexMemory, memoryA, memoryB;
        auto vertices = upload(vertexMemory, vk::BufferUsageFlagBits::eVertexBuffer, data);
        auto bufferA = upload(memoryA, vk::BufferUsageFlagBits::eIndexBuffer, a);
        auto bufferB = upload(memoryB, vk::BufferUsageFlagBits::eIndexBuffer, b);
        const VertexCase input{vk::Format::eR8G8B8A8Uint, UINT_vert, {}};

        vk::UniqueDeviceMemory plainMem, indexedMem;
        constexpr VkDrawIndirectCommand plainArgs{3, 1, 8, 0};
        constexpr VkDrawIndexedIndirectCommand indexedArgs{3, 1, 0, 0, 0};
        auto plain = upload(plainMem, vk::BufferUsageFlagBits::eIndirectBuffer, plainArgs);
        auto indexed = upload(indexedMem, vk::BufferUsageFlagBits::eIndirectBuffer, indexedArgs);

        auto check = [&](bool bindB, Draw middle, Draw last, std::array<int, 4> expected) {
            CAPTURE(bindB, middle, last);
            const auto* pixels = submit(input, *vertices, [&](vk::CommandBuffer cmd) {
                cmd.bindIndexBuffer(*bufferA, 0, vk::IndexType::eUint16);
                cmd.drawIndexed(3, 1, 0, 0, 0); // Establish A in the backend.
                if (bindB)
                    cmd.bindIndexBuffer(*bufferB, 0, vk::IndexType::eUint16);
                if (middle == direct)
                    cmd.draw(3, 1, 8, 0);
                if (middle == indirect)
                    cmd.drawIndirect(*plain, 0, 1, sizeof(plainArgs));
                if (last == direct)
                    cmd.drawIndexed(3, 1, 0, 0, 0);
                if (last == indirect)
                    cmd.drawIndexedIndirect(*indexed, 0, 1, sizeof(indexedArgs));
            });
            checkPixels(pixels, expected);
        };

        for (Draw middle : {direct, indirect})
            check(true, middle, skip, {0, 0, 255, 255}); // The intervening draw ran.
        for (Draw last : {direct, indirect}) {
            check(true, skip, last, {0, 255, 0, 255}); // B works without interruption.
            for (Draw middle : {direct, indirect}) {
                check(false, middle, last, {255, 0, 0, 255}); // A stays bound.
                check(true, middle, last, {0, 255, 0, 255}); // B survives the middle draw.
            }
        }
    });
}
} // namespace
