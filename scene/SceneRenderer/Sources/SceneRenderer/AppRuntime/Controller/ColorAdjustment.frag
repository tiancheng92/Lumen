#version 450
layout(location=0) in vec2 uv;
layout(location=0) out vec4 result;
layout(set=0,binding=1) uniform sampler2D g_Texture0;
layout(set=0,binding=0,std140) uniform ColorSettings { vec4 g_MirageColor; };
vec3 limitColor(vec3 c) { return g_MirageColor.w>0.5 ? max(c,vec3(0)) : clamp(c,0,1); }
void main() {
    vec4 source=texture(g_Texture0,uv);
    vec3 c=source.a>0.0 ? source.rgb/source.a : vec3(0);
    float gray=dot(c,vec3(0.213,0.715,0.072));
    c=limitColor(mix(vec3(gray),c,g_MirageColor.z));
    c=limitColor((c-0.5)*g_MirageColor.y+0.5);
    c=limitColor(c*g_MirageColor.x);
    result=vec4(c*source.a,source.a);
}
