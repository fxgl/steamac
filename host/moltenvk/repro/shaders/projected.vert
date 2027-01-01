#version 450
// projected_samples.c: a full-screen triangle whose texture coordinate needs a perspective divide
layout(location = 0) out vec4 v;

void main()
{
	vec2 p = vec2(gl_VertexIndex == 1 ? 3 : -1, gl_VertexIndex == 2 ? 3 : -1);
	float w = 1.0 + 0.2 * float(gl_VertexIndex);
	gl_Position = vec4(p * w, 0, w);
	float q = 1.5 + 0.7 * p.x - 0.3 * p.y + 2.0;
	v = vec4((p * 0.5 + 0.5) * q, q * 1.25, q);
}
