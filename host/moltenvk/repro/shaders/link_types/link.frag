#version 450
// CONSUMER: how locations 1 and 2 are read. Whatever the type, it must see the bits the vertex
// shader wrote there, or zeros when it wrote nothing (PRODUCER == 2).
layout(location = 0) in vec2 before;
#if CONSUMER == 0
layout(location = 1) in vec4 data;
#elif CONSUMER == 1
layout(location = 1) flat in uint data;
#elif CONSUMER == 2
layout(location = 1) flat in uvec4 data;
#elif CONSUMER == 3
layout(location = 1) flat in ivec2 data;
#elif CONSUMER == 4
layout(location = 1) centroid in float data;
#elif CONSUMER == 5
layout(location = 1) noperspective in vec3 data;
#elif CONSUMER == 6
layout(location = 1) flat in uvec2 data[2];
#else
layout(location = 1) in vec2 data[2];
#endif
layout(location = 3) in vec4 after;
layout(location = 0) out vec4 color;

#if PRODUCER == 2
const vec4 W1 = vec4(0);
const vec4 W2 = vec4(0);
#else
const vec4 W1 = vec4(0.125, 0.25, 0.5, 0.75);
const vec4 W2 = vec4(1, 2, 3, 4);
#endif

// Also read through a function, as translated shaders do.
bool matches()
{
#if CONSUMER == 0
    return data == W1;
#elif CONSUMER == 1
    return data == floatBitsToUint(W1.x);
#elif CONSUMER == 2
    return data == floatBitsToUint(W1);
#elif CONSUMER == 3
    return data == floatBitsToInt(W1.xy);
#elif CONSUMER == 4
    return data == W1.x;
#elif CONSUMER == 5
    return data == W1.xyz;
#elif CONSUMER == 6
    return data[0] == floatBitsToUint(W1.xy) && data[1] == floatBitsToUint(W2.xy);
#else
    return data[0] == W1.xy && data[1] == W2.xy;
#endif
}

void main()
{
    bool good = matches() && before == vec2(7, 11) && after == vec4(2, 3, 5, 13);
    color = good ? vec4(0.25, 0.5, 0.75, 1.0) : vec4(1.0, 0.0, 0.0, 1.0);
}
