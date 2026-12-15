#version 450

#ifdef UINT
layout(location = 3) in uvec4 attributeValue;
#else
layout(location = 3) in vec4 attributeValue;
#endif
layout(location = 0) out vec4 colour;

void main()
{
    // Cover the target with one triangle. Only the colour depends on the vertex fetch.
    vec2 corner = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    gl_Position = vec4(corner * 2.0 - 1.0, 0.0, 1.0);

#ifdef BONES
    const float weights[5] = float[5](0.0, 0.25, 0.5, 0.75, 1.0);
    ivec4 index = clamp(ivec4(roundEven(attributeValue)), 0, 4);
    colour = vec4(weights[index.x], weights[index.y], weights[index.z], weights[index.w]);
#elif defined(UNORM)
    colour = attributeValue * 255.0 / 4.0;
#elif defined(SSCALED)
    colour = attributeValue * vec4(-1, 1, -1, 1) / 4.0;
#else
    colour = vec4(attributeValue) / 4.0;
#endif
}
