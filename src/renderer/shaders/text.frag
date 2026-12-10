#version 450

layout(location = 0) in vec2 vUv;
layout(location = 1) in vec4 vColor;
layout(location = 2) flat in uint vKind;

layout(location = 0) out vec4 outColor;

// Text glyph coverage (R8, linear) and colour glyphs (RGBA, straight alpha;
// sRGB-decoded by the sampler on sRGB swapchains).
layout(binding = 0) uniform sampler2D uAtlas;
layout(binding = 1) uniform sampler2D uColor;

// Output is premultiplied; blending is ONE, ONE_MINUS_SRC_ALPHA.
void main() {
    if (vKind == 0u) {
        outColor = vec4(vColor.rgb, 1.0);
    } else if (vKind == 1u) {
        float a = texture(uAtlas, vUv).r;
        outColor = vec4(vColor.rgb * a, a);
    } else {
        // Colour glyphs ignore the cell colour (never tinted) and are
        // premultiplied after decoding, so edges are not darkened.
        vec4 c = texture(uColor, vUv);
        outColor = vec4(c.rgb * c.a, c.a);
    }
}
