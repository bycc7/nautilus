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

## Window icon (title bar / running taskbar button)

`platform/win32/window.odin` registers `ODUI_Window_Class` with no `hIcon`
and never sends `WM_SETICON`, so Windows draws the generic default window
icon in the title bar and on the running taskbar button, even when the exe
carries an icon resource (Explorer and pinned shortcuts read the exe
resource directly, so they look correct and the gap is easy to miss). The
SDL-based version of Nautilus called `SDL_SetWindowIcon`; the odui port
dropped that call and hit exactly this.

Fix in the app's `on_init` (the `Window` handle is already created there;
`native_handle` is the HWND):

```odin
res := transmute(win32.LPCWSTR)(uintptr(1)) // rc: 1 ICON "app.ico"
hinst := win32.HINSTANCE(win32.GetModuleHandleW(nil))
big := win32.LoadImageW(hinst, res, win32.IMAGE_ICON,
    win32.GetSystemMetrics(win32.SM_CXICON), win32.GetSystemMetrics(win32.SM_CYICON), win32.LR_SHARED)
small := win32.LoadImageW(hinst, res, win32.IMAGE_ICON,
    win32.GetSystemMetrics(win32.SM_CXSMICON), win32.GetSystemMetrics(win32.SM_CYSMICON), win32.LR_SHARED)
win32.SendMessageW(hwnd, win32.WM_SETICON, 1, win32.LPARAM(uintptr(big)))   // ICON_BIG
win32.SendMessageW(hwnd, win32.WM_SETICON, 0, win32.LPARAM(uintptr(small))) // ICON_SMALL
```

`ICON_BIG` / `ICON_SMALL` / `IDI_*` constants are not exported by
`core:sys/windows`; the values are 1 and 0. Nautilus does this in
`odu_set_window_icon` (src/main.odin).
