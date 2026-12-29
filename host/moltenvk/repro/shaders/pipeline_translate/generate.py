"""Large shaders, about as long to translate as Counter-Strike 2's (pipeline_translate.c, pipeline_async.c).

comp writes 42 and the seed to a buffer, write (a fragment shader) the arguments of an indirect draw."""
import sys

stage = sys.argv[1]
out = ['#version 450', 'layout(constant_id = 0) const float seed = 1.0;',
       'layout(push_constant) uniform P { float zero; } pc;']
if stage == 'vert':
    out += ['void main()', '{', '\tvec2 p = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);',
            '\tvec4 c = vec4(p, seed, 1.0);']
    result = ['\tgl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0) + c * pc.zero;']
elif stage in ('comp', 'write'):
    if stage == 'comp':
        out += ['layout(local_size_x = 1) in;']
    else:
        out += ['layout(location = 0) out vec4 color;']
    out += ['layout(set = 0, binding = 0) buffer B { uint v[]; } b;', 'void main()', '{',
            '\tvec4 c = vec4(float(b.v[7]), float(b.v[6]), seed, 1.0);']
    zero = 'uint(abs(c.x) * pc.zero)'
    if stage == 'comp':
        result = [f'\tb.v[0] = 42u + {zero};', '\tb.v[1] = uint(seed);']
    else:
        result = [f'\tb.v[0] = 3u + {zero};', '\tb.v[1] = 1u;', '\tb.v[2] = 0u;', '\tb.v[3] = 0u;', '\tcolor = vec4(1.0);']
else:
    out += ['layout(set = 0, binding = 0) uniform sampler2D tex[4];', 'layout(location = 0) out vec4 color;',
            'void main()', '{', '\tvec4 c = vec4(gl_FragCoord.xy, seed, 1.0);']
    result = ['\tcolor = texture(tex[0], vec2(0.5)) + c * pc.zero;']
for i in range(700):
    out.append(f'\tif (c.x * {i + 1}.0 > c.y + {i}.5) c = c.yzxw * {1 + i / 4096:.6f} + vec4(c.w, {i}.0, c.z, 0.0);')
    out.append(f'\telse c.{"xyz"[i % 3]} = fract(c.w + {i}.25) / (abs(c.y) + {i + 1}.0);')
    if stage == 'frag' and i % 10 == 0:
        out.append(f'\tc += texture(tex[{i // 10 % 4}], c.xy);')
print('\n'.join(out + result + ['}']))
