// §4.1 + §4.3: ODUI uber-shader, one pass, one draw call per batch.
// tools/build_shaders.bat compiles this file offline with fxc to ui_vs.dxbc /
// ui_ps.dxbc, which src/gpu/d3d11/d3d11.odin #loads. When those blobs are
// missing or stale the backend dynamically loads d3dcompiler_47.dll and
// compiles THIS embedded source once at device init — never per frame, and
// without a d3dcompiler import-table dependency.
//
// The instance buffer is the 128-byte UI_Primitive byte-for-byte, read as eight
// uint4 rows. Halves are decoded with f16tof32 so the CPU never has to expand
// f16 into f32 (which would double the upload).

cbuffer Frame : register(b0)
{
    float2 viewport_px;   // physical client size
    float  backdrop_ready; // 1 when t9 holds the previous presented frame
    float  _pad;
};

// §4.4: D3D11's SV_InstanceID always starts at 0 for a DrawInstanced call and
// does NOT include StartInstanceLocation (unlike Metal's [[instance_id]]).
// Each batch uploads its start as clip_base so the fragment stage can index the
// flush-wide clip stream by absolute instance id.
cbuffer Draw : register(b1)
{
    uint  clip_base;      // StartInstanceLocation of the current draw
    uint3 _draw_pad;
};

// §4.3 ClearType: the system's text shaping parameters, read once per frame by
// the CPU from DirectWrite (gamma / enhanced contrast / ClearType level) and
// the Windows Terminal gamma-ratio table (d3d11.odin gamma_ratios).
// params_valid gates both Direct2D coverage paths; zero constants keep the
// legacy behaviour, so a host that never uploads this cbuffer renders exactly
// like the v1.7.6 contract.
cbuffer Text : register(b2)
{
    float4 text_ratios;   // Direct2D alpha correction ratios (gamma table /4)
    float  text_contrast; // grayscale enhanced contrast
    float  text_subpixel_contrast; // ClearType enhanced contrast
    float  text_params_valid;      // 1 once DirectWrite params were uploaded
    float  _text_pad;
};

// §3.2 exact clip: one region per flat instance id, parallel to the instance
// stream. 16-byte header + sixteen 16-byte planes = core's Clip_Poly
// (MAX_CLIP_PLANES = 16, 272 B). The D3D11 backend uploads it in the same ring
// slot as the instance/transform streams and advertises
// gpu_exact_clip_supported only when the runtime shaders and the t8 SRV are
// live; count == 0 falls back to the legacy clip_rect test.
struct ClipPoly
{
    uint4  header;      // x = active plane count (0 = legacy clip_rect)
    float4 planes[16];  // keep when dot(planes[i].xy, pixel) + planes[i].z >= 0
};

struct VSIn
{
    uint4 row0 : TEXCOORD0; // rect                (4 x f32)
    uint4 row1 : TEXCOORD1; // clip_rect           (4 x f32)
    uint4 row2 : TEXCOORD2; // uv_rect             (4 x f32)
    uint4 row3 : TEXCOORD3; // corner_radii        (4 x f32)
    uint4 row4 : TEXCOORD4; // color_tl, color_tr  (8 x f16)
    uint4 row5 : TEXCOORD5; // color_br, color_bl  (8 x f16)
    uint4 row6 : TEXCOORD6; // border_color (4xf16) + border_width, shadow_sigma (f32)
    uint4 row7 : TEXCOORD7; // kind, slot, flags, pad (u16) + param0, param1 (f32)
    // §4.4 (transforms): second per-instance vertex buffer, stream 1. Four f32x4
    // columns of the column-major Mat4 (see Mat4 in core/mat4.odin).
    float4 x0 : TEXCOORD8;
    float4 x1 : TEXCOORD9;
    float4 x2 : TEXCOORD10;
    float4 x3 : TEXCOORD11;
    uint   vid : SV_VertexID;
    uint   iid : SV_InstanceID; // 0-based per draw (excludes StartInstanceLocation)
};

struct VSOut
{
    float4 pos      : SV_Position;
    float2 local    : TEXCOORD0; // pixel coords within the rect
    float2 extent   : TEXCOORD1; // rect size in physical px
    float2 uv       : TEXCOORD2;
    float4 color    : COLOR0;
    float4 border_c : COLOR1;
    float4 clip     : TEXCOORD3; // clip rect (min, max)
    float4 radii    : TEXCOORD4;
    float4 misc     : TEXCOORD5; // border_width, shadow_sigma, kind, slot
    nointerpolation uint   flags    : TEXCOORD6; // u16 flags (glyph slice bits 0..3, invert bit 5)
    float2 params   : TEXCOORD7; // param0, param1
    nointerpolation float4 tone      : TEXCOORD9; // Backdrop_Blur tone (low,high,curve,sat); zero = legacy
    nointerpolation uint clip_index : TEXCOORD8; // absolute instance id
};

static const float2 QUAD[6] = {
    float2(0, 0), float2(1, 0), float2(0, 1),
    float2(1, 0), float2(1, 1), float2(0, 1),
};

float as_f32(uint u) { return asfloat(u); }

