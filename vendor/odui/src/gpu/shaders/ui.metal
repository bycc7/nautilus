// §4.4 macOS uber shader: line-by-line port of ui.hlsl (one pass, one draw per
// batch). Compiled offline by tools/build_shaders.sh to ui.metallib, which
// src/gpu/metal/device.odin #loads; shader compilation never happens at
// runtime (§7). Entry points keep the HLSL names so the pipeline builder and
// the conformance probe do not care which backend compiled them.
//
// The instance stream is the 128-byte UI_Primitive byte-for-byte, read as eight
// uint4 rows. Halves are decoded with as_type<half> so the CPU never expands
// f16 into f32 (that would double the upload).
//
// §4.3 note: the gamma constants here are the frozen 1.45/0.74 from the spec.
// The Windows HLSL drifted to 2.4/0.55 in ee0d237; Windows is frozen as-is
// (D14), macOS follows §4.3 and freezes its own golden set.

#include <metal_stdlib>
using namespace metal;

struct Frame_Uniforms
{
    float2 viewport_px;        // physical client size
    uint   extended_gamut;     // 1 = Display-P3 layer, 0 = sRGB layer/readback
    uint   backdrop_available; // 1 = slot 8 holds the previous presented frame
};

// §3.2 exact clip: one 272-byte region per primitive, parallel to the
// instance stream and indexed by the flat (baseInstance-inclusive) instance id.
// count == 0 keeps the legacy clip_rect test byte-for-byte. The header is four
// uints (count + pad) so it matches Clip_Poly's 16-byte header exactly; a
// float3 pad would be 16-byte aligned and shift planes to offset 32.
constant uint MAX_CLIP_PLANES = 16u;

struct Clip_Poly
{
    uint   count;
    uint   _pad0;
    uint   _pad1;
    uint   _pad2;
    float4 planes[MAX_CLIP_PLANES]; // keep when dot(planes[i].xy, pixel) + planes[i].z >= 0
};
static_assert(sizeof(Clip_Poly) == 272, "Clip_Poly must mirror core.Clip_Poly");
static_assert(alignof(Clip_Poly) == 16, "Clip_Poly must be 16-byte aligned");
static_assert(__builtin_offsetof(Clip_Poly, planes) == 16, "Clip_Poly planes must start after the 16-byte header");

struct VSOut
{
    float4 pos      [[position]];
    float2 local;          // pixel coords within the rect
    float2 extent;         // rect size in physical px
    float2 uv;
    float4 color;
    float4 border_c;
    float4 clip;           // clip rect (min, max)
    float4 radii;
    float4 misc;           // border_width, shadow_sigma, kind, slot
    uint   flags [[flat]]; // u16 flags (glyph slice bits 0..3, invert bit 5)
    uint   clip_index [[flat]]; // absolute instance id for the clip buffer
    uint   extended_gamut [[flat]]; // 1 = convert the fragment to linear P3
    float2 params;         // param0, param1
    float4 tone [[flat]]; // Backdrop_Blur tone (low,high,curve,sat); zero = legacy
    float2 viewport_px [[flat]]; // physical drawable size (backdrop texel size)
    uint   backdrop_available [[flat]]; // slot 8 has a previous frame
};

static inline float as_f32(uint u) { return as_type<float>(u); }

// row4/row5 hold two f16x4 colors each: low half-word of each uint is the
// earlier component.
static inline float4 unpack_color(uint4 r, bool second)
{
    uint2 a = second ? r.zw : r.xy;
    return float4(float(as_type<half>(ushort(a.x & 0xFFFF))),
                  float(as_type<half>(ushort(a.x >> 16))),
                  float(as_type<half>(ushort(a.y & 0xFFFF))),
                  float(as_type<half>(ushort(a.y >> 16))));
}

