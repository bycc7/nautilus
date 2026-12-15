# odui usage notes

Pitfalls found the hard way while using this vendored copy. Read this before
changing rendering code or blaming your own layout.

## Rounded corners and anti-aliasing

Symptom: toolbar buttons, tab pills and outlined boxes look jaggy or have a
1 px bright fringe on rounded corners at fractional DPI (125%, 150%). The
edges look "stepped" and the corner pixels are brighter than the fill colour,
even though the SDF anti-aliasing in `gpu/shaders/ui.hlsl` is mathematically
correct.

Mechanism: the D3D11 pipeline blends dual-source premultiplied
(`SrcBlend = ONE`, `DestBlend = INV_SRC1_COLOR`, where SV_Target1 carries the
per-channel coverage weight). For a non-text primitive the shader must output
premultiplied colour: `rgb = straight * coverage`, `alpha = alpha * coverage`.
The original shader for `Solid_Or_Gradient` scaled only `out_color.a` by the
SDF coverage and left `rgb` at full strength. The hardware then computed
`dst * (1 - cov) + straight` instead of `dst * (1 - cov) + straight * cov`, so
every partially covered edge pixel overshot the fill colour (clamped by the
UNORM target) and read as a hard stair-step.

Fix (Nautilus patch): `float cov = saturate(0.5 - d); out_color.a *= cov;`
and after the border lerp `out_color.rgb *= cov;` in both `ui.hlsl`
(`blend_glyph_or_common`, case 0) and `ui.metal` (`quad_fs`, case 0).

If you change `ui.hlsl`, you MUST recompile the bytecode blobs. The binary
embeds `src/gpu/shaders/ui_ps.dxbc` and `ui_vs.dxbc` via `#load`; editing
`ui.hlsl` alone changes nothing at runtime unless you set
`ODUI_D3D11_RUNTIME_SHADERS=1` (dev only, slower startup). Run
`tools/build_shaders.bat` (fxc from the Windows SDK) after any shader edit.

## SDF coverage vs. premultiplied blend

Any new primitive kind that computes coverage from an SDF or a mask must
multiply BOTH `rgb` and `a` by that coverage before returning from
`blend_glyph_or_common`. Scaling alpha alone is the bug above.

## Emit-time pixel snapping

`emit_box_primitive` snaps `Draw_Bg` / `Draw_Border` rects to physical pixels
(`math.round`, Nautilus patch) so 1 DIP borders and hairlines do not land on
half-pixel boundaries. Snapping happens at emit time only: layout, hit
testing and caret placement still use the fractional `b.rect`. Do not snap
`b.rect` itself.
