#version 450
layout(constant_id = 0) const uint id = 0;
layout(location = 0) out vec4 v;
void main()
{
	vec2 p = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
	gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
	// Not a constant output: Mesa would build it into the fragment shader, one per pipeline
	v = vec4(p, 0.5, float(id) * min(float(gl_VertexIndex) + 1.0, 1.0));
}