// row4/row5 hold two f16x4 colors each: low half-word of each uint is the
// earlier component.
float4 unpack_color(uint4 r, bool second)
{
    uint2 a = second ? r.zw : r.xy;
    return float4(f16tof32(a.x), f16tof32(a.x >> 16),
                  f16tof32(a.y), f16tof32(a.y >> 16));
}

VSOut vs_main(VSIn input)
{
    float2 unit = QUAD[input.vid];

    float4 rect = float4(as_f32(input.row0.x), as_f32(input.row0.y),
                         as_f32(input.row0.z), as_f32(input.row0.w));
    float2 extent = rect.zw - rect.xy;
    uint kind_v = input.row7.x & 0xFFFFu;
    float expand = (kind_v == 0u || kind_v == 6u || kind_v == 7u) ? 1.0 : 0.0;
    float4 draw_rect = float4(rect.xy - expand, rect.zw + expand);
    float2 pos_px = lerp(draw_rect.xy, draw_rect.zw, unit);

    // §4.4 (transforms): column-major Mat4, built as a row-major matrix whose
    // ROWS are our columns, then multiplied as a row vector:
    //   mul(v, X)_j = sum_i v_i * X[i][j] = sum_i v_i * M[j][i] = (M*v)_j
    float4x4 X;
    X[0] = input.x0;
    X[1] = input.x1;
    X[2] = input.x2;
    X[3] = input.x3;
    float4 wp = mul(float4(pos_px, 0.0, 1.0), X);
    float w = wp.w;
    float2 screen_px = wp.xy / w;

    // Pixels -> clip space. Y is flipped: Windows client space is top-down.
    // (ndc*w, 0, w): the rasterizer divides by w and interpolates
    // local/uv perspective-correctly on the possibly 3D quad.
    float2 ndc = float2(screen_px.x / viewport_px.x * 2.0 - 1.0,
                        1.0 - screen_px.y / viewport_px.y * 2.0);

    VSOut o;
    o.pos    = float4(ndc * w, 0.0, w);
    // Untransformed box-local space; SDF/line/glyph math reads it unchanged.
    o.local  = pos_px - rect.xy;
    o.extent = extent;

    float2 rect_t = (extent.x > 1e-5 && extent.y > 1e-5) ? ((pos_px - rect.xy) / extent) : unit;
    float4 uv = float4(as_f32(input.row2.x), as_f32(input.row2.y),
                       as_f32(input.row2.z), as_f32(input.row2.w));
    o.uv = lerp(uv.xy, uv.zw, rect_t);
    o.tone = uv;

    // §4.1: four corner colors, hardware-interpolated. Premultiplied linear,
    // except Glyph_R8 which stores straight linear (handled in the PS), and
    // Solid_Or_Gradient ramps with param0 == 1, which carry premultiplied
    // sRGB-encoded colours: the mix happens in encoded space (§4.5.3) and the
    // fragment stage skips its exit encode for them.
    float4 c_tl = unpack_color(input.row4, false);
    float4 c_tr = unpack_color(input.row4, true);
    float4 c_br = unpack_color(input.row5, false);
    float4 c_bl = unpack_color(input.row5, true);
    float4 top    = lerp(c_tl, c_tr, rect_t.x);
    float4 bottom = lerp(c_bl, c_br, rect_t.x);
    o.color = lerp(top, bottom, rect_t.y);

    o.border_c = unpack_color(input.row6, false);

    o.clip = float4(as_f32(input.row1.x), as_f32(input.row1.y),
                    as_f32(input.row1.z), as_f32(input.row1.w));

    o.radii = float4(as_f32(input.row3.x), as_f32(input.row3.y),
                     as_f32(input.row3.z), as_f32(input.row3.w));

    // row6.zw = border_width, shadow_sigma ; row7.x = kind|slot|flags|pad
    o.misc = float4(as_f32(input.row6.z), as_f32(input.row6.w),
                    (float)(input.row7.x & 0xFFFF),          // kind
                    (float)((input.row7.x >> 16) & 0xFFFF)); // texture_slot
    // 128-byte layout: row7 = {kind|slot|flags|pad, param0, param1, _}.
    o.params = float2(as_f32(input.row7.z), as_f32(input.row7.w));
    // row7.y packs flags in its low u16. Leaving this output uninitialized
    // makes every PS flags test (glyph atlas slice, native-AA bypass,
    // ClearType, invert_gray) read undefined interpolator data (fxc X3578).
    o.flags = input.row7.y & 0xFFFF;
    // Flat, flush-wide instance id for the clip stream: SV_InstanceID is
    // per-draw, so add this batch's StartInstanceLocation from b1.
    o.clip_index = input.iid + clip_base;
    return o;
}

Texture2DArray<float>  glyph_atlas : register(t0);
Texture2DArray<float4> rgba_atlas  : register(t1);
// External textures are declared float4 so External_RGBA keeps its color; a
// Gray16 (R16_UNORM) view reads .r, as the window/level case does.
Texture2D<float4>      ext0        : register(t2);
Texture2D<float4>      ext1        : register(t3);
Texture2D<float4>      ext2        : register(t4);
Texture2D<float4>      ext3        : register(t5);
Texture2D<float4>      ext4        : register(t6);
Texture2D<float4>      ext5        : register(t7);

