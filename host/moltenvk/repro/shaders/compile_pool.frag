#version 450
// compile_pool.c: the same indirect-capable SSBO bound to both kinds of draw.
layout(constant_id = 0) const uint SEED = 0;
layout(std430, set = 0, binding = 0) buffer Args { uint v[]; };
layout(location = 0) out vec4 color;
void main()
{
#ifdef WRITE_ARGS
	atomicCompSwap(v[1], 1u, 2u);
#endif
	color = unpackUnorm4x8((v[0] ^ SEED) | 0xff000000u);
}
