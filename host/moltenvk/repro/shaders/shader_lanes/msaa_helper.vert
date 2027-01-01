#version 450
// Small triangles: most of their fragments come with helper invocations
layout(location = 0) flat out uint id;
void main()
{
	const uint cell = gl_InstanceIndex;
	const vec2 corner = vec2(gl_VertexIndex == 1, gl_VertexIndex == 2) * vec2(1.7, 1.3);
	gl_Position = vec4((vec2(cell % 48, cell / 48) + corner) / 24.0 - 1.0, 0.0, 1.0);
	id = cell;
}