SamplerState lin_clamp : register(s0);
// §4 Backdrop_Blur: the previous presented frame, copied by gpu_present at the
// same size as the back buffer. Typed as _SRGB on the SRV so the sample returns
// linear values, matching the tint (premultiplied linear) and ui.metal.
Texture2D<float4> backdrop : register(t9);

// §3.2: exact screen-space half-planes, one region per flat instance id.
StructuredBuffer<ClipPoly> clip_polys : register(t8);

// Signed distance to a rounded rect centred at the origin. radii = (tl,tr,br,bl).
float2 shadow_erf2(float2 x)
{
    float2 s = sign(x);
    float2 a = abs(x);
    x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    x *= x;
    return s - s / (x * x);
}

float shadow_gaussian(float x, float sigma)
{
    return exp(-(x * x) / (2.0 * sigma * sigma)) / (2.50662827463 * sigma);
}

float shadow_box_x(float x, float y, float sigma, float corner, float2 h)
{
    float delta = min(h.y - corner - abs(y), 0.0);
    float curved = h.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    float2 integral = 0.5 + 0.5 * shadow_erf2((x + float2(-curved, curved)) * (0.70710678118 / sigma));
    return integral.y - integral.x;
}

// Analytical blurred rounded-box shadow (Evan Wallace): exact along x, 4-tap
// Gaussian quadrature along y. Matches CSS / MyGo drop shadows.
float shadow_box(float2 p, float2 half_size, float sigma, float corner)
{
    float c = min(corner, min(half_size.x, half_size.y));
    float low = p.y - half_size.y;
    float high = p.y + half_size.y;
    float start = clamp(-3.0 * sigma, low, high);
    float end_y = clamp(3.0 * sigma, low, high);
    float step = (end_y - start) * 0.25;
    float y = start + step * 0.5;
    float v = 0.0;
    [unroll] for (int k = 0; k < 4; k++)
    {
        v += shadow_box_x(p.x, p.y - y, sigma, c, half_size) * shadow_gaussian(y, sigma) * step;
        y += step;
    }
    return saturate(v);
}

