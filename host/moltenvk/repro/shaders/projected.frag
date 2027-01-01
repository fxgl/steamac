#version 450
// projected_samples.c. SHAPE: how the texture is read; REFERENCE: the same with a reciprocal,
// which Metal does not fuse with the interpolation.
layout(set = 0, binding = 0) uniform sampler2D t;
layout(set = 0, binding = 1) uniform sampler2DArray a;
layout(location = 0) sample in vec4 v;
layout(location = 0) out vec4 o;
layout(push_constant) uniform P { float lod; float grad; } p;

void main()
{
#if SHAPE == 6
	vec4 i = interpolateAtSample(v, gl_SampleID);
#else
	vec4 i = v;
#endif
#if SHAPE == 7
	float d = i.z;
#else
	float d = i.w;
#endif
#ifdef REFERENCE
	vec2 uv = i.xy * (1.0 / d);
#else
	vec2 uv = i.xy / d;
#endif
#if SHAPE == 1
	o = textureLod(t, uv, p.lod);
#elif SHAPE == 2
	o = texture(t, uv, p.lod);
#elif SHAPE == 3
	o = textureGrad(t, uv, vec2(p.grad, 0), vec2(0, p.grad));
#elif SHAPE == 4
	o = texture(a, vec3(uv, 1));
#elif SHAPE == 5
	o = textureGather(t, uv);
#else
	o = texture(t, uv);
#endif
}
