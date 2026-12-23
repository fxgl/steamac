#version 460
// Records which frame's command each indexed indirect count draw ran: cull.comp puts the frame tag and
// the draw index into firstInstance. Commands past the count carry poison; direct filler draws use
// firstInstance 0x7f000000.
layout(std430, set = 0, binding = 0) buffer Seen { uint seen[]; };
layout(std430, set = 0, binding = 1) buffer Stats { uint poison, wrong_draw_id; } st;

layout(push_constant) uniform PC { uint ring, pass, batches, cmd_base, count_base, slot_base; } pc;

void main()
{
	uint inst = uint(gl_InstanceIndex);
	if (inst >= 0x7ff00000u)
		atomicAdd(st.poison, 1u);
	else if (inst < 0x7f000000u) {
		if ((inst & 31u) != uint(gl_DrawID))
			atomicAdd(st.wrong_draw_id, 1u);
		seen[pc.slot_base + uint(gl_DrawID)] = inst >> 5;
	}
	vec2 p = vec2(float(gl_VertexIndex & 1), float(gl_VertexIndex >> 1)) * 0.5 - 0.25;
	gl_Position = vec4(p, 0.0, 1.0);
}
