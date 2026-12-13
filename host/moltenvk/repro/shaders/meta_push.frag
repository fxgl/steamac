#version 450
#extension GL_EXT_samplerless_texture_functions : require
#ifdef MULTISAMPLE
layout(set = 0, binding = 1) uniform texture2DMSArray source;
#else
layout(set = 0, binding = 1) uniform texture2DArray source;
#endif
layout(location = 0) out vec4 color;

void main()
{
	// Blue distinguishes a draw that sampled the wrong image from a missing draw.
	color = vec4(texelFetch(source, ivec3(0), 0).rg, 1.0, 1.0);
}
