#version 450
#extension GL_ARB_fragment_shader_interlock : require
// Every instance covers all pixels and adds one to each pixel's word and texel, without atomics. In order, instance
// n finds n in the word; the upper half counts those that did not.
#ifdef SAMPLE
layout(sample_interlock_ordered) in;
#else
layout(pixel_interlock_ordered) in;
#define gl_SampleID 0
#endif
layout(location = 0) flat in uint id;
layout(std430, binding = 0) buffer B { uint words[]; };
layout(binding = 1, r32ui) uniform uimage2D image;
void main()
{
	const ivec2 at = ivec2(gl_FragCoord.xy) + ivec2(32 * gl_SampleID, 0);
	const uint i = at.y * 128 + at.x;
	beginInvocationInterlockARB();
	const uint word = words[i];
	const uint texel = imageLoad(image, at).x;
	words[i] = word + ((word & 0xffff) == id ? 1 : 0x10001);
	imageStore(image, at, uvec4(texel + 1));
	endInvocationInterlockARB();
}