float rounded_rect_sdf(float2 p, float2 half_size, float4 radii)
{
    float r = (p.x < 0)
        ? ((p.y < 0) ? radii.x : radii.w)
        : ((p.y < 0) ? radii.y : radii.z);
    r = min(r, min(half_size.x, half_size.y));
    float2 q = abs(p) - half_size + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

float srgb_to_linear(float c)
{
    return (c <= 0.04045) ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}

// linear_to_srgb is srgb_to_linear's exact inverse (the piecewise knee lands at
// 0.0031308). §4.5.2 composite switch: ps_main applies it once at exit so the
// plain UNORM target receives sRGB-encoded values and the hardware blends in
// sRGB space — skia's compositing space. All math above stays linear.
float linear_to_srgb(float c)
{
    return (c <= 0.0031308) ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}

float srgb_to_linear_ch(float c)
{
    return (c <= 0.04045) ? c / 12.92 : pow(max((c + 0.055) / 1.055, 0.0), 2.4);
}

float3 linear_to_srgb3(float3 c)
{
    c = saturate(c);
    return float3(linear_to_srgb(c.r), linear_to_srgb(c.g), linear_to_srgb(c.b));
}

float3 srgb_to_linear3(float3 c)
{
    c = saturate(c);
    return float3(srgb_to_linear_ch(c.r), srgb_to_linear_ch(c.g), srgb_to_linear_ch(c.b));
}

// MyGo Liquid Glass: Apple squircle lens refraction (Snell's law, n = 1.5),
// smoothed rounded-rect normal, and smin-merged pane group SDF.
float glass_lens(float t, float bezel)
{
    if (bezel <= 0.0 || t >= bezel) return 0.0;
    float u = 1.0 - max(t, 0.0) / bezel;
    float v = max(1.0 - u * u * u * u, 0.0);
    float a = sqrt(v * sqrt(v));
    float b = u * u * u;
    float n = max(sqrt(a * a + b * b), 1e-6);
    float s = b / n;
    float c = a / n;
    float st = s / 1.5;
    float ct = sqrt(max(1.0 - st * st, 0.0));
    return (s * ct - c * st) / max(c * ct + s * st, 1e-6) / 1.1180340;
}

float2 glass_normal(float2 local, float2 extent, float4 radii)
{
    float2 h = extent * 0.5;
    float2 q = local - h;
    float r = q.x < 0.0 ? (q.y < 0.0 ? radii.x : radii.w) : (q.y < 0.0 ? radii.y : radii.z);
    r = min(r * 1.5, min(h.x, h.y));
    float2 a = abs(q) - (h - r);
    float2 sq = float2(q.x >= 0.0 ? 1.0 : -1.0, q.y >= 0.0 ? 1.0 : -1.0);
    if (a.x > 0.0 || a.y > 0.0)
    {
        float2 m = max(a, 0.0);
        float len = sqrt(m.x * m.x + m.y * m.y);
        return len > 1e-5 ? (sq * m / len) : float2(0.0, 1.0);
    }
    return a.x > a.y ? float2(sq.x, 0.0) : float2(0.0, sq.y);
}

float glass_smin(float a, float b, float k)
{
    if (k <= 0.0) return min(a, b);
    float h = saturate(0.5 + 0.5 * (b - a) / k);
    return lerp(b, a, h) - k * h * (1.0 - h);
}

float glass_group_sdf(float2 p, float pane_w, float gap, float merge, int count, float pane_h, float rad)
{
    float d = 1.0e9;
    float2 h = float2(pane_w * 0.5, pane_h * 0.5);
    float r = min(rad, min(h.x, h.y));
    for (int i = 0; i < 8; ++i)
    {
        if (i < count)
        {
            float2 c = float2((float)i * (pane_w + gap) + h.x, h.y);
            float2 q = abs(p - c) - (h - float2(r, r));
            float sd = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
            d = glass_smin(d, sd, merge);
        }
    }
    return d;
}

float2 glass_group_normal(float2 p, float pane_w, float gap, float merge, int count, float pane_h, float rad)
{
    float2 n = float2(
        glass_group_sdf(p + float2(1.0, 0.0), pane_w, gap, merge, count, pane_h, rad) -
        glass_group_sdf(p - float2(1.0, 0.0), pane_w, gap, merge, count, pane_h, rad),
        glass_group_sdf(p + float2(0.0, 1.0), pane_w, gap, merge, count, pane_h, rad) -
        glass_group_sdf(p - float2(0.0, 1.0), pane_w, gap, merge, count, pane_h, rad));
    float l = length(n);
    return l > 1e-5 ? (n / l) : float2(0.0, 1.0);
}

// §4.3 ClearType: Direct2D's text coverage correction, exactly as mygo's
// scene.TextCoverage / scene.SubpixelCoverage compute it (Windows Terminal's
// math). All constants arrive per frame through the Text cbuffer; the
// all-zero cbuffer a legacy host leaves behind makes every function return
// its input unchanged, so the frozen grayscale path is bit-identical.
float text_g(float3 c) { return saturate(3.0 - 4.0 * dot(c, float3(0.30, 0.59, 0.11))); }

// textCoverage corrects a mask glyph's coverage a of straight color c: it
// enhances the contrast, the more the darker c is, and applies the gamma
// ratios (mygo scene.go:332). Thin glyphs (Courier-class faces) take
// Direct2D's ThinBoost — bit 7 of the glyph flags marks them.
float textCoverage(float a, float3 c, float thin_boost)
{
    float k = text_contrast * text_g(c) + thin_boost;
    a = a * (k + 1.0) / (a * k + 1.0);
    float f = dot(c, float3(0.25, 0.5, 0.25));
    return saturate(a + a * (1.0 - a) * ((text_ratios.x * f + text_ratios.y) * a + (text_ratios.z * f + text_ratios.w)));
}

// subpixelCoverage does the same for each subpixel of a subpixel glyph
// (mygo scene.go:344): per-channel coverage, contrasted per channel by the
// subpixel contrast and the same gamma ratios evaluated at the channel color.
float3 subpixelCoverage(float3 a, float3 c)
{
    float k = text_subpixel_contrast * text_g(c);
    float3 v = a * (k + 1.0) / (a * k + 1.0);
    return saturate(v + v * (1.0 - v) * ((text_ratios.x * c + text_ratios.y) * v + (text_ratios.z * c + text_ratios.w)));
}

// §4.3 ClearType: SV_Target1 carries the straight per-channel weights for the
// dual-source blend (DestBlend = INV_SRC1_COLOR reads its rgb). Only the
// subpixel branch writes it; D3D11 dual-source blending requires exactly two
// outputs when the blend state references o1, so the PS always declares both.
struct PSOut
{
    float4 color  : SV_Target0;
    float4 weight : SV_Target1;
};

float4 premul_linear_to_premul_srgb(float4 c)
{
    float a = saturate(c.a);
    if (a <= 1e-6) return float4(0.0, 0.0, 0.0, 0.0);
    float3 s = saturate(c.rgb / a);
    float3 e = float3(linear_to_srgb(s.r), linear_to_srgb(s.g), linear_to_srgb(s.b));
    return float4(e * a, a);
}

// The body split out so the subpixel early-return stays readable; out_color is
// the SV_Target0 value, the subpixel branch also writes subpixel_weight.
float4 blend_glyph_or_common(VSOut input, out float4 subpixel_weight);

PSOut ps_main(VSOut input)
{
    PSOut o;
    o.weight = float4(0, 0, 0, 1); // default; the subpixel branch overwrites it
    float4 out_color = blend_glyph_or_common(input, o.weight);
    o.color = out_color;
    return o;
}

// The body split out so the subpixel early-return stays readable; out_color is
// the SV_Target0 value, the subpixel branch also writes subpixel_weight.
float4 blend_glyph_or_common(VSOut input, out float4 subpixel_weight)
{
    subpixel_weight = float4(0, 0, 0, 1);
    // §3.2 clip. count == 0 is the legacy axis-aligned clip_rect path (also
    // what the zero fallback SRV returns whenever exact clip is not live);
    // otherwise the exact convex half-planes replace it.
    uint clip_count = clip_polys[input.clip_index].header.x;
    if (clip_count == 0)
    {
        if (input.pos.x < input.clip.x || input.pos.x > input.clip.z ||
            input.pos.y < input.clip.y || input.pos.y > input.clip.w)
        {
            discard;
        }
    }
    else
    {
        uint planes_n = min(clip_count, 16u);
        for (uint ci = 0; ci < planes_n; ++ci)
        {
            float4 pl = clip_polys[input.clip_index].planes[ci];
            if (pl.x * input.pos.x + pl.y * input.pos.y + pl.z < 0.0)
            {
                discard;
            }
        }
    }

    uint kind = (uint)round(input.misc.z);
    uint slot = (uint)round(input.misc.w);
    float2 centre = input.extent * 0.5;
    float4 out_color = input.color;
    // X4000 flow guard: fxc cannot prove every path through the discard-heavy
    // clip block reaches a return with `out_color` assigned from a fixed point.
    // The branch is statically false (kind is 0..7); its only job is giving the
    // analyzer a full path that writes both outputs, so /WX stays clean.
    if (kind == 0xFFFFFFFFu) { subpixel_weight = float4(0, 0, 0, 1); return out_color; }

    // §4.3 ClearType: ddx is taken in uniform flow BEFORE the divergent
    // subpixel branch (derivatives in divergent control flow are undefined).
    // The atlas holds a 3x-wide strip: three subpixel texels per logical
    // pixel, so one texel is a third of the uv step of one screen pixel.
    float texel_du = ddx(input.uv.x) / 3.0;

    // ClearType subpixel glyphs return here, before the kind switch: the
    // early return inside a switch case trips fxc's X4000 flow guard about the
    // out param, and keeping it out makes every in-switch path fall to the
    // single exit below.
    if (kind == 2u && (input.flags & 0x0040u) != 0u && text_params_valid > 0.5)
    {
        float layer = (float)(input.flags & 0xF);
        // Three taps at the R/G/B subpixel column centres of this fragment's
        // logical pixel. With linear filtering at exact texel centres each
        // Sample returns one strip column (no cross-column bleed).
        float3 cov = float3(
            glyph_atlas.Sample(lin_clamp, float3(input.uv.x - texel_du, input.uv.y, layer)),
            glyph_atlas.Sample(lin_clamp, float3(input.uv, layer)),
            glyph_atlas.Sample(lin_clamp, float3(input.uv.x + texel_du, input.uv.y, layer)));
        // §4.1: color_tl holds STRAIGHT linear color for glyphs; Direct2D's
        // subpixelCoverage and the UNORM sRGB composite both operate on sRGB
        // straight color, so encode to sRGB first, then multiply by w.
        float3 straight_lin = saturate(input.color.rgb);
        float3 straight = float3(
            linear_to_srgb(straight_lin.r),
            linear_to_srgb(straight_lin.g),
            linear_to_srgb(straight_lin.b));
        // Direct2D's per-channel contrast/gamma correction (mygo
        // scene.SubpixelCoverage); w is the straight per-channel weight.
        float3 a = subpixelCoverage(cov, straight);
        float3 w = a * input.color.a;
        float wa = (w.r + w.g + w.b) / 3.0;
        // SV_Target1 = straight weights: the dual-source blend computes
        // dst * (1 - w) + src per channel. Weights are blend FACTORS, not
        // colors — they stay linear (no transfer encode); alpha is wa.
        subpixel_weight = float4(w, wa);
        // SV_Target0 = premultiplied sRGB color: dst_srgb * (1 - w) + straight_srgb * w.
        return float4(straight * w, wa);
    }

    // §4.3 TextCoverage: Direct2D's grayscale mask-glyph correction in sRGB
    // compositing space (same encode-before-premultiply math as ClearType above
    // so midtone/muted text is not washed out by linear_to_srgb(c * a)).
    if (kind == 2u && text_params_valid > 0.5 && input.params.x >= 0.0)
    {
        float layer = (float)(input.flags & 0xF);
        float cov = glyph_atlas.Sample(lin_clamp, float3(input.uv, layer));
        float3 fg_lin = saturate(input.color.rgb);
        float3 fg_srgb = float3(
            linear_to_srgb(fg_lin.r),
            linear_to_srgb(fg_lin.g),
            linear_to_srgb(fg_lin.b));
        float corrected = textCoverage(cov, fg_srgb,
                                       (input.flags & 0x0080u) != 0u ? 0.5 : 0.0);
        float alpha = corrected * input.color.a;
        subpixel_weight = float4(alpha, alpha, alpha, alpha);
        return float4(fg_srgb * alpha, alpha);
    }

    [branch] switch (kind)
    {
    case 0: // Solid_Or_Gradient: rounded corners + 1px inner border (§2.5).
    {
        float d = rounded_rect_sdf(input.local - centre, centre, input.radii);
        if (d > 0.5) discard;
        // NAUTILUS patch (coverage premultiply): this pipeline blends
        // premultiplied (SrcBlend ONE / DestBlend INV_SRC1_COLOR), so the edge
        // coverage has to scale rgb as well as alpha. Scaling alpha alone left
        // every anti-aliased pixel as straight fill + dst * (1 - cov): hard,
        // over-bright stair-steps on rounded corners and a 1 px halo of
        // fill + background on the d == 0.5 ring of every box.
        float cov = saturate(0.5 - d);
        out_color.a *= cov;

        float bw = input.misc.x;
        if (bw > 0.0)
        {
            // Pixel-centre coverage: the fill starts at bw inside the edge, so
            // its share of [inside-0.5, inside+0.5] keeps a 1 px border solid
            // along the whole rounded outline, corners included. Subtracting
            // two coverages instead lets both ramps overlap on diagonals and
            // the border fades to half strength there.
            float inside = -d;
            float bg_lo = max(inside - 0.5, bw);
            float bg_hi = inside + 0.5;
            float bg_cov = saturate(bg_hi - bg_lo);
            out_color = lerp(out_color, input.border_c, 1.0 - bg_cov);
        }
        out_color.rgb *= cov;
        break;
    }
    case 1: // Shadow: analytical blurred rounded-box drop shadow.
    {
        float pad = max(input.params.x, 0.0);
        float sigma = max(input.misc.y, 0.5);
        float w;
        if (pad > 0.0)
        {
            float2 half_size = max(centre - float2(pad, pad), float2(0.0, 0.0));
            float corner = max(max(input.radii.x, input.radii.y), max(input.radii.z, input.radii.w));
            w = shadow_box(input.local - centre, half_size, sigma, corner);
        }
        else
        {
            float d = rounded_rect_sdf(input.local - centre, centre, input.radii);
            w = exp(-(d * d) / (2.0 * sigma * sigma));
        }
        out_color *= w;
        break;
    }
    case 2: // Glyph_R8: coverage * gamma-corrected alpha (§4.3).
    {
        // §4.1: the atlas slice lives in flags bits 0..3 (texture_slot stays 0
        // for t0); sampling the wrong slice garbles large glyphs. Bit 6 (the
        // ClearType texel) already returned above; bit 7 marks a thin face
        // (Direct2D ThinBoost 0.5).
        float layer = (float)(input.flags & 0xF);
        float cov = glyph_atlas.Sample(lin_clamp, float3(input.uv, layer));
        // §4.1: color_tl holds STRAIGHT linear color for glyphs.
        float4 fg = input.color;
        float fg_lum = dot(fg.rgb, float3(0.2126, 0.7152, 0.0722));
        float bg_lum = saturate(input.params.x);
        float contrast = fg_lum - bg_lum;
        // param0 < 0 = the opaque gate failed (or a zeroed Text cbuffer):
        // the frozen legacy contract. §4.3: stb coverage is linear; a stronger
        // exponent snaps edges toward core/background so 2x-supersampled
        // glyphs read crisp ("发虚" fix). bg_luminance drives the sign.
        float gamma_exp = (contrast >= 0.0)
            ? lerp(1.0, 2.4, contrast)
            : lerp(1.0, 0.55, -contrast);
        // Both D3D11 tracks provide linear gray coverage, so both take the
        // §4.3 contrast exponent (the frozen default contract).
        float alpha = pow(saturate(cov), gamma_exp) * fg.a;
        out_color = float4(fg.rgb * alpha, alpha); // single premultiply at the exit
        break;
    }
    case 3: // Atlas_RGBA: pre-baked color icons, already premultiplied linear.
    {
        out_color *= rgba_atlas.Sample(lin_clamp, float3(input.uv, (float)slot));
        break;
    }
    case 4: // External_RGBA: host texture, CPU-predecoded to premultiplied
            // linear (image_premul_rgba8); D3D11 binds a plain UNORM view.
    {
        // §4.1: texture_slot is the t-register (2..7 = t2..t7). extN is bound
        // at t(N+2), so slot - 2 selects the right sampler.
        float4 t;
        [branch] switch (slot)
        {
        case 2: t = ext0.Sample(lin_clamp, input.uv); break;
        case 3: t = ext1.Sample(lin_clamp, input.uv); break;
        case 4: t = ext2.Sample(lin_clamp, input.uv); break;
        case 5: t = ext3.Sample(lin_clamp, input.uv); break;
        case 6: t = ext4.Sample(lin_clamp, input.uv); break;
        default: t = ext5.Sample(lin_clamp, input.uv); break;
        }
        // The texture is already premultiplied linear (image_premul_rgba8).
        out_color = t;
        break;
    }
    case 5: // External_Gray16: window/level, then sRGB decode (§4.1).
    {
        float4 t;
        [branch] switch (slot)
        {
        case 2: t = ext0.Sample(lin_clamp, input.uv); break;
        case 3: t = ext1.Sample(lin_clamp, input.uv); break;
        case 4: t = ext2.Sample(lin_clamp, input.uv); break;
        case 5: t = ext3.Sample(lin_clamp, input.uv); break;
        case 6: t = ext4.Sample(lin_clamp, input.uv); break;
        default: t = ext5.Sample(lin_clamp, input.uv); break;
        }

        // param0 = window width, param1 = window centre.
        float lo = input.params.y - input.params.x * 0.5;
        float hi = input.params.y + input.params.x * 0.5;
        float v = saturate((t.r - lo) / max(hi - lo, 1e-6));
        // §4.1 flags bit 5 = invert_gray: flip before the decode.
        if ((input.flags & 0x20u) != 0u) {
            v = 1.0 - v;
        }

        // §4.1: the mapped value is a display (sRGB-encoded) value. This decode
        // composes with the ps_main exit encode — exact inverses — so the stored
        // byte stays the display value itself: window/level keeps mapping
        // display values exactly as before the composite switch.
        float v_lin = srgb_to_linear(v);
        out_color = float4(v_lin, v_lin, v_lin, 1.0);
        break;
    }
    case 6: // Line (§12 M9): capsule radii.xy -> radii.zw (local px), half width params.x.
    {
        float2 pa = input.local - input.radii.xy;
        float2 ba = input.radii.zw - input.radii.xy;
        float h = saturate(dot(pa, ba) / max(dot(ba, ba), 1e-6));
        float d = length(pa - ba * h) - input.params.x;
        float cov = saturate(0.5 - d);
        if (cov <= 0.0) discard;
        float4 res = premul_linear_to_premul_srgb(out_color) * cov;
        subpixel_weight = res.aaaa;
        return float4(saturate(res.rgb), res.a);
    }
    case 7: // Ring (§12 M9): centre radii.xy, radius radii.z, half width radii.w;
            // params.xy = start/end angle (rad, y-down clockwise); equal = full ring.
    {
        float2 pc = input.local - input.radii.xy;
        float d = abs(length(pc) - input.radii.z) - input.radii.w;
        float cov = saturate(0.5 - d);
        if (cov <= 0.0) discard;
        float span = fmod(input.params.y - input.params.x + 25.1327412287, 6.28318530718);
        if (span > 0.0001)
        {
            float a = atan2(pc.y, pc.x);
            float s = fmod(input.params.x + 25.1327412287, 6.28318530718);
            float rel = fmod(a - s + 25.1327412287, 6.28318530718);
            float feather = max(input.radii.z * 0.5, 1.0);
            cov *= saturate((span - rel) * feather) * saturate(rel * feather);
        }
        float4 res = premul_linear_to_premul_srgb(out_color) * cov;
        subpixel_weight = res.aaaa;
        return float4(saturate(res.rgb), res.a);
    }
    case 8: // Backdrop_Blur: previous presented frame, blurred, under the tint.
    {
        bool is_group = (input.flags & 2u) != 0u;
        bool is_lens  = (input.flags & 1u) != 0u;
        bool is_mask  = (input.flags & 4u) != 0u;
        bool is_hard  = (input.flags & 8u) != 0u;

        float pane_w = input.border_c.x;
        float pane_gap = input.border_c.y;
        float pane_merge = input.border_c.z;
        int pane_count = (int)(input.border_c.w + 0.5);

        float d = is_group
            ? glass_group_sdf(input.local, pane_w, pane_gap, pane_merge, pane_count, input.extent.y, input.radii.x)
            : rounded_rect_sdf(input.local - centre, centre, input.radii);
        if (d > 0.5) discard;
        float cov = saturate(0.5 - d);

        // No previous-frame copy yet (first frame, resize): paint the tint
        // exactly like the unsupported-backend fallback in core.
        if (backdrop_ready == 0.0)
        {
            out_color = input.color * cov;
            break;
        }

        float t = max(-d, 0.0);
        float bezel = is_lens ? input.misc.x : 0.0;
        float rim = is_lens ? input.misc.y : 0.0;
        float2 n = float2(0.0, 1.0);
        if (is_lens && (t < bezel || (rim > 0.0 && t < 3.0)))
        {
            n = is_group
                ? glass_group_normal(input.local, pane_w, pane_gap, pane_merge, pane_count, input.extent.y, input.radii.x)
                : glass_normal(input.local, input.extent, input.radii);
        }

        float2 sample_px = input.pos.xy;
        if (bezel > 0.0 && t < bezel)
        {
            sample_px -= n * (1.6 * bezel * glass_lens(t, bezel));
        }

        float radius;
        if (is_mask)
        {
            float ty = input.local.y / max(input.extent.y, 1.0);
            float mask_k = saturate((input.tone.y - ty) / max(input.tone.y - input.tone.x, 1e-4));
            radius = max(input.params.x * mask_k, 0.0);
        }
        else
        {
            // Progressive edge: strengthen the blur toward the rect border.
            float edge = min(min(input.local.x, input.extent.x - input.local.x),
                             min(input.local.y, input.extent.y - input.local.y));
            float edge_t = (input.params.x > 0.5)
                ? saturate(1.0 - edge / input.params.x)
                : 0.0;
            radius = max(input.params.x * (1.0 + input.params.y * edge_t), 0.0);
        }

        float2 uv = sample_px / viewport_px;
        float2 texel = 1.0 / viewport_px;
        float4 bg;
        if (radius < 0.5)
        {
            bg = backdrop.Sample(lin_clamp, uv);
        }
        else
        {
            // Hardware-filtered 9-tap Gaussian per axis (five bilinear taps).
            const float offs[5] = {-3.2307692308, -1.3846153846, 0.0,
                                    1.3846153846,  3.2307692308};
            const float wts[5]  = { 0.0702702703,  0.3162162162, 0.2270270270,
                                    0.3162162162,  0.0702702703};
            float2 step = texel * (radius / 3.2307692308);
            bg = float4(0.0, 0.0, 0.0, 0.0);
            [unroll] for (uint i = 0; i < 5; ++i)
            {
                [unroll] for (uint j = 0; j < 5; ++j)
                {
                    bg += backdrop.Sample(lin_clamp, uv + float2(offs[i], offs[j]) * step)
                        * (wts[i] * wts[j]);
                }
            }
        }

        if (!is_mask && (input.tone.x != 0.0 || input.tone.y != 0.0))
        {
            // mygo glassTone operates in display sRGB: convert backdrop linear
            // -> sRGB, apply tone + straight tint + Gaussian rim, then return
            // linear so ps_main's exit encode matches MyGo pixel-for-pixel.
            float4 tone = input.tone;
            float3 bg_srgb = linear_to_srgb3(bg.rgb);
            float l = 0.2126 * bg_srgb.r + 0.7152 * bg_srgb.g + 0.0722 * bg_srgb.b;
            float tv = tone.x + (tone.y - tone.x) * (1.0 - pow(max(1.0 - l, 0.0), tone.z));
            float k = (tone.y - tone.x) * tone.w;
            float3 c = saturate(tv + (bg_srgb - l) * k);
            if (input.color.a > 1e-5)
            {
                float3 tint_srgb = linear_to_srgb3(input.color.rgb / input.color.a);
                c += (tint_srgb - c) * saturate(input.color.a);
            }
            if (rim > 0.0 && t < 3.0)
            {
                float a = rim * exp(-(t * t));
                float l_rim = abs(n.y);
                c += (l_rim - c) * a;
            }
            out_color = float4(srgb_to_linear3(c), 1.0);
        }
        else if (is_hard)
        {
            // MyGo ScrollEdge{Hard: true}: saturate backdrop by 1.25 + 0.03 in
            // sRGB, then mix toned background over it.
            float3 bg_srgb = linear_to_srgb3(bg.rgb);
            float l = 0.2126 * bg_srgb.r + 0.7152 * bg_srgb.g + 0.0722 * bg_srgb.b;
            float3 c = saturate(l + (bg_srgb - l) * 1.25 + 0.03);
            if (input.color.a > 1e-5)
            {
                float3 tint_srgb = linear_to_srgb3(input.color.rgb / input.color.a);
                c += (tint_srgb - c) * saturate(input.color.a);
            }
            out_color = float4(srgb_to_linear3(c), 1.0);
        }
        else
        {
            bg.a = 1.0;
            // input.color is premultiplied linear sRGB; tint over the blurred backdrop.
            out_color = input.color + bg * (1.0 - input.color.a);
        }
        out_color *= cov;
        out_color.a = min(out_color.a, 1.0);
        break;
    }
    default:
        break;
    }

    // §4.5.3 gradient mixing space: param0 == 1 marks a Solid_Or_Gradient ramp
    // whose four corner colours the CPU emitted premultiplied sRGB-ENCODED, so
    // the vertex stage's bilinear mix happened in encoded space — skia's
    // gradient blending. Those pixels are display values already; encoding
    // again would double-encode, so write them directly (the border, emitted
    // encoded alongside, was coverage-lerped in the same space). Alpha is
    // linear in both spaces. The kind guard keeps param0's other roles —
    // Glyph_R8's bg_luminance, External_Gray16's window width — out of here.
    if (kind == 0 && input.params.x > 0.5)
    {
        // Non-subpixel prims carry the uniform alpha as SV_Target1, so the
        // dual-source dest factor (1 - w) is exactly INV_SRC_ALPHA (mygo
        // classes.hlsl: o.alpha = o.color.aaaa).
        subpixel_weight = out_color.aaaa;
        return float4(saturate(out_color.rgb), out_color.a);
    }

    // §4.5.2 composite switch: the target is a plain UNORM view now, so encode
    // the premultiplied result once here and let the hardware blend those
    // encoded values in sRGB space. The old _SRGB write clamped to [0,1]
    // before encoding; saturate keeps that. Alpha is never transfer-encoded —
    // sRGB formats store alpha linearly.
    float3 rgb = saturate(out_color.rgb);
    subpixel_weight = out_color.aaaa;
    return float4(linear_to_srgb(rgb.r), linear_to_srgb(rgb.g),
                  linear_to_srgb(rgb.b), out_color.a);
}