vertex VSOut quad_vs(uint vid [[vertex_id]],
                     uint iid [[instance_id]],   // includes baseInstance
                     const device uint4* rows [[buffer(0)]],
                     constant Frame_Uniforms& frame [[buffer(1)]],
                     const device float4* xforms [[buffer(2)]])
{
    // unit-quad corner for this vertex id; the same six corners as HLSL QUAD.
    float2 unit;
    unit.x = (vid == 1 || vid == 3 || vid == 4) ? 1.0 : 0.0;
    unit.y = (vid == 2 || vid == 4 || vid == 5) ? 1.0 : 0.0;

    uint base = iid * 8;
    uint4 r0 = rows[base + 0];
    uint4 r1 = rows[base + 1];
    uint4 r2 = rows[base + 2];
    uint4 r3 = rows[base + 3];
    uint4 r4 = rows[base + 4];
    uint4 r5 = rows[base + 5];
    uint4 r6 = rows[base + 6];
    uint4 r7 = rows[base + 7];

    float4 rect = float4(as_f32(r0.x), as_f32(r0.y), as_f32(r0.z), as_f32(r0.w));
    float2 extent = rect.zw - rect.xy;
    uint kind_v = r7.x & 0xFFFFu;
    float expand = (kind_v == 0u || kind_v == 6u || kind_v == 7u) ? 1.0 : 0.0;
    float4 draw_rect = float4(rect.xy - expand, rect.zw + expand);
    float2 pos_px = mix(draw_rect.xy, draw_rect.zw, unit);

    // §4.4 (transforms): one column-major 4x4 per instance. Identity (what an
    // untouched box uploads) makes the following math exactly the old path.
    float4 x0 = xforms[iid * 4 + 0];
    float4 x1 = xforms[iid * 4 + 1];
    float4 x2 = xforms[iid * 4 + 2];
    float4 x3 = xforms[iid * 4 + 3];
    float4x4 xf = float4x4(x0, x1, x2, x3);
    float4 wp = xf * float4(pos_px, 0.0, 1.0);
    float w = wp.w;
    float2 screen_px = wp.xy / w;

    // Pixels -> clip space, Y flipped (client space is top-down, NDC is not).
    // Output is (ndc*w, 0, w): hardware divides by w, preserving perspective-
    // correct interpolation of local/uv on the (possibly 3D) quad.
    float2 ndc = float2(screen_px.x / frame.viewport_px.x * 2.0 - 1.0,
                        1.0 - screen_px.y / frame.viewport_px.y * 2.0);

    VSOut o;
    o.pos    = float4(ndc * w, 0.0, w);
    // local/extent/uv stay in the box's untransformed space: SDFs, lines and
    // glyph samples are authored there and the rasterizer interpolates them
    // perspective-correctly across the transformed quad.
    o.local  = pos_px - rect.xy;
    o.extent = extent;

    float2 rect_t = (extent.x > 1e-5 && extent.y > 1e-5) ? ((pos_px - rect.xy) / extent) : unit;
    float4 uv = float4(as_f32(r2.x), as_f32(r2.y), as_f32(r2.z), as_f32(r2.w));
    o.uv = mix(uv.xy, uv.zw, rect_t);
    o.tone = uv;

    // §4.1: four corner colors, hardware-interpolated. Premultiplied linear,
    // except Glyph_R8 which stores straight linear (handled in the PS), and
    // Solid_Or_Gradient ramps with param0 == 1, which carry premultiplied
    // sRGB-encoded colours: the mix happens in encoded space (§4.5.3) and the
    // fragment stage skips its exit encode for them.
    float4 c_tl = unpack_color(r4, false);
    float4 c_tr = unpack_color(r4, true);
    float4 c_br = unpack_color(r5, false);
    float4 c_bl = unpack_color(r5, true);
    float4 top    = mix(c_tl, c_tr, rect_t.x);
    float4 bottom = mix(c_bl, c_br, rect_t.x);
    o.color = mix(top, bottom, rect_t.y);

    o.border_c = unpack_color(r6, false);

    o.clip = float4(as_f32(r1.x), as_f32(r1.y), as_f32(r1.z), as_f32(r1.w));
    o.radii = float4(as_f32(r3.x), as_f32(r3.y), as_f32(r3.z), as_f32(r3.w));

    // row6.zw = border_width, shadow_sigma ; row7.x = kind|slot|flags|pad
    o.misc = float4(as_f32(r6.z), as_f32(r6.w),
                    (float)(r7.x & 0xFFFF),          // kind
                    (float)((r7.x >> 16) & 0xFFFF)); // texture_slot
    // 128-byte layout: row7 = {kind|slot|flags|pad, param0, param1, _}.
    o.params = float2(as_f32(r7.z), as_f32(r7.w));
    o.flags = r7.y & 0xFFFF; // bytes 116..118: flags (slice bits 0..3)
    // instance_id already includes baseInstance, matching the clip buffer's
    // baseInstance-offset-0 upload for this segment.
    o.clip_index = iid;
    o.extended_gamut = frame.extended_gamut;
    o.viewport_px = frame.viewport_px;
    o.backdrop_available = frame.backdrop_available;
    return o;
}

// Signed distance to a rounded rect centred at the origin. radii = (tl,tr,br,bl).
static inline float2 shadow_erf2(float2 x) {
    float2 s = sign(x);
    float2 a = abs(x);
    x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    x *= x;
    return s - s / (x * x);
}

