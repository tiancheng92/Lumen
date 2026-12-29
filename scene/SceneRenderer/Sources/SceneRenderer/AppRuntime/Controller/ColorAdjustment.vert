#version 450
layout(location=0) in vec3 a_Position;
layout(location=1) in vec2 a_TexCoord;
layout(location=0) out vec2 uv;
void main() {
    // The effect mesh already maps its top edge to the top texture row.
    gl_Position = vec4(a_Position.xy, 0, 1);
    uv = a_TexCoord;
}
