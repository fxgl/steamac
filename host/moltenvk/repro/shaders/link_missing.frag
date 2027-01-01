#version 450
// A missing location reads zeros (SPIRV-Cross 0076); a missing clip distance still fails to link.
layout(location = 3) in vec4 missingVarying;
in float gl_ClipDistance[1];
layout(location = 0) out vec4 color;
// Expand to a small shader with a meaningful middle, outside the old 80/40 excerpt.
// No optimizer is requested by run.sh; each assignment remains a distinct MSL line.
#define STEP color = sin(color) + missingVarying;
#define STEP10 STEP STEP STEP STEP STEP STEP STEP STEP STEP STEP
#define STEP80 STEP10 STEP10 STEP10 STEP10 STEP10 STEP10 STEP10 STEP10
void main()
{
    color = missingVarying + vec4(gl_ClipDistance[0]);
    STEP80
    float fullSourceMiddle = color.x;
    color += vec4(fullSourceMiddle);
    STEP80
}
