"""Large vertex and fragment shaders, about as long to translate as Counter-Strike 2's (pipeline_translate.c)."""
import sys

stage = sys.argv[1]
out = ['#version 450', 'layout(constant_id = 0) const float seed = 1.0;',
       'layout(push_constant) uniform P { float zero; } pc;']
if stage == 'vert':
    out += ['void main()', '{', '\tvec2 p = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);',
            '\tvec4 c = vec4(p, seed, 1.0);']
    result = ['\tgl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0) + c * pc.zero;']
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