static inline float shadow_gaussian(float x, float sigma) {
    return exp(-(x * x) / (2.0 * sigma * sigma)) / (2.50662827463 * sigma);
}

static inline float shadow_box_x(float x, float y, float sigma, float corner, float2 h) {
    float delta = min(h.y - corner - abs(y), 0.0);
    float curved = h.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    float2 integral = 0.5 + 0.5 * shadow_erf2((x + float2(-curved, curved)) * (0.70710678118 / sigma));
    return integral.y - integral.x;
}

static inline float shadow_box(float2 p, float2 half_size, float sigma, float corner) {
    float c = min(corner, min(half_size.x, half_size.y));
    float low = p.y - half_size.y;
    float high = p.y + half_size.y;
    float start = clamp(-3.0 * sigma, low, high);
    float end_y = clamp(3.0 * sigma, low, high);
    float step = (end_y - start) * 0.25;
    float y = start + step * 0.5;
    float v = 0.0;
    for (int k = 0; k < 4; k++) {
        v += shadow_box_x(p.x, p.y - y, sigma, c, half_size) * shadow_gaussian(y, sigma) * step;
        y += step;
    }
    return clamp(v, 0.0, 1.0);
}

static inline float rounded_rect_sdf(float2 p, float2 half_size, float4 radii)
{
    float r = (p.x < 0)
        ? ((p.y < 0) ? radii.x : radii.w)
        : ((p.y < 0) ? radii.y : radii.z);
    r = min(r, min(half_size.x, half_size.y));
    float2 q = abs(p) - half_size + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static inline float srgb_to_linear(float c)
{
    return (c <= 0.04045) ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}

// linear_to_srgb is srgb_to_linear's exact inverse (knee at 0.0031308).
// §4.5.2 composite switch: quad_fs applies it once at exit so the plain UNORM
// drawable receives sRGB-encoded values and the hardware blends in sRGB
// space — skia's compositing space. All math above stays linear.
static inline float linear_to_srgb(float c)
{
    return (c <= 0.0031308) ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}

static inline float srgb_to_linear_ch(float c)
{
    return (c <= 0.04045f) ? c / 12.92f : pow(max((c + 0.055f) / 1.055f, 0.0f), 2.4f);
}

static inline float3 linear_to_srgb3(float3 c)
{
    c = clamp(c, 0.0f, 1.0f);
    return float3(linear_to_srgb(c.r), linear_to_srgb(c.g), linear_to_srgb(c.b));
}

static inline float3 srgb_to_linear3(float3 c)
{
    c = clamp(c, 0.0f, 1.0f);
    return float3(srgb_to_linear_ch(c.r), srgb_to_linear_ch(c.g), srgb_to_linear_ch(c.b));
}

static inline float glass_lens(float t, float bezel)
{
    if (bezel <= 0.0f || t >= bezel) return 0.0f;
    float u = 1.0f - max(t, 0.0f) / bezel;
    float v = 1.0f - u * u * u * u;
    float a = sqrt(v * sqrt(v));
    float b = u * u * u;
    float n = sqrt(a * a + b * b);
    float s = b / n;
    float c = a / n;
    float st = s / 1.5f;
    float ct = sqrt(max(1.0f - st * st, 0.0f));
    return (s * ct - c * st) / (c * ct + s * st) / 1.1180340f;
}

static inline float2 glass_normal(float2 local, float2 extent, float4 radii)
{
    float2 h = extent * 0.5f;
    float2 q = local - h;
    float r = q.x < 0.0f ? (q.y < 0.0f ? radii.x : radii.w) : (q.y < 0.0f ? radii.y : radii.z);
    r = min(r * 1.5f, min(h.x, h.y));
    float2 a = abs(q) - (h - r);
    float2 sq = float2(q.x >= 0.0f ? 1.0f : -1.0f, q.y >= 0.0f ? 1.0f : -1.0f);
    if (a.x > 0.0f || a.y > 0.0f)
    {
        float2 m = max(a, 0.0f);
        float len = sqrt(m.x * m.x + m.y * m.y);
        return len > 1e-5f ? (sq * m / len) : float2(0.0f, 1.0f);
    }
    return a.x > a.y ? float2(sq.x, 0.0f) : float2(0.0f, sq.y);
}

static inline float glass_smin(float a, float b, float k)
{
    if (k <= 0.0f) return min(a, b);
    float h = clamp(0.5f + 0.5f * (b - a) / k, 0.0f, 1.0f);
    return mix(b, a, h) - k * h * (1.0f - h);
}

static inline float glass_group_sdf(float2 p, float pane_w, float gap, float merge, int count, float pane_h, float rad)
{
    float d = 1.0e9f;
    float2 h = float2(pane_w * 0.5f, pane_h * 0.5f);
    float r = min(rad, min(h.x, h.y));
    for (int i = 0; i < 8; ++i)
    {
        if (i < count)
        {
            float2 c = float2((float)i * (pane_w + gap) + h.x, h.y);
            float2 q = abs(p - c) - (h - float2(r, r));
            float sd = length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r;
            d = glass_smin(d, sd, merge);
        }
    }
    return d;
}

static inline float2 glass_group_normal(float2 p, float pane_w, float gap, float merge, int count, float pane_h, float rad)
{
    float2 n = float2(
        glass_group_sdf(p + float2(1.0f, 0.0f), pane_w, gap, merge, count, pane_h, rad) -
        glass_group_sdf(p - float2(1.0f, 0.0f), pane_w, gap, merge, count, pane_h, rad),
        glass_group_sdf(p + float2(0.0f, 1.0f), pane_w, gap, merge, count, pane_h, rad) -
        glass_group_sdf(p - float2(0.0f, 1.0f), pane_w, gap, merge, count, pane_h, rad));
    float l = length(n);
    return l > 1e-5f ? (n / l) : float2(0.0f, 1.0f);
}

static inline float4 premul_linear_to_premul_srgb(float4 c, uint extended_gamut)
{
    float a = clamp(c.a, 0.0, 1.0);
    if (a <= 1e-6) return float4(0.0, 0.0, 0.0, 0.0);
    float3 straight = clamp(c.rgb / a, 0.0, 1.0);
    if (extended_gamut != 0u)
    {
        const float3x3 srgb_to_p3 = float3x3(
            float3(0.822461968714, 0.033194481545, 0.017082631161),
            float3(0.177538031286, 0.966805518455, 0.072397439537),
            float3(0.0, 0.0, 0.910519929302));
        straight = clamp(srgb_to_p3 * straight, 0.0, 1.0);
    }
    float3 enc = float3(linear_to_srgb(straight.r),
                        linear_to_srgb(straight.g),
                        linear_to_srgb(straight.b));
    return float4(enc * a, a);
}

static inline float4 premul_srgb_to_target(float4 c, uint extended_gamut)
{
    float a = clamp(c.a, 0.0, 1.0);
    if (a <= 1e-6) return float4(0.0, 0.0, 0.0, 0.0);
    if (extended_gamut == 0u) return float4(clamp(c.rgb, 0.0, 1.0), a);
    float3 straight = clamp(c.rgb / a, 0.0, 1.0);
    float3 lin = float3(srgb_to_linear(straight.r),
                        srgb_to_linear(straight.g),
                        srgb_to_linear(straight.b));
    const float3x3 srgb_to_p3 = float3x3(
        float3(0.822461968714, 0.033194481545, 0.017082631161),
        float3(0.177538031286, 0.966805518455, 0.072397439537),
        float3(0.0, 0.0, 0.910519929302));
    float3 p3 = clamp(srgb_to_p3 * lin, 0.0, 1.0);
    float3 enc = float3(linear_to_srgb(p3.r),
                        linear_to_srgb(p3.g),
                        linear_to_srgb(p3.b));
    return float4(enc * a, a);
}

// Inverse of the sRGB->Display-P3 primary matrix used at shader exit. The
// backdrop copy is already display-encoded: an _sRGB-format texture decodes
// the sRGB transfer to linear, but under a P3 layer those linear values are
// P3 primaries. Convert them back to the canonical linear sRGB working space
// before mixing, then the normal exit conversion re-applies P3 exactly once.
static inline float3 p3_to_srgb_linear3(float3 c)
{
    return float3(
        1.224940256849 * c.x - 0.224940256849 * c.y,
        -0.042057327946 * c.x + 1.042057327946 * c.y,
        -0.019637527054 * c.x - 0.078636072258 * c.y + 1.098273599312 * c.z);
}

fragment float4 quad_fs(VSOut in [[stage_in]],
                        const device Clip_Poly* clips [[buffer(0)]],
                        texture2d_array<float> glyph [[texture(0)]],
                        texture2d_array<float> rgba  [[texture(1)]],
                        texture2d<float> e0 [[texture(2)]],
                        texture2d<float> e1 [[texture(3)]],
                        texture2d<float> e2 [[texture(4)]],
                        texture2d<float> e3 [[texture(5)]],
                        texture2d<float> e4 [[texture(6)]],
                        texture2d<float> e5 [[texture(7)]],
                        // Dedicated Backdrop_Blur slot: the previous presented
                        // frame, copied by gpu_present. Never the live drawable.
                        texture2d<float> backdrop [[texture(8)]],
                        sampler samp [[sampler(0)]])
{
    // §3.2 clip. Identity/untransformed chains keep the legacy axis-aligned rect,
    // which is byte-identical to the pre-exact-clip shader. A transformed or
    // perspective .Clip chain carries exact screen-space half-planes instead:
    // every plane must keep the pixel. (The CPU still intersects the chain;
    // the shader only evaluates the resulting convex region.)
    uint clip_count = clips[in.clip_index].count;
    if (clip_count == 0u)
    {
        if (in.pos.x < in.clip.x || in.pos.x > in.clip.z ||
            in.pos.y < in.clip.y || in.pos.y > in.clip.w)
        {
            discard_fragment();
        }
    }
    else
    {
        uint planes_n = min(clip_count, MAX_CLIP_PLANES);
        for (uint ci = 0; ci < planes_n; ++ci)
        {
            float4 pl = clips[in.clip_index].planes[ci];
            if (pl.x * in.pos.x + pl.y * in.pos.y + pl.z < 0.0)
            {
                discard_fragment();
            }
        }
    }

    uint kind = (uint)round(in.misc.z);
    uint slot = (uint)round(in.misc.w);
    float2 centre = in.extent * 0.5;
    float4 out_color = in.color;

    switch (kind)
    {
    case 0: // Solid_Or_Gradient: smooth AA rounded corners + inner border (§2.5).
    {
        float d = rounded_rect_sdf(in.local - centre, centre, in.radii);
        if (d > 0.5) discard_fragment();
        // NAUTILUS patch (coverage premultiply): this pipeline blends
        // premultiplied (source One / destination OneMinusSourceAlpha), so the
        // edge coverage has to scale rgb as well as alpha. Scaling alpha alone
        // left every anti-aliased pixel as straight fill + dst * (1 - cov):
        // hard, over-bright stair-steps on rounded corners and a 1 px halo of
        // fill + background on the d == 0.5 ring of every box.
        float cov = clamp(0.5 - d, 0.0, 1.0);
        out_color.a *= cov;

        float bw = in.misc.x;
        if (bw > 0.0)
        {
            // Pixel-centre coverage: the background starts at bw inside the
            // edge, so its share of [inside-0.5, inside+0.5] makes a 1 px
            // border solid along the whole rounded outline, corners included.
            // Subtracting two coverages instead lets both ramps overlap on
            // diagonals and the border fades to half strength there.
            float inside = -d;
            float bg_lo = max(inside - 0.5, bw);
            float bg_hi = inside + 0.5;
            float bg_cov = clamp(bg_hi - bg_lo, 0.0, 1.0);
            out_color = mix(out_color, in.border_c, 1.0 - bg_cov);
        }
        out_color.rgb *= cov;
        break;
    }
    case 1: // Shadow: analytical blurred rounded-box drop shadow.
    {
        float pad = max(in.params.x, 0.0);
        float sigma = max(in.misc.y, 0.5);
        float w;
        if (pad > 0.0) {
            float2 half_size = max(centre - float2(pad, pad), float2(0.0, 0.0));
            float corner = max(max(in.radii.x, in.radii.y), max(in.radii.z, in.radii.w));
            w = shadow_box(in.local - centre, half_size, sigma, corner);
        } else {
            float d = rounded_rect_sdf(in.local - centre, centre, in.radii);
            w = exp(-(d * d) / (2.0 * sigma * sigma));
        }
        out_color *= w;
        break;
    }
    case 2: // Glyph_R8: coverage * gamma-corrected alpha (§4.3).
    {
        // §4.1: the atlas slice lives in flags bits 0..3 (texture_slot stays 0
        // for t0); sampling the wrong slice garbles large glyphs.
        float cov = glyph.sample(samp, in.uv, (uint)(in.flags & 0xF)).r;
        // §4.1: color_tl holds STRAIGHT linear color for glyphs.
        float4 fg = in.color;
        float fg_lum = dot(fg.rgb, float3(0.2126, 0.7152, 0.0722));
        float bg_lum = clamp(in.params.x, 0.0, 1.0);
        float contrast = fg_lum - bg_lum;
        // §4.3 frozen constants: bright-on-dark needs exp > 1, dark-on-bright
        // needs exp < 1. 1.45 / 0.74 are the calibrated equivalents.
        float gamma_exp = (contrast >= 0.0)
            ? mix(1.0, 1.45, contrast)
            : mix(1.0, 0.74, -contrast);
        // §19 TextCoverage: native (CoreText) coverage already carries system
        // AA/contrast; flags bit 4 bypasses the stb gamma exponent so both
        // tracks share one shader.
        float alpha = ((in.flags & 0x10u) != 0u)
            ? clamp(cov, 0.0, 1.0) * fg.a
            : pow(clamp(cov, 0.0, 1.0), gamma_exp) * fg.a;
        out_color = float4(fg.rgb * alpha, alpha); // single premultiply at the exit
        break;
    }
    case 3: // Atlas_RGBA: pre-baked color icons, already premultiplied linear.
    {
        out_color *= rgba.sample(samp, in.uv, slot);
        break;
    }
    case 4: // External_RGBA: host texture bound through an sRGB view.
    {
        // §4.1: texture_slot is the t-register (2..7 = t2..t7); slot - 2
        // selects the sampler.
        float4 t;
        switch (slot)
        {
        case 2: t = e0.sample(samp, in.uv); break;
        case 3: t = e1.sample(samp, in.uv); break;
        case 4: t = e2.sample(samp, in.uv); break;
        case 5: t = e3.sample(samp, in.uv); break;
        case 6: t = e4.sample(samp, in.uv); break;
        default: t = e5.sample(samp, in.uv); break;
        }
        out_color = t;
        break;
    }
    case 5: // External_Gray16: window/level, then sRGB decode (§4.1).
    {
        float4 t;
        switch (slot)
        {
        case 2: t = e0.sample(samp, in.uv); break;
        case 3: t = e1.sample(samp, in.uv); break;
        case 4: t = e2.sample(samp, in.uv); break;
        case 5: t = e3.sample(samp, in.uv); break;
        case 6: t = e4.sample(samp, in.uv); break;
        default: t = e5.sample(samp, in.uv); break;
        }

        // param0 = window width, param1 = window centre.
        float lo = in.params.y - in.params.x * 0.5;
        float hi = in.params.y + in.params.x * 0.5;
        float v = clamp((t.r - lo) / max(hi - lo, 1e-6), 0.0, 1.0);
        // §4.1 flags bit 5 = invert_gray: flip before the decode.
        if ((in.flags & 0x20u) != 0u) {
            v = 1.0 - v;
        }

        // §4.1: the mapped value is a display (sRGB-encoded) value. This decode
        // composes with the fragment exit encode — exact inverses — so the
        // stored byte stays the display value itself: window/level keeps
        // mapping display values exactly as before the composite switch.
        float v_lin = srgb_to_linear(v);
        out_color = float4(v_lin, v_lin, v_lin, 1.0);
        break;
    }
    case 6: // Line (§12 M9): capsule radii.xy -> radii.zw (local px), half width params.x.
    {
        float2 pa = in.local - in.radii.xy;
        float2 ba = in.radii.zw - in.radii.xy;
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
        float d = length(pa - ba * h) - in.params.x;
        float cov = clamp(0.5 - d, 0.0, 1.0);
        if (cov <= 0.0) discard_fragment();
        float4 res = premul_linear_to_premul_srgb(out_color, in.extended_gamut) * cov;
        return float4(clamp(res.rgb, 0.0, 1.0), res.a);
    }
    case 7: // Ring (§12 M9): centre radii.xy, radius radii.z, half width radii.w;
            // params.xy = start/end angle (rad, y-down clockwise); equal = full ring.
    {
        float2 pc = in.local - in.radii.xy;
        float d = abs(length(pc) - in.radii.z) - in.radii.w;
        float cov = clamp(0.5 - d, 0.0, 1.0);
        if (cov <= 0.0) discard_fragment();
        float span = fmod(in.params.y - in.params.x + 25.1327412287, 6.28318530718);
        if (span > 0.0001)
        {
            float a = atan2(pc.y, pc.x);
            float s = fmod(in.params.x + 25.1327412287, 6.28318530718);
            float rel = fmod(a - s + 25.1327412287, 6.28318530718);
            float feather = max(in.radii.z * 0.5, 1.0);
            cov *= clamp((span - rel) * feather, 0.0, 1.0) * clamp(rel * feather, 0.0, 1.0);
        }
        float4 res = premul_linear_to_premul_srgb(out_color, in.extended_gamut) * cov;
        return float4(clamp(res.rgb, 0.0, 1.0), res.a);
    }
    case 8: // Backdrop_Blur: previous presented frame, blurred, under the tint.
    {
        bool is_group = (in.flags & 2u) != 0u;
        bool is_lens  = (in.flags & 1u) != 0u;
        bool is_mask  = (in.flags & 4u) != 0u;
        bool is_hard  = (in.flags & 8u) != 0u;

        float pane_w = in.border_c.x;
        float pane_gap = in.border_c.y;
        float pane_merge = in.border_c.z;
        int pane_count = (int)(in.border_c.w + 0.5f);

        float d = is_group
            ? glass_group_sdf(in.local, pane_w, pane_gap, pane_merge, pane_count, in.extent.y, in.radii.x)
            : rounded_rect_sdf(in.local - centre, centre, in.radii);
        if (d > 0.5f) discard_fragment();
        float cov = clamp(0.5f - d, 0.0f, 1.0f);

        // No previous-frame copy yet (first frame, resize, offscreen readback):
        // paint the tint exactly like the unsupported-backend fallback.
        if (in.backdrop_available == 0u)
        {
            out_color = in.color;
            out_color *= cov;
            break;
        }

        float t = max(-d, 0.0f);
        float bezel = is_lens ? in.misc.x : 0.0f;
        float rim = is_lens ? in.misc.y : 0.0f;
        float2 n = float2(0.0f, 1.0f);
        if (is_lens && (t < bezel || (rim > 0.0f && t < 3.0f)))
        {
            n = is_group
                ? glass_group_normal(in.local, pane_w, pane_gap, pane_merge, pane_count, in.extent.y, in.radii.x)
                : glass_normal(in.local, in.extent, in.radii);
        }

        float2 sample_px = in.pos.xy;
        if (bezel > 0.0f && t < bezel)
        {
            sample_px -= n * (1.6f * bezel * glass_lens(t, bezel));
        }

        float radius;
        if (is_mask)
        {
            float ty = in.local.y / max(in.extent.y, 1.0f);
            float mask_k = clamp((in.tone.y - ty) / max(in.tone.y - in.tone.x, 1e-4f), 0.0f, 1.0f);
            radius = max(in.params.x * mask_k, 0.0f);
        }
        else
        {
            // Progressive edge: strengthen the blur toward the rect border.
            float edge = min(min(in.local.x, in.extent.x - in.local.x),
                             min(in.local.y, in.extent.y - in.local.y));
            float edge_t = (in.params.x > 0.5f)
                ? clamp(1.0f - edge / in.params.x, 0.0f, 1.0f)
                : 0.0f;
            radius = max(in.params.x * (1.0f + in.params.y * edge_t), 0.0f);
        }

        float2 uv = sample_px / in.viewport_px;
        float2 texel = 1.0f / in.viewport_px;
        float4 bg;
        if (radius < 0.5f)
        {
            bg = backdrop.sample(samp, uv);
        }
        else
        {
            // Hardware-filtered 9-tap Gaussian per axis (five bilinear taps).
            const float offs[5] = {-3.2307692308f, -1.3846153846f, 0.0f,
                                    1.3846153846f,  3.2307692308f};
            const float wts[5]  = { 0.0702702703f,  0.3162162162f, 0.2270270270f,
                                    0.3162162162f,  0.0702702703f};
            float2 step = texel * (radius / 3.2307692308f);
            bg = float4(0.0f);
            for (uint i = 0; i < 5; ++i)
            {
                for (uint j = 0; j < 5; ++j)
                {
                    bg += backdrop.sample(samp, uv + float2(offs[i], offs[j]) * step)
                        * (wts[i] * wts[j]);
                }
            }
        }

        if (in.extended_gamut != 0u)
        {
            bg.rgb = p3_to_srgb_linear3(bg.rgb);
        }
        if (!is_mask && (in.tone.x != 0.0f || in.tone.y != 0.0f))
        {
            float4 tone = in.tone;
            float3 bg_srgb = linear_to_srgb3(bg.rgb);
            float l = 0.2126f * bg_srgb.r + 0.7152f * bg_srgb.g + 0.0722f * bg_srgb.b;
            float tv = tone.x + (tone.y - tone.x) * (1.0f - pow(max(1.0f - l, 0.0f), tone.z));
            float k = (tone.y - tone.x) * tone.w;
            float3 c = clamp(float3(tv) + (bg_srgb - l) * k, float3(0.0f), float3(1.0f));
            if (in.color.a > 1e-5f)
            {
                float3 tint_srgb = linear_to_srgb3(in.color.rgb / in.color.a);
                c += (tint_srgb - c) * clamp(in.color.a, 0.0f, 1.0f);
            }
            if (rim > 0.0f && t < 3.0f)
            {
                float a = rim * exp(-(t * t));
                float l_rim = abs(n.y);
                c += (l_rim - c) * a;
            }
            out_color = float4(srgb_to_linear3(c), 1.0f);
        }
        else if (is_hard)
        {
            float3 bg_srgb = linear_to_srgb3(bg.rgb);
            float l = 0.2126f * bg_srgb.r + 0.7152f * bg_srgb.g + 0.0722f * bg_srgb.b;
            float3 c = clamp(float3(l) + (bg_srgb - l) * 1.25f + 0.03f, float3(0.0f), float3(1.0f));
            if (in.color.a > 1e-5f)
            {
                float3 tint_srgb = linear_to_srgb3(in.color.rgb / in.color.a);
                c += (tint_srgb - c) * clamp(in.color.a, 0.0f, 1.0f);
            }
            out_color = float4(srgb_to_linear3(c), 1.0f);
        }
        else
        {
            bg.a = 1.0f;
            // in.color is premultiplied linear sRGB; tint over the blurred backdrop.
            out_color = in.color + bg * (1.0f - in.color.a);
        }
        out_color *= cov;
        out_color.a = min(out_color.a, 1.0f);
        break;
    }
    default:
        out_color = float4(in.misc.z / 10.0, in.misc.w / 10.0, in.flags / 255.0, 1.0);
        break;
    }

    // §4.5.3 gradient mixing space: param0 == 1 marks a Solid_Or_Gradient ramp
    // whose four corner colours the CPU emitted premultiplied sRGB-ENCODED, so
    // the vertex stage's bilinear mix happened in encoded space — skia's
    // gradient blending. Those pixels are display values already; encoding
    // again would double-encode, so skip the primaries/transfer exit below and
    // write them directly (the border, emitted encoded alongside, was mixed in
    // the same space). Alpha is linear in both spaces. The kind guard keeps
    // param0's other roles — Glyph_R8's bg_luminance, External_Gray16's window
    // width — out of here.
    if (kind == 0 && in.params.x > 0.5)
    {
        out_color.rgb = clamp(out_color.rgb, 0.0, 1.0);
        if (in.extended_gamut != 0u)
        {
            // Re-express the encoded ramp in the presentation space: decode the
            // sRGB transfer, convert sRGB -> P3 primaries, then transfer-encode
            // once (Display P3 uses the same sRGB transfer function).
            float3 lin = float3(srgb_to_linear(out_color.r),
                                srgb_to_linear(out_color.g),
                                srgb_to_linear(out_color.b));
            const float3x3 srgb_to_p3 = float3x3(
                float3(0.822461968714, 0.033194481545, 0.017082631161),
                float3(0.177538031286, 0.966805518455, 0.072397439537),
                float3(0.0, 0.0, 0.910519929302));
            float3 p3 = srgb_to_p3 * lin;
            out_color.rgb = clamp(float3(linear_to_srgb(p3.r),
                                         linear_to_srgb(p3.g),
                                         linear_to_srgb(p3.b)), 0.0, 1.0);
        }
        return out_color;
    }

    // Presentation colorspace. Everything above is linear sRGB (premultiplied
    // where applicable), so convert the final color once, here, into linear
    // Display-P3. This covers solid/gradient/border/shadow/text/texture paths
    // uniformly and never mutates primitive data, so rebuilding or presenting
    // the same scene cannot convert twice. sRGB targets (offscreen readback,
    // goldens) leave the flag 0 and skip only the primaries step; the transfer
    // encode below applies to both.
    if (in.extended_gamut != 0u)
    {
        // Columns of the sRGB->P3 primary matrix (the same coefficients the
        // CPU-side tests exercise).
        const float3x3 srgb_to_p3 = float3x3(
            float3(0.822461968714, 0.033194481545, 0.017082631161),
            float3(0.177538031286, 0.966805518455, 0.072397439537),
            float3(0.0, 0.0, 0.910519929302));
        out_color.rgb = srgb_to_p3 * out_color.rgb;
    }

    // §4.5.2 composite switch: the drawable is a plain UNORM view now, so
    // encode once here — after the primaries conversion, since transfer
    // encoding always lands last — and let the hardware blend the encoded
    // premultiplied values in sRGB space, matching skia. The old _sRGB write
    // clamped to [0,1] before encoding; clamp keeps that. Alpha is never
    // transfer-encoded — sRGB-transfer formats store alpha linearly.
    out_color.rgb = clamp(out_color.rgb, 0.0, 1.0);
    out_color.rgb = float3(linear_to_srgb(out_color.r),
                           linear_to_srgb(out_color.g),
                           linear_to_srgb(out_color.b));
    return out_color;
}
