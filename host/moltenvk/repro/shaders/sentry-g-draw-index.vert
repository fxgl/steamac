#version 450
#extension GL_ARB_shader_draw_parameters : require

layout(location = 1) out vec4 color;
const vec2 positions[6] = vec2[](vec2(-1, -1), vec2(0, -1), vec2(-1, 1),
                                 vec2(0, -1), vec2(1, -1), vec2(0, 1));

int drawOrdinal() { return gl_DrawIDARB; }

void main() {
  gl_Position = vec4(positions[gl_VertexIndex], 0.5, 1.0);
  color = vec4(0.0, 1.0, float(drawOrdinal()) * 0.25, 1.0);
}
