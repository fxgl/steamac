#version 450
layout(constant_id=0) const uint seed=0;
layout(location=0) out vec4 o;
void main(){vec2 v=gl_FragCoord.xy*.001;for(uint i=0u;i<400u+seed%16u;i++)v=sin(v*1.7+float(seed%977u))+cos(v.yx);o=vec4(v,float(seed&255u)/255.,1);}
