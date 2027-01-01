#version 450
// PRODUCER: what is written at locations 1 and 2. 0 = vec4, 1 = uvec4 (the same bits), 2 = nothing.
layout(location = 0) out vec2 before;
#if PRODUCER == 0
layout(location = 1) out vec4 data;
layout(location = 2) out vec4 data2;
#elif PRODUCER == 1
layout(location = 1) flat out uvec4 data;
layout(location = 2) flat out uvec4 data2;
#endif
layout(location = 3) out vec4 after;

void main()
{
    vec2 positions[3] = vec2[3](vec2(-1, -1), vec2(3, -1), vec2(-1, 3));
    gl_Position = vec4(positions[gl_VertexIndex], 0.5, 1.0);
    before = vec2(7, 11);
    after = vec4(2, 3, 5, 13);
#if PRODUCER == 0
    data = vec4(0.125, 0.25, 0.5, 0.75);
    data2 = vec4(1, 2, 3, 4);
#elif PRODUCER == 1
    data = floatBitsToUint(vec4(0.125, 0.25, 0.5, 0.75));
    data2 = floatBitsToUint(vec4(1, 2, 3, 4));
#endif
}
