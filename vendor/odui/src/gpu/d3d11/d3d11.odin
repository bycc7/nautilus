package d3d11

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:sync"
import win "core:sys/windows"
import d3d11 "vendor:directx/d3d11"
import dxgi "vendor:directx/dxgi"

import odui_core "odui:core"
import odui_gpu "odui:gpu"
import odui_shape "odui:text/shape"
import odui_dwrite "odui:text/dwrite"

// Re-exports the prim.odin aliases so the body keeps reading naturally.
Window :: odui_core.Window
UI_Primitive :: odui_core.UI_Primitive


// §4.4/§4.5: D3D11 device + swapchain + the 128-byte instance pipeline.
//
// Shaders: tools/build_shaders.bat compiles ui.hlsl offline into the #load-ed
// .dxbc blobs, which is the primary shipping path and is used by default at
// device init (including exact-clip t8/b1 support). If the blobs are empty or
// ODUI_D3D11_RUNTIME_SHADERS=1 is set for shader iteration, this backend loads
// d3dcompiler_47.dll through LoadLibraryW/GetProcAddress and calls D3DCompile
// once per device init — never per frame and never through d3dcompiler_47.lib.
//
// §4.4 (transforms): ui.hlsl reads a second per-instance transform stream
// (TEXCOORD8..11, slot 1) and applies the Mat4 in the vertex stage.
// §3.2 (exact clip): the fragment stage indexes one 144-byte Clip_Poly per
// flat instance id from a StructuredBuffer at t8.
VS_BYTECODE :: #load("../shaders/ui_vs.dxbc")
PS_BYTECODE :: #load("../shaders/ui_ps.dxbc")
HLSL_SOURCE :: #load("../shaders/ui.hlsl")

SHADER_COMPILER_DLL :: "d3dcompiler_47.dll"
// Same optimization level as the offline script's fxc /O3.
D3DCOMPILE_OPTIMIZATION_LEVEL3 :: 1 << 15

// ui.hlsl's ClipPoly is a 16-byte header followed by CLIP_PLANES_HLSL float4
// planes. Core's stride is what the upload and SRV use; this assert makes a
// core plane-count change fail the build instead of silently misindexing the
// structured buffer.
CLIP_PLANES_HLSL :: 16
#assert(size_of(odui_core.Clip_Poly) == 16 + CLIP_PLANES_HLSL * 16)

// D3DCompile resolved by GetProcAddress; parameter list mirrors
// d3dcompiler.h. pDefines/pInclude stay nil because ui.hlsl includes nothing.
D3DCompile_Proc :: #type proc "system" (
	pSrcData:    rawptr,
	SrcDataSize: uint,
	pSourceName: cstring,
	pDefines:    rawptr,
	pInclude:    rawptr,
	pEntrypoint: cstring,
	pTarget:     cstring,
	Flags1:      u32,
	Flags2:      u32,
	ppCode:      ^^d3d11.IBlob,
	ppErrorMsgs: ^^d3d11.IBlob,
) -> d3d11.HRESULT

// §4.4: dynamic instance/transform/clip buffers uploaded with WRITE_DISCARD.
// A single buffer per stream relies on D3D11's driver-managed buffer renaming
// instead of pre-allocating an 8x ring (~203 MiB of extra committed buffers).
INSTANCE_RING :: 1
// Upper bound of instances a single flush can submit; dynamic buffers start
// small and double on demand up to this cap.
INSTANCE_CAP :: 65536
INSTANCE_INITIAL_CAP :: 2048
CLIP_INITIAL_CAP :: 256

// Instance is the 128-byte UI_Primitive verbatim: no repacking, no expansion,
// so the upload is one memcpy and the ABI is the shader's input layout.
Instance :: UI_Primitive
#assert(size_of(Instance) == 128)

// Transform is the 64-byte Mat4 (16 f32, column-major), one per instance in a
// second per-instance vertex buffer (input slot 1, TEXCOORD8..11).
Transform :: odui_core.Mat4
#assert(size_of(Transform) == 64)

GPU_Window :: struct {
	swapchain:  ^dxgi.ISwapChain1,
	rtv:        ^d3d11.IRenderTargetView,
	width:      u32,
	height:     u32,
	vsync:      bool,
}

Device :: struct {
	device:      ^d3d11.IDevice,
	ctx:         ^d3d11.IDeviceContext,
	factory:     ^dxgi.IFactory2,
	feature:     d3d11.FEATURE_LEVEL,
	atlas_last_frame: u64,
	atlas_thrash_epoch: u32, // §5.3.4: set when a prepare failed this epoch
	// CPU-side glyph bitmap cache (§8 Gate 3.3): thrashing re-blits from here
	// instead of re-running stb's rasterizer (~10us -> ~0.1us per glyph).
	glyph_bitmaps:    map[odui_gpu.Glyph_Key][]u8,
	warp:        bool,

	vs:          ^d3d11.IVertexShader,
	ps:          ^d3d11.IPixelShader,
	input_layout: ^d3d11.IInputLayout,
	blend:       ^d3d11.IBlendState, // §4.3 dual-source (per-channel text)
	raster:      ^d3d11.IRasterizerState,
	sampler:     ^d3d11.ISamplerState,

	// Runtime compiler state (compile_runtime_shaders). nil blobs mean the
	// precompiled offline .dxbc blobs are in use.
	dcompiler:   win.HMODULE,
	vs_blob:     ^d3d11.IBlob,
	ps_blob:     ^d3d11.IBlob,

	instance_buffers:  [INSTANCE_RING]^d3d11.IBuffer,
	transform_buffers: [INSTANCE_RING]^d3d11.IBuffer,
	instance_caps:     [INSTANCE_RING]int,
	// §3.2 exact clip: one Clip_Poly per primitive in the SAME ring slot as
	// the instance/transform streams, allocated lazily on first clip flush and
	// uploaded with WRITE_DISCARD at flush.
	clip_buffers:      [INSTANCE_RING]^d3d11.IBuffer,
	clip_srvs:         [INSTANCE_RING]^d3d11.IShaderResourceView,
	clip_caps:         [INSTANCE_RING]int,
	// One all-zero entry bound at t8 when exact clip is off. D3D11 returns 0
	// for out-of-range structured reads, so the shader sees count == 0 and
	// takes the legacy clip_rect path instead of sampling an unbound resource.
	clip_fallback_srv: ^d3d11.IShaderResourceView,
	exact_clip:        bool,

	// §4 Backdrop_Blur: the previous presented frame, sized to the current
	// target and sampled at t9 through an _SRGB view (linear on sample). The
	// texture is created on the first present copy; until it exists
	// gpu_backdrop_blur_supported reports false and core paints the tint.
	backdrop_texture:  ^d3d11.ITexture2D,
	backdrop_srv:      ^d3d11.IShaderResourceView,
	backdrop_w:        u32,
	backdrop_h:        u32,
	backdrop_ready:    bool,
	ring_index:        int,

	// §4.1 b0: viewport size in physical px, updated once per frame.
	frame_cb:         ^d3d11.IBuffer,
	// §4.4 b1: StartInstanceLocation of the batch being drawn. D3D11's
	// SV_InstanceID is 0-based per draw, so the VS adds this to form the flat
	// clip-stream index. 16 bytes; re-mapped once per draw only when exact
	// clip is live.
	clip_base_cb:     ^d3d11.IBuffer,
	// §4.3 ClearType b2: the system's text shaping params (gamma ratios,
	// contrasts), mapped once per frame from odui_dwrite.params. Static-zero
	// when the host never wires it, which keeps the v1.7.6 contract.
	text_cb:          ^d3d11.IBuffer,
	text_cb_uploaded: bool,

	atlas_texture:    ^d3d11.ITexture2D,
	atlas_srv:        ^d3d11.IShaderResourceView,
	atlas_uploaded_gen: u32,
	atlas_max_dim:    int,

	atlas:            odui_gpu.Atlas,

	// §4.5.4: device-lost recovery counts generations so glyphs re-rasterize.
	generation:       u32,
	device_lost:      bool,

	// Extended-gamut presentation is a macOS CAMetalLayer feature. D3D11
	// swapchains remain sRGB-transfer sRGB, so this backend never advertises it.
	extended_gamut:   bool,

	// §8 Gate 4.2 debug audit. ODUI_GPU_DEBUG=1/true creates the D3D11 debug
	// layer, captures its InfoQueue, and reports how many refs the device still
	// had on the final Release (0 == clean teardown).
	debug_layer:      bool,
	info_queue:       ^d3d11.IInfoQueue,
	final_refcount:   u32,
	suppress_info_clear: bool, // §8 Gate 3.3: keep messages across a recovery

	// NAUTILUS-P1 (gpu_update_texture staging patch): one CPU-writable STAGING
	// texture reused by gpu_update_texture so a large host upload goes
	// Map + CopySubresourceRegion instead of a full UpdateSubresource on the
	// DEFAULT texture. Owned by the device lifecycle (created lazily, released
	// in gpu_shutdown; device loss drops it with everything else and recovery
	// recreates it lazily). Only one upload format is resident at a time —
	// a format change recreates it.
	staging_tex:      ^d3d11.ITexture2D,
	staging_w:        u32,
	staging_h:        u32,
	staging_fmt:      dxgi.FORMAT,
}

// ---------------------------------------------------------------- creation

@(private)
create_device_attempt :: proc(d: ^Device, driver: d3d11.DRIVER_TYPE) -> bool {
	levels := []d3d11.FEATURE_LEVEL{d3d11.FEATURE_LEVEL._11_0}
	flags: d3d11.CREATE_DEVICE_FLAGS
	when #config(ODUI_GPU_DEBUG, false) {
		flags += {.DEBUG}
	}
	if debug_requested() {
		flags += {.DEBUG}
	}
	hr := d3d11.CreateDevice(
		nil, driver, nil, flags,
		raw_data(levels), 1, d3d11.SDK_VERSION,
		&d.device, &d.feature, &d.ctx,
	)
	return hr >= 0
}

// debug_requested reads ODUI_GPU_DEBUG ("1"/"true") at runtime so Gate 4.2 can
// run the debug layer without a rebuild; the compile-time define still works.
debug_requested :: proc() -> bool {
	v := os.get_env("ODUI_GPU_DEBUG", context.temp_allocator)
	return v == "1" || v == "true"
}

// runtime_shaders_requested opts into compiling embedded ui.hlsl via
// d3dcompiler_47.dll at startup (useful for shader iteration without running
// tools/build_shaders.bat). Default is off so startup uses precompiled .dxbc.
runtime_shaders_requested :: proc() -> bool {
	v := os.get_env("ODUI_D3D11_RUNTIME_SHADERS", context.temp_allocator)
	return v == "1" || v == "true"
}

gpu_info_counts :: proc(d: ^Device) -> (errors, warnings: int) {
	// CORRUPTION counts as an error; INFO/MESSAGE are ignored.
	if d.info_queue == nil {
		return 0, 0
	}
	n := d.info_queue->GetNumStoredMessages()
	for i in u64(0) ..< n {
		msg: d3d11.MESSAGE
		size: uint
		if d.info_queue->GetMessage(i, &msg, &size) < 0 {
			break
		}
		switch msg.Severity {
		case .CORRUPTION, .ERROR: errors += 1
		case .WARNING:            warnings += 1
		case .INFO, .MESSAGE:
		}
	}
	return
}

// gpu_extended_gamut reports the backend capability. D3D11 has no wide-gamut
// swapchain path: presentation stays sRGB-transfer encoded through the standard
// UNORM RTV, so this is always false (documented fallback vs. macOS P3).
gpu_extended_gamut :: proc(d: ^Device) -> bool {
	return d != nil && d.extended_gamut
}

gpu_init :: proc(d: ^Device, atlas_dim: int = 0) -> bool {
	d.ring_index = 0
	d.extended_gamut = false
	d.glyph_bitmaps = make(map[odui_gpu.Glyph_Key][]u8, context.allocator)
	d.text_cb_uploaded = false // §4.3: re-upload text params after device loss
	d.generation = 1
	init_dim := atlas_dim > 0 ? atlas_dim : odui_gpu.ATLAS_INIT_DIM
	d.atlas_max_dim = atlas_dim > 0 ? atlas_dim : odui_gpu.ATLAS_DIM
	odui_gpu.atlas_init(&d.atlas, context.allocator, init_dim)

	// §4.5.1: hardware first, WARP on failure or explicit request.
	force_warp := os.get_env("ODUI_FORCE_WARP", context.temp_allocator) == "1"
	if !force_warp && create_device_attempt(d, .HARDWARE) {
		d.warp = false
	} else if create_device_attempt(d, .WARP) {
		d.warp = true
	} else {
		return false
	}

	if debug_requested() {
		d.debug_layer = true
		iq: rawptr
		if d.device->QueryInterface(d3d11.IInfoQueue_UUID, &iq) >= 0 && iq != nil {
			d.info_queue = (^d3d11.IInfoQueue)(iq)
			d.info_queue->SetMessageCountLimit(0xFFFF_FFFF)
			if !d.suppress_info_clear {
				d.info_queue->ClearStoredMessages()
			}
		}
	}

	// §4.5.2: SetMaximumFrameLatency(1) trims input-to-display latency.
	set_max_frame_latency(d)
	when #config(ODUI_TRACE, false) { fmt.println("gpu: latency ok") }

	if !create_factory(d) {
		return false
	}
	when #config(ODUI_TRACE, false) { fmt.println("gpu: factory ok") }
	// Use precompiled .dxbc blobs by default; only invoke D3DCompile at runtime
	// when explicitly requested via ODUI_D3D11_RUNTIME_SHADERS=1 or when the
	// embedded blobs are empty.
	if runtime_shaders_requested() || len(VS_BYTECODE) == 0 || len(PS_BYTECODE) == 0 {
		_ = compile_runtime_shaders(d)
	}
	if !create_pipeline(d) {
		return false
	}
	when #config(ODUI_TRACE, false) { fmt.println("gpu: pipeline ok") }
	if !create_atlas_texture(d) {
		return false
	}
	when #config(ODUI_TRACE, false) { fmt.println("gpu: atlas ok") }
	return true
}

@(private)
set_max_frame_latency :: proc(d: ^Device) {
	// Query IDXGIDevice1 from the D3D11 device and clamp the queue to 1.
	dxgi_dev: ^dxgi.IDevice1
	if d.device->QueryInterface(dxgi.IDevice1_UUID, (^rawptr)(&dxgi_dev)) >= 0 && dxgi_dev != nil {
		dxgi_dev->SetMaximumFrameLatency(1)
		dxgi_dev->Release()
	}
}

@(private)
create_factory :: proc(d: ^Device) -> bool {
	hr := dxgi.CreateDXGIFactory2({}, dxgi.IFactory2_UUID, (^rawptr)(&d.factory))
	return hr >= 0 && d.factory != nil
}

// compile_stage compiles one entry point from the embedded HLSL. On failure the
// error blob is printed here (with the fixed blob cap so a pathological error
// list cannot flood the console) and the caller drops the whole runtime set.
@(private)
compile_stage :: proc(
	compile: D3DCompile_Proc, entry, target: cstring, stage: string,
) -> (blob: ^d3d11.IBlob, ok: bool) {
	code: ^d3d11.IBlob
	errs: ^d3d11.IBlob
	hr := compile(
		raw_data(HLSL_SOURCE), uint(len(HLSL_SOURCE)), "src/gpu/shaders/ui.hlsl",
		nil, nil, entry, target, D3DCOMPILE_OPTIMIZATION_LEVEL3, 0,
		&code, &errs,
	)
	if errs != nil {
		n := min(int(errs->GetBufferSize()), 2048)
		p := errs->GetBufferPointer()
		if p != nil && n > 0 {
			msg := string(([^]u8)(p)[:n])
			fmt.eprintf("d3d11: %s shader (%s) compile failed: %s\n", stage, target, msg)
		}
		errs->Release()
	}
	if hr < 0 || code == nil {
		if code != nil {
			code->Release()
		}
		return nil, false
	}
	return code, true
}

// compile_runtime_shaders loads the compiler DLL by hand and compiles the
// embedded ui.hlsl once at device init. LoadLibrary/GetProcAddress keep
// d3dcompiler out of the import table (§7); the resulting blobs are cached on
// the Device and released at shutdown. Returning false leaves d.vs_blob and
// d.ps_blob nil, so create_pipeline uses the shipped .dxbc and exact clip
// stays disabled.
@(private)
compile_runtime_shaders :: proc(d: ^Device) -> bool {
	fallback_ok := len(VS_BYTECODE) > 0 && len(PS_BYTECODE) > 0
	h := win.LoadLibraryW(SHADER_COMPILER_DLL)
	if h == nil {
		if !fallback_ok {
			fmt.eprintln("d3d11: d3dcompiler_47.dll unavailable and no prebuilt .dxbc; run tools/build_shaders.bat")
		} else {
			when #config(ODUI_TRACE, false) {
				fmt.println("gpu: d3dcompiler_47.dll unavailable; shipped dxbc, exact clip off")
			}
		}
		return false
	}
	addr := win.GetProcAddress(h, "D3DCompile")
	if addr == nil {
		win.FreeLibrary(h)
		if !fallback_ok {
			fmt.eprintln("d3d11: d3dcompiler_47.dll has no D3DCompile; run tools/build_shaders.bat")
		}
		return false
	}
	d.dcompiler = h
	compile := cast(D3DCompile_Proc)addr

	vs, vok := compile_stage(compile, "vs_main", "vs_5_0", "vertex")
	if !vok {
		return false
	}
	ps, pok := compile_stage(compile, "ps_main", "ps_5_0", "pixel")
	if !pok {
		vs->Release()
		return false
	}
	d.vs_blob = vs
	d.ps_blob = ps
	return true
}

@(private)
create_pipeline :: proc(d: ^Device) -> bool {
	// Prefer the runtime-compiled blobs; a nil pair means the shipped .dxbc
	// fallback. Byte length is taken from whichever source is used so the
	// vertex shader and its input layout always come from the same bytes.
	vs_blob: rawptr = raw_data(VS_BYTECODE)
	vs_len := len(VS_BYTECODE)
	if d.vs_blob != nil {
		vs_blob = d.vs_blob->GetBufferPointer()
		vs_len = int(d.vs_blob->GetBufferSize())
	}
	ps_blob: rawptr = raw_data(PS_BYTECODE)
	ps_len := len(PS_BYTECODE)
	if d.ps_blob != nil {
		ps_blob = d.ps_blob->GetBufferPointer()
		ps_len = int(d.ps_blob->GetBufferSize())
	}
	// Zero-length #load means neither the offline build nor runtime compile
	// produced bytecode; CreateVertexShader has nothing valid to consume.
	if vs_len == 0 || ps_len == 0 {
		return false
	}
	if d.device->CreateVertexShader(vs_blob, uint(vs_len), nil, &d.vs) < 0 {
		return false
	}
	if d.device->CreatePixelShader(ps_blob, uint(ps_len), nil, &d.ps) < 0 {
		return false
	}

	// 11 instance rows + a unit-quad vertex id: no vertex buffer at all (§4.4).
	// Eight uint4 rows mirror the 128-byte primitive exactly (§4.1); the shader
	// decodes f16 halves with f16tof32, so no CPU-side expansion happens.
	// Slot 1 carries four f32x4 transform columns (64-byte Mat4 per instance).
	elements := [12]d3d11.INPUT_ELEMENT_DESC{}
	for i in 0 ..< 8 {
		elements[i] = d3d11.INPUT_ELEMENT_DESC {
			SemanticName      = "TEXCOORD",
			SemanticIndex     = u32(i),
			Format            = dxgi.FORMAT.R32G32B32A32_UINT,
			InputSlot         = 0,
			AlignedByteOffset = u32(i * 16),
			InputSlotClass    = .INSTANCE_DATA,
			InstanceDataStepRate = 1,
		}
	}
	for i in 0 ..< 4 {
		elements[8 + i] = d3d11.INPUT_ELEMENT_DESC {
			SemanticName      = "TEXCOORD",
			SemanticIndex     = u32(8 + i),
			Format            = dxgi.FORMAT.R32G32B32A32_FLOAT,
			InputSlot         = 1,
			AlignedByteOffset = u32(i * 16),
			InputSlotClass    = .INSTANCE_DATA,
			InstanceDataStepRate = 1,
		}
	}
	if d.device->CreateInputLayout(&elements[0], 12, vs_blob, uint(vs_len), &d.input_layout) < 0 {
		return false
	}

	// §4.3 ClearType dual-source blend: source stays ONE, but the destination
	// factor reads the PS's SECOND output (SV_Target1 = straight per-channel
	// weights): dst * (1 - w) + src * w per channel — Direct2D's ClearType
	// composite. Every non-subpixel primitive writes SV_Target1 = its own
	// alpha, so this is byte-identical to INV_SRC_ALPHA for them (mygo's
	// shared.r.blend does exactly this). Requires PSOut's two outputs.
	blend_desc := d3d11.BLEND_DESC{}
	rt := &blend_desc.RenderTarget[0]
	rt.BlendEnable = true
	rt.SrcBlend = .ONE
	rt.DestBlend = .INV_SRC1_COLOR
	rt.BlendOp = .ADD
	rt.SrcBlendAlpha = .ONE
	rt.DestBlendAlpha = .INV_SRC1_ALPHA
	rt.BlendOpAlpha = .ADD
	rt.RenderTargetWriteMask = 0x0F
	if d.device->CreateBlendState(&blend_desc, &d.blend) < 0 {
		return false
	}

	raster_desc := d3d11.RASTERIZER_DESC {
		FillMode = .SOLID,
		CullMode = .NONE,
		DepthClipEnable = false,
	}
	if d.device->CreateRasterizerState(&raster_desc, &d.raster) < 0 {
		return false
	}

	sampler_desc := d3d11.SAMPLER_DESC {
		Filter   = .MIN_MAG_MIP_LINEAR,
		AddressU = .CLAMP,
		AddressV = .CLAMP,
		AddressW = .CLAMP,
		MaxLOD   = f32(1e9),
	}
	if d.device->CreateSamplerState(&sampler_desc, &d.sampler) < 0 {
		return false
	}

	cb_desc := d3d11.BUFFER_DESC {
		ByteWidth      = 16, // float2 viewport + float2 pad, 16-byte aligned
		Usage          = .DYNAMIC,
		BindFlags      = {.CONSTANT_BUFFER},
		CPUAccessFlags = {.WRITE},
	}
	if d.device->CreateBuffer(&cb_desc, nil, &d.frame_cb) < 0 {
		return false
	}
	// b1: uint clip_base + 12 bytes pad, 16-byte aligned. Small and dynamic;
	// re-mapped only for exact-clip draws.
	b1_desc := d3d11.BUFFER_DESC {
		ByteWidth      = 16,
		Usage          = .DYNAMIC,
		BindFlags      = {.CONSTANT_BUFFER},
		CPUAccessFlags = {.WRITE},
	}
	if d.device->CreateBuffer(&b1_desc, nil, &d.clip_base_cb) < 0 {
		return false
	}
	// §4.3 b2: text_ratios (float4) + contrast/subpixel_contrast (float2), 16
	// bytes per cbuffer rule (4*4+2*4 = 24 → one 32-byte buffer for safety).
	b2_desc := d3d11.BUFFER_DESC {
		ByteWidth      = 32,
		Usage          = .DYNAMIC,
		BindFlags      = {.CONSTANT_BUFFER},
		CPUAccessFlags = {.WRITE},
	}
	if d.device->CreateBuffer(&b2_desc, nil, &d.text_cb) < 0 {
		return false
	}

	for i in 0 ..< INSTANCE_RING {
		if !ensure_instance_buffers(d, i, INSTANCE_INITIAL_CAP) {
			return false
		}
	}
	// §3.2: build the t8 clip fallback SRV for exact-clip rendering. Dynamic
	// clip buffers grow lazily on the first flush with clip_polys > 0. A
	// failure here leaves exact_clip false (core keeps the legacy AABB) but
	// never fails the device: transforms still run on the same pipeline.
	_ = create_clip_resources(d)
	return true
}

@(private)
grow_capacity :: proc(current, min_cap, needed, max_cap: int) -> int {
	cap := max(current, min_cap)
	for cap < needed && cap < max_cap {
		cap *= 2
	}
	return min(cap, max_cap)
}

@(private)
ensure_instance_buffers :: proc(d: ^Device, ring, needed: int) -> bool {
	if needed <= d.instance_caps[ring] && d.instance_buffers[ring] != nil && d.transform_buffers[ring] != nil {
		return true
	}
	new_cap := grow_capacity(d.instance_caps[ring], INSTANCE_INITIAL_CAP, needed, INSTANCE_CAP)
	desc := d3d11.BUFFER_DESC {
		ByteWidth      = u32(new_cap * size_of(Instance)),
		Usage          = .DYNAMIC,
		BindFlags      = {.VERTEX_BUFFER},
		CPUAccessFlags = {.WRITE},
	}
	new_buf: ^d3d11.IBuffer
	if d.device->CreateBuffer(&desc, nil, &new_buf) < 0 || new_buf == nil {
		return false
	}
	xdesc := d3d11.BUFFER_DESC {
		ByteWidth      = u32(new_cap * size_of(Transform)),
		Usage          = .DYNAMIC,
		BindFlags      = {.VERTEX_BUFFER},
		CPUAccessFlags = {.WRITE},
	}
	new_xbuf: ^d3d11.IBuffer
	if d.device->CreateBuffer(&xdesc, nil, &new_xbuf) < 0 || new_xbuf == nil {
		new_buf->Release()
		return false
	}
	if d.instance_buffers[ring] != nil {
		d.instance_buffers[ring]->Release()
	}
	if d.transform_buffers[ring] != nil {
		d.transform_buffers[ring]->Release()
	}
	d.instance_buffers[ring] = new_buf
	d.transform_buffers[ring] = new_xbuf
	d.instance_caps[ring] = new_cap
	return true
}

@(private)
ensure_clip_buffer :: proc(d: ^Device, ring, needed: int) -> bool {
	if needed <= d.clip_caps[ring] && d.clip_buffers[ring] != nil && d.clip_srvs[ring] != nil {
		return true
	}
	new_cap := grow_capacity(d.clip_caps[ring], CLIP_INITIAL_CAP, needed, INSTANCE_CAP)
	stride := u32(size_of(odui_core.Clip_Poly))
	desc := d3d11.BUFFER_DESC {
		ByteWidth           = u32(new_cap) * stride,
		Usage               = .DYNAMIC,
		BindFlags           = {.SHADER_RESOURCE},
		CPUAccessFlags      = {.WRITE},
		MiscFlags           = {.BUFFER_STRUCTURED},
		StructureByteStride = stride,
	}
	new_buf: ^d3d11.IBuffer
	if d.device->CreateBuffer(&desc, nil, &new_buf) < 0 || new_buf == nil {
		return false
	}
	new_srv := create_clip_srv(d, new_buf, u32(new_cap))
	if new_srv == nil {
		new_buf->Release()
		return false
	}
	// SRV first: it holds an internal reference on the buffer.
	if d.clip_srvs[ring] != nil {
		d.clip_srvs[ring]->Release()
	}
	if d.clip_buffers[ring] != nil {
		d.clip_buffers[ring]->Release()
	}
	d.clip_buffers[ring] = new_buf
	d.clip_srvs[ring] = new_srv
	d.clip_caps[ring] = new_cap
	return true
}

// create_clip_resources builds the one-entry zero fallback bound at t8 whenever
// exact clip is not live or a frame has no clip polygons. The dynamic t8
// StructuredBuffers are allocated lazily in ensure_clip_buffer on the first
// flush with clip_polys > 0. D3D11 returns 0 for out-of-range structured reads,
// so the fallback makes every instance take the shader's legacy clip_rect path.
@(private)
create_clip_resources :: proc(d: ^Device) -> bool {
	d.exact_clip = false
	if d.vs == nil || d.ps == nil {
		return false
	}
	stride := u32(size_of(odui_core.Clip_Poly))
	// 1. all-zero fallback entry (IMMUTABLE: never written again).
	zero: [size_of(odui_core.Clip_Poly)]u8
	fb_desc := d3d11.BUFFER_DESC {
		ByteWidth           = stride,
		Usage               = .IMMUTABLE,
		BindFlags           = {.SHADER_RESOURCE},
		MiscFlags           = {.BUFFER_STRUCTURED},
		StructureByteStride = stride,
	}
	fb_init := d3d11.SUBRESOURCE_DATA {
		pSysMem = raw_data(zero[:]),
	}
	fb: ^d3d11.IBuffer
	if d.device->CreateBuffer(&fb_desc, &fb_init, &fb) >= 0 && fb != nil {
		d.clip_fallback_srv = create_clip_srv(d, fb, 1)
		fb->Release()
	}
	if d.clip_fallback_srv == nil {
		return false
	}
	d.exact_clip = true
	return true
}

// create_clip_srv wraps a structured buffer as a t8 Buffer view. Format must be
// UNKNOWN for structured SRVs; NumElements is the element count (stride stays on
// the buffer description).
@(private)
create_clip_srv :: proc(d: ^Device, buf: ^d3d11.IBuffer, elements: u32) -> ^d3d11.IShaderResourceView {
	desc := d3d11.SHADER_RESOURCE_VIEW_DESC {
		Format        = .UNKNOWN,
		ViewDimension = .BUFFER,
	}
	desc.Buffer = d3d11.BUFFER_SRV{FirstElement = 0, NumElements = elements}
	srv: ^d3d11.IShaderResourceView
	if d.device->CreateShaderResourceView((^d3d11.IResource)(buf), &desc, &srv) < 0 {
		return nil
	}
	return srv
}

@(private)
create_atlas_texture :: proc(d: ^Device) -> bool {
	desc := d3d11.TEXTURE2D_DESC {
		Width      = u32(d.atlas.dim),
		Height     = u32(d.atlas.dim),
		MipLevels  = 1,
		ArraySize  = odui_gpu.ATLAS_SLICES,
		Format     = dxgi.FORMAT.R8_UNORM,
		SampleDesc = {1, 0},
		Usage      = .DEFAULT,
		BindFlags  = {.SHADER_RESOURCE},
	}
	if d.device->CreateTexture2D(&desc, nil, &d.atlas_texture) < 0 {
		return false
	}
	srv_desc := d3d11.SHADER_RESOURCE_VIEW_DESC {
		Format        = dxgi.FORMAT.R8_UNORM,
		ViewDimension = .TEXTURE2DARRAY,
	}
	srv_desc.Texture2DArray = {MipLevels = 1, ArraySize = odui_gpu.ATLAS_SLICES}
	if d.device->CreateShaderResourceView(
		(^d3d11.IResource)(d.atlas_texture), &srv_desc, &d.atlas_srv,
	) < 0 {
		return false
	}
	return true
}

@(private)
grow_atlas_texture :: proc(d: ^Device, new_dim: int) -> bool {
	if new_dim <= d.atlas.dim || new_dim > d.atlas_max_dim {
		return false
	}
	if d.ctx != nil {
		null_srv: ^d3d11.IShaderResourceView = nil
		d.ctx->PSSetShaderResources(0, 1, &null_srv)
		if d.backdrop_srv == nil {
			d.ctx->PSSetShaderResources(9, 1, &null_srv)
		}
	}
	if d.atlas_srv != nil {
		d.atlas_srv->Release()
		d.atlas_srv = nil
	}
	if d.atlas_texture != nil {
		d.atlas_texture->Release()
		d.atlas_texture = nil
	}
	odui_gpu.atlas_reset(&d.atlas, d.atlas.allocator, new_dim)
	if !create_atlas_texture(d) {
		return false
	}
	if d.ctx != nil {
		d.ctx->PSSetShaderResources(0, 1, &d.atlas_srv)
		bind_backdrop(d)
	}
	return true
}

// ---------------------------------------------------------------- swapchain

gpu_create_swapchain :: proc(d: ^Device, hwnd: win.HWND, width, height: u32) -> (gw: ^GPU_Window, ok: bool) {
	desc := dxgi.SWAP_CHAIN_DESC1 {
		Width       = width,
		Height      = height,
		Format      = .B8G8R8A8_UNORM,
		SampleDesc  = {1, 0},
		BufferUsage = {.RENDER_TARGET_OUTPUT},
		BufferCount = 2,
		Scaling     = .NONE,
		SwapEffect  = .FLIP_DISCARD,
		AlphaMode   = .IGNORE,
	}
	sc: ^dxgi.ISwapChain1
	when #config(ODUI_TRACE, false) { fmt.println("swapchain: before create, hwnd=", hwnd, "device=", d.device, "factory=", d.factory) }
	hr := d.factory->CreateSwapChainForHwnd(
		transmute(^dxgi.IUnknown)(d.device), hwnd, &desc, nil, nil, &sc,
	)
	when #config(ODUI_TRACE, false) { fmt.println("swapchain: hr=", hr, "sc=", sc) }
	if hr < 0 || sc == nil {
		return nil, false
	}
	gw = new(GPU_Window)
	gw.swapchain = sc
	when #config(ODUI_TRACE, false) { fmt.println("swapchain: gw alloc ok") }
	gw.width = width
	gw.height = height
	gw.vsync = true
	if !gpu_create_rtv(d, gw) {
		when #config(ODUI_TRACE, false) { fmt.println("swapchain: rtv failed") }
		free(gw)
		return nil, false
	}
	when #config(ODUI_TRACE, false) { fmt.println("swapchain: rtv ok") }
	return gw, true
}

// release_srv releases an SRV returned by create_rgba_srv/create_gray16_srv.
// gpu_create_texture satisfies core's Render_Backend hook (§12 M9): a
// DEFAULT-usage RGBA8 (premultiplied linear) or R16_UNORM Gray16 texture that
// gpu_update_texture can refresh in place (image_update_pixels).
gpu_create_texture :: proc(user_data: rawptr, w, h: int, pixels: []u8, format: odui_core.Texture_Format) -> rawptr {
	d := (^Device)(user_data)
	if d == nil || w <= 0 || h <= 0 {
		return nil
	}
	bpp := format == .Gray16 ? 2 : 4
	if len(pixels) < w * h * bpp {
		return nil
	}
	tex: ^d3d11.ITexture2D
	desc := d3d11.TEXTURE2D_DESC {
		Width      = u32(w),
		Height     = u32(h),
		MipLevels  = 1,
		ArraySize  = 1,
		Format     = format == .Gray16 ? .R16_UNORM : .R8G8B8A8_UNORM,
		SampleDesc = {1, 0},
		Usage      = .DEFAULT,
		BindFlags  = {.SHADER_RESOURCE},
	}
	init := d3d11.SUBRESOURCE_DATA {
		pSysMem     = raw_data(pixels),
		SysMemPitch = u32(w * bpp),
	}
	if d.device->CreateTexture2D(&desc, &init, &tex) < 0 {
		return nil
	}
	srv: ^d3d11.IShaderResourceView
	if d.device->CreateShaderResourceView((^d3d11.IResource)(tex), nil, &srv) < 0 {
		tex->Release()
		return nil
	}
	tex->Release()
	return rawptr(srv)
}

// NAUTILUS-P1 (staging upload patch): gpu_update_texture used to push the whole
// frame through UpdateSubresource on the DEFAULT texture, which took ~2.8 s for
// a 27 MB Gray16 slice (P1 probe scene B, 4096x3300). The patch uploads through
// a per-device STAGING texture instead: Map the staging image (NO_OVERWRITE,
// falling back to DISCARD every other upload so the driver never waits on the
// previous read), memcpy rows into the mapped pitch, then CopySubresourceRegion
// row-band chunks (STAGE_CHUNK_ROWS cap keeps each copy well under the ~8 MB
// chunk budget). Signature and semantics are unchanged.
gpu_update_texture :: proc(user_data, tex: rawptr, w, h: int, pixels: []u8, format: odui_core.Texture_Format) -> bool {
	d := (^Device)(user_data)
	srv := (^d3d11.IShaderResourceView)(tex)
	if d == nil || srv == nil || w <= 0 || h <= 0 {
		return false
	}
	bpp := format == .Gray16 ? 2 : 4
	if len(pixels) < w * h * bpp {
		return false
	}
	res: ^d3d11.IResource
	srv->GetResource(&res)
	if res == nil {
		return false
	}
	defer res->Release()

	// Whole-image staging: one Map(DISCARD) + memcpy + one (or copies)
	// CopySubresourceRegion per upload. DISCARD gives the map a fresh
	// driver-side allocation when the previous upload's copy is still in
	// flight, so back-to-back uploads never stall on the GPU.
	want_fmt := format == .Gray16 ? dxgi.FORMAT.R16_UNORM : dxgi.FORMAT.R8G8B8A8_UNORM
	if d.staging_tex == nil || d.staging_w != u32(w) || d.staging_h != u32(h) || d.staging_fmt != want_fmt {
		if d.staging_tex != nil {
			d.staging_tex->Release()
			d.staging_tex = nil
		}
		rows := u32(h)
		desc := d3d11.TEXTURE2D_DESC {
			Width      = u32(w),
			Height     = rows,
			MipLevels  = 1,
			ArraySize  = 1,
			Format     = want_fmt,
			SampleDesc = {1, 0},
			Usage      = .STAGING,
			CPUAccessFlags = {.WRITE},
			BindFlags  = {},
		}
		tex2: ^d3d11.ITexture2D
		if d.device->CreateTexture2D(&desc, nil, &tex2) < 0 || tex2 == nil {
			return false
		}
		d.staging_tex = tex2
		d.staging_w = u32(w)
		d.staging_h = u32(rows)
		d.staging_fmt = want_fmt
	}

	src_row_bytes := u32(w * bpp)
	mapped: d3d11.MAPPED_SUBRESOURCE
	// STAGING resources reject WRITE_DISCARD (E_INVALIDARG); the plain
	// WRITE map is the only legal discard-free form here. The previous
	// DISCARD form made every image_update after the first fail forever.
	hr_map := d.ctx->Map((^d3d11.IResource)(d.staging_tex), 0, .WRITE, {}, &mapped)
	if hr_map < 0 {
		return false
	}
	src := raw_data(pixels)
	dst := ([^]u8)(mapped.pData)
	if u32(mapped.RowPitch) == src_row_bytes {
		// Contiguous fast path: the whole frame is one memcpy.
		mem.copy(dst, src, int(h) * int(src_row_bytes))
	} else {
		for r in 0 ..< u32(h) {
			mem.copy(dst[uintptr(r) * uintptr(mapped.RowPitch):],
				src[uintptr(r) * uintptr(src_row_bytes):],
				int(src_row_bytes))
		}
	}
	d.ctx->Unmap((^d3d11.IResource)(d.staging_tex), 0)

	// One whole-image copy; a >32k-row texture is not possible (the device
	// caps 2D texture dimensions far below this), so a single region covers it.
	d.ctx->CopySubresourceRegion(res, 0, 0, 0, 0,
		(^d3d11.IResource)(d.staging_tex), 0, nil)
	return true
}

release_srv :: proc(srv: rawptr) {
	if srv != nil {
		(^d3d11.IShaderResourceView)(srv)->Release()
	}
}

// gpu_destroy_swapchain tears a window's swapchain + RTV down (§8 Gate 4.2's
// tear/full cycle). Unbind first so the RTV is not still the active target.
gpu_destroy_swapchain :: proc(d: ^Device, gw: ^GPU_Window) {
	if gw == nil {
		return
	}
	if d != nil && d.ctx != nil {
		d.ctx->OMSetRenderTargets(0, nil, nil)
	}
	if gw.rtv != nil { gw.rtv->Release(); gw.rtv = nil }
	if gw.swapchain != nil { gw.swapchain->Release(); gw.swapchain = nil }
	free(gw)
}

@(private)
gpu_create_rtv :: proc(d: ^Device, gw: ^GPU_Window) -> bool {
	// GetBuffer must be asked for ID3D11Texture2D: the swapchain's back buffer
	// is a D3D11 texture, and the returned interface is what CreateRenderTargetView
	// expects. (IDXGIResource would be a different vtable on the same object.)
	back: ^d3d11.ITexture2D
	hr := gw.swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, (^rawptr)(&back))
	when #config(ODUI_TRACE, false) { fmt.println("rtv: GetBuffer hr=", hr, "back=", back) }
	if hr < 0 || back == nil {
		return false
	}
	resource := (^d3d11.IResource)(back)
	defer resource->Release()

	// §4.5.2 composite switch: the RTV is a plain UNORM view of the UNORM back
	// buffer — the pixel shader end-encodes to the sRGB transfer (linear_to_srgb
	// in ui.hlsl), so the hardware blends those encoded premultiplied values in
	// sRGB space, matching skia's compositing space.
	desc := d3d11.RENDER_TARGET_VIEW_DESC {
		Format        = .B8G8R8A8_UNORM,
		ViewDimension = .TEXTURE2D,
	}
	desc.Texture2D = {MipSlice = 0}
	when #config(ODUI_TRACE, false) {
		fmt.println("rtv: desc format=", desc.Format, "dim=", desc.ViewDimension, "mip=", desc.Texture2D.MipSlice, "sizeof=", size_of(desc))
	}
	rh := d.device->CreateRenderTargetView(resource, &desc, &gw.rtv)
	when #config(ODUI_TRACE, false) { fmt.println("rtv: create hr=", rh, "rtv=", gw.rtv) }
	return rh >= 0
}

// gpu_resize is §4.5.3's five steps exactly.
gpu_resize :: proc(d: ^Device, gw: ^GPU_Window, width, height: u32, render_now: proc(gw: ^GPU_Window)) -> bool {
	if width == 0 || height == 0 {
		return true
	}
	// 1. unbind
	d.ctx->OMSetRenderTargets(0, nil, nil)
	// 2. release the RTV
	if gw.rtv != nil {
		gw.rtv->Release()
		gw.rtv = nil
	}
	// 3. resize
	if gw.swapchain->ResizeBuffers(0, width, height, .UNKNOWN, {}) < 0 {
		return false
	}
	gw.width = width
	gw.height = height
	// 4. rebuild the RTV + viewport
	if !gpu_create_rtv(d, gw) {
		return false
	}
	// The previous-frame texture no longer matches: the next present recreates it.
	d.backdrop_ready = false
	vp := d3d11.VIEWPORT{0, 0, f32(width), f32(height), 0, 1}
	d.ctx->RSSetViewports(1, &vp)
	// 5. render once before returning, so a resize never shows a black band
	if render_now != nil {
		render_now(gw)
	}
	return true
}

// ---------------------------------------------------------------- backdrop

// gpu_ensure_backdrop sizes the previous-frame texture to the live target.
@(private)
gpu_ensure_backdrop :: proc(d: ^Device, w, h: u32) -> bool {
	if d.backdrop_texture != nil && d.backdrop_srv != nil &&
	   d.backdrop_w == w && d.backdrop_h == h {
		return true
	}
	if d.backdrop_srv != nil { d.backdrop_srv->Release(); d.backdrop_srv = nil }
	if d.backdrop_texture != nil { d.backdrop_texture->Release(); d.backdrop_texture = nil }
	d.backdrop_ready = false
	desc := d3d11.TEXTURE2D_DESC {
		Width = w, Height = h, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_TYPELESS, SampleDesc = {1, 0},
		Usage = .DEFAULT, BindFlags = {.SHADER_RESOURCE},
	}
	if d.device->CreateTexture2D(&desc, nil, &d.backdrop_texture) < 0 || d.backdrop_texture == nil {
		d.backdrop_texture = nil
		return false
	}
	// The stored bytes are the presented sRGB-encoded ones (now written by the
	// shader's end-encode instead of the old _SRGB view); the _SRGB view
	// linearizes on sample so the tint composites in the same space.
	srv_desc := d3d11.SHADER_RESOURCE_VIEW_DESC {
		Format        = .B8G8R8A8_UNORM_SRGB,
		ViewDimension = .TEXTURE2D,
	}
	srv_desc.Texture2D = {MipLevels = 1}
	if d.device->CreateShaderResourceView(
		(^d3d11.IResource)(d.backdrop_texture), &srv_desc, &d.backdrop_srv,
	) < 0 {
		d.backdrop_texture->Release()
		d.backdrop_texture = nil
		return false
	}
	d.backdrop_w = w
	d.backdrop_h = h
	return true
}

// gpu_copy_backdrop keeps `src` (the presented back buffer, or offscreen
// readback's first pass) as the frame t9 samples next.
gpu_copy_backdrop :: proc(d: ^Device, src: ^d3d11.ITexture2D, w, h: u32) -> bool {
	if d == nil || d.ctx == nil || src == nil {
		return false
	}
	if !gpu_ensure_backdrop(d, w, h) {
		return false
	}
	d.ctx->CopyResource((^d3d11.IResource)(d.backdrop_texture), (^d3d11.IResource)(src))
	d.backdrop_ready = true
	return true
}

// bind_backdrop points t9 at the previous-frame texture (or the atlas while no
// copy exists, so the slot is never unbound in the middle of a batch).
@(private)
bind_backdrop :: proc(d: ^Device) {
	if d.backdrop_srv != nil {
		srv := d.backdrop_srv
		d.ctx->PSSetShaderResources(9, 1, &srv)
	} else if d.atlas_srv != nil {
		srv := d.atlas_srv
		d.ctx->PSSetShaderResources(9, 1, &srv)
	}
}

// ---------------------------------------------------------------- frame

gpu_begin_frame :: proc(d: ^Device, gw: ^GPU_Window, clear: [4]f32) {
	// §5.3: advance the atlas frame clock (the LRU stamps depend on it).
	d.atlas.frame += 1
	if d.atlas.frame % 300 == 0 {
		_ = odui_gpu.atlas_evict_stale(&d.atlas, 300)
	}
	backdrop := d.backdrop_ready && d.backdrop_w == gw.width && d.backdrop_h == gw.height
	upload_frame_constants(d, f32(gw.width), f32(gw.height), backdrop)
	bind_backdrop(d)
	vp := d3d11.VIEWPORT{0, 0, f32(gw.width), f32(gw.height), 0, 1}
	d.ctx->RSSetViewports(1, &vp)
	d.ctx->OMSetRenderTargets(1, &gw.rtv, nil)
	d.ctx->OMSetBlendState(d.blend, nil, 0xFFFF_FFFF)
	d.ctx->RSSetState(d.raster)
	d.ctx->IASetInputLayout(d.input_layout)
	d.ctx->IASetPrimitiveTopology(.TRIANGLELIST)
	d.ctx->VSSetShader(d.vs, nil, 0)
	d.ctx->PSSetShader(d.ps, nil, 0)
	d.ctx->PSSetSamplers(0, 1, &d.sampler)
	if clear[3] >= 0 {
		// The plain UNORM target stores raw bytes and the render-pass clear
		// bypasses the shader's end-encode, so apply the sRGB transfer here to
		// keep storing the same bytes the old _SRGB view produced (alpha is
		// never transfer-encoded).
		c := [4]f32{
			odui_gpu.srgb_encode(clear[0]),
			odui_gpu.srgb_encode(clear[1]),
			odui_gpu.srgb_encode(clear[2]),
			clear[3],
		}
		d.ctx->ClearRenderTargetView(gw.rtv, &c)
	}
	upload_atlas_if_dirty(d)
}

// upload_frame_constants writes b0 (viewport size + the backdrop flag).
// Without the viewport the vertex shader would divide by zero and every
// primitive would land off-screen.
@(private)
upload_frame_constants :: proc(d: ^Device, width, height: f32, backdrop: bool) {
	data := [4]f32{width, height, backdrop ? 1 : 0, 0}
	mapped: d3d11.MAPPED_SUBRESOURCE
	hr := d.ctx->Map((^d3d11.IResource)(d.frame_cb), 0, .WRITE_DISCARD, {}, &mapped)
	when #config(ODUI_TRACE, false) { fmt.println("cb map hr=", hr, "pData=", mapped.pData, "rowpitch=", mapped.RowPitch) }
	if hr < 0 {
		return
	}
	copy(([^]f32)(mapped.pData)[:4], data[:])
	d.ctx->Unmap((^d3d11.IResource)(d.frame_cb), 0)
	when #config(ODUI_TRACE, false) { fmt.println("cb: viewport=", data[0], data[1]) }
	cb := d.frame_cb
	d.ctx->VSSetConstantBuffers(0, 1, &cb)
	d.ctx->PSSetConstantBuffers(0, 1, &cb)
	// b1 is read by the VS whether or not this frame draws exact clips, so bind
	// it (and reset) with the rest of the per-frame state.
	if d.clip_base_cb != nil {
		b1 := d.clip_base_cb
		d.ctx->VSSetConstantBuffers(1, 1, &b1)
		upload_clip_base(d, 0)
	}
	// §4.3 b2: the ClearType text params, bound for the PS only. Mapped once
	// per device lifetime (the system settings do not change mid-session); a
	// nil buffer leaves the shader's zeroed defaults, i.e. the frozen contract.
	if d.text_cb != nil {
		b2 := d.text_cb
		d.ctx->PSSetConstantBuffers(2, 1, &b2)
		if !d.text_cb_uploaded {
			upload_text_params(d)
		}
	}
}

// Text_Constants mirrors the shader's `cbuffer Text : register(b2)`.
Text_Constants :: struct {
	ratios:          [4]f32, // gamma-ratio table (Direct2D alpha correction)
	contrast:        f32,    // grayscale enhanced contrast
	subpixel_contrast: f32,  // ClearType enhanced contrast
	params_valid:    f32,    // 1 once DirectWrite params were uploaded
	_pad:            f32,
}

// gamma_ratios is Windows Terminal's Direct2D alpha-correction table for a
// gamma in [1.0, 2.2] (scene.GammaRatios): 13 rows, each /4, with the
// normalization scene.go applies. Frozen constants — do not re-derive.
gamma_ratios :: proc(gamma: f32) -> [4]f32 {
	table := [13][4]f32{
		{0, 0, 0, 0},
		{0.0166, -0.0807, 0.2227, -0.0751},
		{0.0350, -0.1760, 0.4325, -0.1370},
		{0.0543, -0.2821, 0.6302, -0.1876},
		{0.0739, -0.3963, 0.8167, -0.2287},
		{0.0933, -0.5161, 0.9926, -0.2616},
		{0.1121, -0.6395, 1.1588, -0.2877},
		{0.1300, -0.7649, 1.3159, -0.3080},
		{0.1469, -0.8911, 1.4644, -0.3234},
		{0.1627, -1.0170, 1.6051, -0.3347},
		{0.1773, -1.1420, 1.7385, -0.3426},
		{0.1908, -1.2652, 1.8650, -0.3476},
		{0.2031, -1.3864, 1.9851, -0.3501},
	}
	i := clamp(int(gamma * 10 + 0.5), 10, 22) - 10
	norm13 := f32(f64(0x10000) / (255 * 255) * 4)
	norm24 := f32(f64(0x100) / 255 * 4)
	r := table[i]
	return [4]f32{norm13 * r[0] / 4, norm24 * r[1] / 4, norm13 * r[2] / 4, norm24 * r[3] / 4}
}

// upload_text_params maps the system's DirectWrite rendering params into b2,
// including IDWriteRenderingParams1's separate grayscale enhanced contrast.
@(private)
upload_text_params :: proc(d: ^Device) {
	if d.text_cb == nil || d.text_cb_uploaded {
		return
	}
	g: f32 = 1.8 // the Windows 10/11 default; read live when the factory answers
	live := odui_dwrite.debug_params()
	if live.gamma > 0 {
		g = live.gamma
	}
	gray_contrast := live.gray_contrast > 0 ? live.gray_contrast : live.contrast
	c := Text_Constants{
		ratios            = gamma_ratios(g),
		contrast          = gray_contrast,
		subpixel_contrast = live.contrast,
		params_valid      = live.gamma > 0 ? 1 : 0,
	}
	mapped: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(d.text_cb), 0, .WRITE_DISCARD, {}, &mapped) < 0 {
		return
	}
	buf := ([^]Text_Constants)(mapped.pData)
	buf[0] = c
	d.ctx->Unmap((^d3d11.IResource)(d.text_cb), 0)
	// A params() read that came back empty (factory not settled yet) leaves
	// zero contrasts, i.e. the frozen legacy contract. Do not latch it: the
	// next frame retries until the system answers.
	d.text_cb_uploaded = live.gamma > 0
}

// upload_clip_base writes b1 for one draw. D3D11 resets SV_InstanceID to 0 on
// every DrawInstanced (StartInstanceLocation is not visible to the shader), so
// the vertex stage adds this base before indexing the flush-wide clip stream.
@(private)
upload_clip_base :: proc(d: ^Device, base: u32) {
	if d.clip_base_cb == nil {
		return
	}
	mapped: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(d.clip_base_cb), 0, .WRITE_DISCARD, {}, &mapped) < 0 {
		return
	}
	words := ([^]u32)(mapped.pData)
	words[0] = base
	words[1] = 0
	words[2] = 0
	words[3] = 0
	d.ctx->Unmap((^d3d11.IResource)(d.clip_base_cb), 0)
}

upload_atlas_if_dirty :: proc(d: ^Device) {
	if d.atlas_uploaded_gen == d.atlas.generation {
		dirty := false
		for i in 0 ..< odui_gpu.ATLAS_SLICES {
			if d.atlas.dirty[i] {
				dirty = true
				break
			}
		}
		if !dirty {
			return
		}
	}
	for i in 0 ..< odui_gpu.ATLAS_SLICES {
		if !d.atlas.dirty[i] {
			continue
		}
		d.ctx->UpdateSubresource(
			(^d3d11.IResource)(d.atlas_texture), u32(i), nil,
			raw_data(d.atlas.pixels[i]), u32(d.atlas.dim), u32(d.atlas.dim * d.atlas.dim),
		)
		d.atlas.dirty[i] = false
	}
	d.atlas_uploaded_gen = d.atlas.generation
}

// gpu_prepare_icon makes one built-in symbol resident in the glyph atlas and
// returns its UV/slice. Same miss protocol as gpu_prepare_glyphs: one reencode
// retry, then report failure so core can flush and try again next epoch.
gpu_prepare_icon :: proc(user_data: rawptr, icon: odui_core.Icon, size_px: f32) -> (uv: [4]f32, slice: u8, ok: bool) {
	d := (^Device)(user_data)
	if d == nil || icon == .None || size_px < 1 {
		return {}, 0, false
	}
	px := max(1, int(size_px + 0.5))
	size_q := odui_shape.font_size_quarter(size_px)
	key := odui_gpu.Glyph_Key {
		font_id         = odui_core.ICON_FONT_ID,
		glyph           = u32(icon),
		size_quarter_px = size_q,
		subpx_x         = 0,
	}
	if e, exists := d.atlas.entries[key]; exists {
		e.last_used_frame = d.atlas.frame
		d.atlas.entries[key] = e
		return odui_gpu.atlas_uv(&d.atlas, &e), e.slice, true
	}
	slice_i, x, y, fit := odui_gpu.atlas_alloc(&d.atlas, size_px, px, px)
	if !fit {
		odui_gpu.atlas_flush_reencode(&d.atlas)
		slice_i, x, y, fit = odui_gpu.atlas_alloc(&d.atlas, size_px, px, px)
		if !fit {
			d.atlas_thrash_epoch = d.atlas.generation
			return {}, 0, false
		}
	}
	bitmap, _ := odui_core.icon_bitmap(icon, px, context.temp_allocator)
	defer delete(bitmap, context.temp_allocator)
	odui_gpu.atlas_blit(&d.atlas, slice_i, x, y, px, px, bitmap)
	e := odui_gpu.Glyph_Entry {
		key = key, slice = u8(slice_i), x = x, y = y,
		w = u16(px), h = u16(px), last_used_frame = d.atlas.frame,
	}
	d.atlas.entries[key] = e
	return odui_gpu.atlas_uv(&d.atlas, &e), e.slice, true
}

// flush_scene_batches implements §4.4's frozen upload order: upload THIS batch
// now, draw it now, then advance the GPU-side cursor. It never defers to a
// frame-end UpdateSubresource, and never writes a range twice in one frame.
gpu_flush_scene_batches :: proc(d: ^Device, gw: ^GPU_Window, win: ^Window) {
	if win == nil || win.scene.prim_count == 0 {
		return
	}
	// Upload any glyphs/icons rasterized during this frame's build/record pass
	// before DrawInstanced samples the atlas.
	upload_atlas_if_dirty(d)
	prims := win.scene.primitives[:win.scene.prim_count]

	// One upload per flush, covering every primitive recorded since the last
	// flush; batches only describe draw ranges inside it.
	ring := d.ring_index
	d.ring_index = (ring + 1) % INSTANCE_RING
	n := min(len(prims), INSTANCE_CAP)
	if !ensure_instance_buffers(d, ring, n) {
		return
	}
	buf := d.instance_buffers[ring]
	xbuf := d.transform_buffers[ring]
	when #config(ODUI_TRACE, false) {
		fmt.printf("flush: prims=%d batches=%d first rect=%v kind=%v batch0 count=%d\n",
			win.scene.prim_count, win.scene.batch_count, prims[0].rect, prims[0].kind,
			win.scene.batches[0].instance_count)
	}
	mapped: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(buf), 0, .WRITE_DISCARD, {}, &mapped) < 0 {
		return
	}
	// The primitives are already in the exact GPU layout, so this is one copy.
	copy(mem.slice_ptr((^Instance)(mapped.pData), n), prims[:n])
	d.ctx->Unmap((^d3d11.IResource)(buf), 0)

	// §4.4 (transforms): same ring slot, one Mat4 per primitive. A short/nil
	// transform slice (only on a failed extra arena alloc) uploads identity.
	xmapped: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(xbuf), 0, .WRITE_DISCARD, {}, &xmapped) < 0 {
		return
	}
	xforms := mem.slice_ptr((^Transform)(xmapped.pData), n)
	nx := min(n, len(win.scene.transforms))
	if nx > 0 {
		copy(xforms[:nx], ([]Transform)(win.scene.transforms)[:nx])
	}
	for i in nx ..< n {
		xforms[i] = odui_core.MAT4_IDENTITY
	}
	d.ctx->Unmap((^d3d11.IResource)(xbuf), 0)

	// §3.2 exact clip: one Clip_Poly per primitive in the same ring slot, and
	// the VS turns SV_InstanceID + this batch's StartInstanceLocation (b1) into
	// the absolute index. A nil slice (flat tree, or the clip arena allocation
	// failed) binds the one-entry zero SRV and uploads nothing: out-of-range
	// structured reads return 0, so the shader takes the legacy clip_rect path
	// for every primitive with no per-primitive invalidation cost.
	clip_srv := d.clip_fallback_srv
	if d.exact_clip && len(win.scene.clip_polys) > 0 {
		nc := min(n, len(win.scene.clip_polys))
		if ensure_clip_buffer(d, ring, nc) {
			clip_srv = d.clip_srvs[ring]
			cbuf := d.clip_buffers[ring]
			cmapped: d3d11.MAPPED_SUBRESOURCE
			if cbuf != nil && d.ctx->Map((^d3d11.IResource)(cbuf), 0, .WRITE_DISCARD, {}, &cmapped) >= 0 {
				write_n := min(n, d.clip_caps[ring])
				clips := mem.slice_ptr((^odui_core.Clip_Poly)(cmapped.pData), write_n)
				copy(clips[:nc], win.scene.clip_polys[:nc])
				// A short slice leaves the ring's stale tail; zero its count words
				// only (the planes are never read when count == 0). Any index at
				// or beyond d.clip_caps[ring] reads 0 via D3D11 bounds checking.
				for i in nc ..< write_n {
					clips[i].count = 0
				}
				d.ctx->Unmap((^d3d11.IResource)(cbuf), 0)
			} else {
				// A failed map must not let this draw sample stale ring contents.
				clip_srv = d.clip_fallback_srv
			}
		}
	}
	if clip_srv != nil {
		d.ctx->PSSetShaderResources(8, 1, &clip_srv)
	}
	// b1 must be bound even without exact clip (a runtime-compiled VS reads it
	// unconditionally); reset it to 0 so the fallback SRV is indexed safely.
	if d.clip_base_cb != nil {
		vcb := d.clip_base_cb
		d.ctx->VSSetConstantBuffers(1, 1, &vcb)
		if !d.exact_clip {
			upload_clip_base(d, 0)
		}
	}

	stride := u32(size_of(Instance))
	xstride := u32(size_of(Transform))
	offset := u32(0)
	d.ctx->IASetVertexBuffers(0, 1, &buf, &stride, &offset)
	d.ctx->IASetVertexBuffers(1, 1, &xbuf, &xstride, &offset)

	// §4.2: one draw call per batch, in recording order (never reordered).
	// A Backdrop_Blur primitive reads what was painted under it THIS frame
	// (mygo's model), not the previous presented frame: when a batch holds
	// one, draw everything before it, copy the target into the backdrop
	// texture, then draw the rest.
	// Absolute-index walk: before each maximal run of Backdrop_Blur,
	// copy the in-progress target (everything painted under it this frame,
	// the lens included in nothing it samples) into the backdrop texture.
	bi := 0
	batch_idx: u32 = 0
	for idx: u32 = 0; idx < u32(n); {
		for bi < win.scene.batch_count && batch_idx + win.scene.batches[bi].instance_count <= idx {
			batch_idx += win.scene.batches[bi].instance_count
			bi += 1
		}
		if bi >= win.scene.batch_count {
			break
		}
		b := win.scene.batches[bi]
		batch_end := batch_idx + b.instance_count
		if batch_end > u32(n) {
			batch_end = u32(n)
		}
		is_blur := prims[idx].kind == .Backdrop_Blur
		seg_end := idx + 1
		for seg_end < batch_end && (prims[seg_end].kind == .Backdrop_Blur) == is_blur {
			seg_end += 1
		}
		if is_blur {
			if gpu_copy_backdrop_from_rtv(d, gw) {
				upload_frame_constants(d, f32(gw.width), f32(gw.height), true)
				bind_backdrop(d)
			}
		}
		draw_range(d, b, gw, buf, stride, xbuf, xstride, idx, seg_end - idx)
		idx = seg_end
	}
}

// draw_range draws `count` instances starting at absolute index `start` of
// batch `b`.
@(private)
draw_range :: proc(d: ^Device, b: odui_core.Draw_Batch, gw: ^GPU_Window, buf: ^d3d11.IBuffer, stride: u32, xbuf: ^d3d11.IBuffer, xstride: u32, start: u32, count: u32) {
	if count == 0 {
		return
	}
	srvs: [odui_gpu.MAX_EXTERNAL_SRV]^d3d11.IShaderResourceView
	for i in 0 ..< int(b.ext_srv_count) {
		srvs[i] = (^d3d11.IShaderResourceView)(b.external_srvs[i])
	}
	d.ctx->PSSetShaderResources(2, u32(max(b.ext_srv_count, 1)), &srvs[0])
	d.ctx->PSSetShaderResources(0, 1, &d.atlas_srv)
	if d.exact_clip {
		upload_clip_base(d, start)
	}
	b0 := buf
	s0 := stride
	b1 := xbuf
	s1 := xstride
	zero_off: u32 = 0
	d.ctx->IASetVertexBuffers(0, 1, &b0, &s0, &zero_off)
	d.ctx->IASetVertexBuffers(1, 1, &b1, &s1, &zero_off)
	d.ctx->DrawInstanced(6, count, 0, start)
}

// gpu_copy_backdrop_from_rtv copies the flushing window's current render
// target into the backdrop texture, so Backdrop_Blur primitives later in
// this same flush sample what was painted under them this frame.
@(private)
gpu_copy_backdrop_from_rtv :: proc(d: ^Device, gw: ^GPU_Window) -> bool {
	if d == nil || d.ctx == nil || gw == nil || gw.rtv == nil {
		return false
	}
	res: ^d3d11.IResource
	gw.rtv->GetResource(&res)
	if res == nil {
		return false
	}
	defer res->Release()
	src := (^d3d11.ITexture2D)(res)
	d.ctx->Flush()
	// The backdrop SRV is bound at t9; copying into its texture while bound
	// is a hazard D3D11 may reject. Unbind, copy, rebind.
	null_srv: ^d3d11.IShaderResourceView
	d.ctx->PSSetShaderResources(9, 1, &null_srv)
	ok := gpu_copy_backdrop(d, src, gw.width, gw.height)
	bind_backdrop(d)
	return ok
}

// gpu_exact_clip_supported reports whether the fragment stage applies
// Scene.clip_polys half-planes. True whenever the shader pipeline and every t8
// clip buffer + SRV were created: core then builds exact polygons and the flush
// uploads them. If the clip resources failed it stays false, so core keeps the
// conservative screen AABB and identity scenes stay byte-identical to the
// legacy path.
gpu_exact_clip_supported :: proc(d: ^Device) -> bool {
	return d != nil && d.exact_clip
}

// gpu_shader_source_len reports the embedded ui.hlsl byte count. The Windows
// target test uses it to prove the runtime compiler has real input; a broken
// #load would otherwise only surface as a device-init failure at runtime.
gpu_shader_source_len :: proc() -> int {
	return len(HLSL_SOURCE)
}

// gpu_backdrop_blur_supported reports whether the D3D11 pipeline can sample a
// backdrop copy (d.backdrop_srv is created lazily during flush/present).
gpu_backdrop_blur_supported :: proc(d: ^Device) -> bool {
	return d != nil && d.ps != nil
}

gpu_present :: proc(d: ^Device, gw: ^GPU_Window, vsync: bool) -> (ok: bool, device_lost: bool) {
	// §4 Backdrop_Blur: the back buffer holds the frame just drawn, so copy it
	// before Present (FLIP_DISCARD discards it afterwards). Next frame's glass
	// then blurs exactly what the user saw.
	if d != nil && gw != nil && d.ctx != nil && gw.rtv != nil && gw.swapchain != nil {
		back: ^d3d11.ITexture2D
		if gw.swapchain->GetBuffer(0, d3d11.ITexture2D_UUID, (^rawptr)(&back)) >= 0 && back != nil {
			_ = gpu_copy_backdrop(d, back, gw.width, gw.height)
			back->Release()
		}
	}
	hr := gw.swapchain->Present(vsync ? 1 : 0, {})
	// §4.5.4: REMOVED/RESET means the device is gone; the caller rebuilds.
	if hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET {
		return false, true
	}
	return hr >= 0, false
}

DXGI_ERROR_DEVICE_REMOVED :: d3d11.HRESULT(-2005270523) // 0x887A0005 as i32
DXGI_ERROR_DEVICE_RESET :: d3d11.HRESULT(-2005270521) // 0x887A0007 as i32
DXGI_STATUS_OCCLUDED :: d3d11.HRESULT(0x087A0001)

// glyph_uv_for answers the backend's glyph_uv hook (§5.3 step 3).
glyph_uv_for :: proc(user_data: rawptr, font_id: u16, glyph: u32, size_q: u16) -> (uv: [4]f32, slice: u8, ok: bool) {
	d := (^Device)(user_data)
	if d == nil {
		return {}, 0, false
	}
	key := odui_gpu.Glyph_Key{font_id = font_id, glyph = glyph, size_quarter_px = size_q, subpx_x = 0}
	e, exists := d.atlas.entries[key]
	if !exists {
		return {}, 0, false
	}
	return odui_gpu.atlas_uv(&d.atlas, &e), e.slice, true
}

// native_backend_enabled reports whether the selected text backend owns face,
// glyph, advance, metrics, and rasterization together.
@(private)
native_backend_enabled :: proc() -> bool {
	fs := (^odui_shape.Font_System)(font_system_ptr)
	return fs != nil && fs.backend_kind == .DirectWrite
}

// font_system_ptr is set by the demo/verify host so the device can rasterize
// glyphs (the Font_System is owned by App, not by the device).
font_system_ptr: rawptr

// gpu_glyph_snap tells core to quarter-pixel snap glyph pens when the native
// text path is on: the atlas then holds four subpixel phases per glyph and the
// pen's fraction picks one (§19). stb mode keeps whole-pixel snapping so its
// goldens stay byte-identical.
gpu_glyph_snap :: proc(user_data: rawptr) -> bool {
	return native_backend_enabled()
}

// prepare_native_glyph rasterizes one DirectWrite glyph from the run's native
// face record. A native glyph id is never re-used with an stb raster face.
@(private)
prepare_native_glyph :: proc(d: ^Device, g: ^odui_shape.Shaped_Glyph, f: ^odui_shape.Font, size_px: f32, phase: u8, key: odui_gpu.Glyph_Key) -> bool {
	if f.native_descriptor == nil {
		return false
	}
	face := (^odui_dwrite.Face)(f.native_descriptor)
	r, rok := odui_dwrite.rasterize(face, u16(g.glyph), int(phase), context.allocator)
	if !rok {
		return false
	}
	defer delete(r.pixels, context.allocator)
	// A blank glyph (space): the run carries its advance, the atlas gets no
	// entry, and the emit pass skips the quad. Returning false here dropped the
	// whole run - every paragraph with a space rendered blank.
	if r.w <= 0 || r.h <= 0 {
		g.uv_valid = false
		return true
	}
	gw := max(1, r.w)
	gh := max(1, r.h)
	// §19: ClearType keeps its three subpixel columns (3 bytes per logical
	// pixel, RGB strip order after the BGR flip). The quad stays `gw` wide;
	// the shader takes three taps one third of a texel apart (ui.hlsl case 2).
	bw := max(1, r.clear_type ? gw * 3 : gw)
	slice, x, y, aok := odui_gpu.atlas_alloc(&d.atlas, size_px, bw, gh)
	if !aok {
		odui_gpu.atlas_flush_reencode(&d.atlas)
		slice, x, y, aok = odui_gpu.atlas_alloc(&d.atlas, size_px, bw, gh)
	}
	if !aok {
		d.atlas_thrash_epoch = d.atlas.generation
		return false
	}
	odui_gpu.atlas_blit(&d.atlas, slice, x, y, bw, gh, r.pixels)
	// DirectWrite baked the horizontal phase into the bitmap; subtract phase/4
	// so frame.odin's snapped pen plus x_off lands on the integer pixel.
	x_off := f32(r.left) - f32(phase) * 0.25
	y_off := f32(r.top)
	e := odui_gpu.Glyph_Entry {
		key = key, slice = u8(slice), x = x, y = y,
		w = u16(bw), h = u16(gh), last_used_frame = d.atlas.frame,
		clear_type = r.clear_type, has_metrics = true,
		x_off = x_off, y_off = y_off,
		ink_w = f32(gw), ink_h = f32(gh),
	}
	d.atlas.entries[key] = e
	g.x_off = x_off
	g.y_off = y_off
	g.ink_w = f32(gw)
	g.ink_h = f32(gh)
	g.clear_type = r.clear_type
	g.uv = odui_gpu.atlas_uv(&d.atlas, &e)
	g.slice = e.slice
	g.uv_valid = true
	return true
}

// gpu_prepare_glyphs satisfies core's Render_Backend hook (§5.3 step 3).
gpu_prepare_glyphs :: proc(user_data: rawptr, run: ^odui_shape.Shaped_Run, size_q: u16) -> bool {
	d := (^Device)(user_data)
	if d == nil || run == nil {
		return false
	}
	// §5.3.4 retry path: a prepare already failed in this atlas epoch, which
	// means core flushed the recorded primitives — everything resident is now
	// sacrificeable (those draws already consumed the old texture contents).
	if d.atlas_thrash_epoch == d.atlas.generation && d.atlas.frame > 0 {
		if d.atlas.dim < d.atlas_max_dim && grow_atlas_texture(d, min(d.atlas.dim * 2, d.atlas_max_dim)) {
			// Grew atlas texture and reset shelves/entries cleanly.
		} else {
			_ = odui_gpu.atlas_flush_reencode_force(&d.atlas)
		}
		d.atlas_thrash_epoch = 0
	}
	size_px := f32(size_q) * 0.25
	fs := (^odui_shape.Font_System)(font_system_ptr)
	native := native_backend_enabled()
	for i := 0; i < len(run.glyphs); i += 1 {
		g := &run.glyphs[i]
		phase: u8 = 0
		if native {
			pen_q := int(math.floor(g.x * 4.0 + 0.5))
			phase = u8(((pen_q % 4) + 4) % 4)
		}
		key := odui_gpu.Glyph_Key {
			font_id = g.font_id, glyph = g.glyph,
			size_quarter_px = size_q, subpx_x = phase,
		}
		if e, exists := d.atlas.entries[key]; exists {
			e.last_used_frame = d.atlas.frame
			d.atlas.entries[key] = e
			if e.has_metrics {
				g.x_off = e.x_off
				g.y_off = e.y_off
				g.ink_w = e.ink_w
				g.ink_h = e.ink_h
			}
			g.uv = odui_gpu.atlas_uv(&d.atlas, &e)
			g.slice = e.slice
			g.clear_type = e.clear_type
			g.uv_valid = true
			continue
		}
		if fs == nil || int(g.font_id) >= fs.font_count {
			g.uv_valid = false
			continue
		}
		f := &fs.fonts[g.font_id]
		if f.kind == .Native {
			if !prepare_native_glyph(d, g, f, size_px, phase, key) {
				return false
			}
			continue
		}
		if f.kind != .Stb || f.info == nil {
			g.uv_valid = false
			continue
		}
		// §5.3 crispness: the atlas stores a 2x-supersampled bitmap (the ink box
		// at 2x scale), the draw rect stays the ink box at 1x, and the shader's
		// linear filter downsamples 2:1. This smooths stb's 1x coverage edges;
		// a 1:1 1x bitmap renders visibly grainy/blurry at small sizes.
		scale := odui_shape.Stb_ScaleForPixelHeight(f.info, size_px)
		scale2 := scale * 2.0
		gw := max(1, int(g.ink_w))
		gh := max(1, int(g.ink_h))
		gw2 := max(1, gw * 2)
		gh2 := max(1, gh * 2)
		slice, x, y, ok := odui_gpu.atlas_alloc(&d.atlas, size_px, gw2, gh2)
		if !ok {
			// §5.3.4: evict what older frames left behind, then retry once in
			// place; a second failure reports to core, which submits what is
			// recorded and calls us again (we then force-flush, see the top).
			odui_gpu.atlas_flush_reencode(&d.atlas)
			slice, x, y, ok = odui_gpu.atlas_alloc(&d.atlas, size_px, gw2, gh2)
			if !ok {
				d.atlas_thrash_epoch = d.atlas.generation
				return false
			}
		}
		bitmap, cached := d.glyph_bitmaps[key]
		if !cached {
			bitmap = make([]u8, gw2 * gh2, context.allocator)
			odui_shape.Stb_MakeGlyphBitmap(f.info, bitmap, gw2, gh2, gw2, scale2, g.glyph)
			d.glyph_bitmaps[key] = bitmap
		}
		odui_gpu.atlas_blit(&d.atlas, slice, x, y, gw2, gh2, bitmap)
		e := odui_gpu.Glyph_Entry {
			key = key, slice = u8(slice), x = x, y = y,
			w = u16(gw2), h = u16(gh2), last_used_frame = d.atlas.frame,
		}
		d.atlas.entries[key] = e
		// Publish the UV to the run so the record pass need not look it up again.
		g.uv = odui_gpu.atlas_uv(&d.atlas, &e)
		g.slice = e.slice
		g.uv_valid = true
	}
	return true
}

gpu_shutdown :: proc(d: ^Device) {
	// The immediate context holds references to every bound resource (RTVs,
	// SRVs, buffers). ClearState drops them and flushes, so the device can be
	// fully released — otherwise a stale swapchain keeps its HWND association
	// and a post-recovery swapchain would fail with E_ACCESSDENIED (§4.5.4).
	if d.ctx != nil {
		d.ctx->ClearState()
		d.ctx->Flush()
	}
	// NAUTILUS-P1: drop the upload staging texture before ClearState already
	// unbound it; a Map left it referenced by the deferred context only.
	if d.staging_tex != nil { d.staging_tex->Release(); d.staging_tex = nil }
	for i in 0 ..< INSTANCE_RING {
		if d.instance_buffers[i] != nil {
			d.instance_buffers[i]->Release()
			d.instance_buffers[i] = nil
		}
		if d.transform_buffers[i] != nil {
			d.transform_buffers[i]->Release()
			d.transform_buffers[i] = nil
		}
		// SRV first: it holds an internal reference on the buffer.
		if d.clip_srvs[i] != nil {
			d.clip_srvs[i]->Release()
			d.clip_srvs[i] = nil
		}
		if d.clip_buffers[i] != nil {
			d.clip_buffers[i]->Release()
			d.clip_buffers[i] = nil
		}
	}
	if d.clip_fallback_srv != nil {
		d.clip_fallback_srv->Release()
		d.clip_fallback_srv = nil
	}
	d.exact_clip = false
	if d.backdrop_srv != nil { d.backdrop_srv->Release(); d.backdrop_srv = nil }
	if d.backdrop_texture != nil { d.backdrop_texture->Release(); d.backdrop_texture = nil }
	d.backdrop_ready = false
	if d.frame_cb != nil { d.frame_cb->Release() }
	if d.clip_base_cb != nil { d.clip_base_cb->Release(); d.clip_base_cb = nil }
	if d.text_cb != nil { d.text_cb->Release(); d.text_cb = nil }
	d.text_cb_uploaded = false
	if d.atlas_srv != nil { d.atlas_srv->Release() }
	if d.atlas_texture != nil { d.atlas_texture->Release() }
	for _, bm in d.glyph_bitmaps { delete(bm, context.allocator) }
	delete(d.glyph_bitmaps)
	if d.sampler != nil { d.sampler->Release() }
	if d.raster != nil { d.raster->Release() }
	if d.blend != nil { d.blend->Release() }
	if d.input_layout != nil { d.input_layout->Release() }
	if d.ps != nil { d.ps->Release() }
	if d.vs != nil { d.vs->Release() }
	// Runtime-compiled bytecode and the compiler module loaded by hand. The
	// DLL is freed last: device objects above hold copies of the bytecode, not
	// references into the compiler.
	if d.ps_blob != nil { d.ps_blob->Release(); d.ps_blob = nil }
	if d.vs_blob != nil { d.vs_blob->Release(); d.vs_blob = nil }
	if d.dcompiler != nil {
		win.FreeLibrary(d.dcompiler)
		d.dcompiler = nil
	}
	// The InfoQueue is a separate reference on the device's debug layer.
	if d.info_queue != nil { d.info_queue->Release(); d.info_queue = nil }
	if d.factory != nil { d.factory->Release() }
	if d.ctx != nil { d.ctx->Release() }
	// Capture the device's final refcount: 0 means every reference (including
	// swapchains, created before this call) was released — no business leak.
	ref: u32 = 0
	if d.device != nil {
		ref = u32(d.device->Release())
		d.device = nil
	}
	final_refcount := ref
	odui_gpu.atlas_destroy(&d.atlas)
	d^ = {}
	d.final_refcount = final_refcount
}

// gpu_recover is §4.5.4's device-lost recovery: tear the device, its pipelines,
// atlas and the window swapchain down, rebuild a fresh device, then recreate the
// swapchain. The generation bump makes glyphs re-rasterize into the new atlas.
// App-owned external SRVs (create_*_srv) are invalidated and must be recreated.
gpu_recover :: proc(d: ^Device, gw: ^^GPU_Window, hwnd: win.HWND, width, height: u32) -> bool {
	gen := d.generation
	if gw^ != nil {
		gpu_destroy_swapchain(d, gw^)
	}
	gw^ = nil
	gpu_shutdown(d)
	// Keep the new device's InfoQueue messages so the audit sees the rebuild.
	d.suppress_info_clear = true
	if !gpu_init(d) {
		d.suppress_info_clear = false
		return false
	}
	d.suppress_info_clear = false
	d.generation = gen + 1
	ngw, ok := gpu_create_swapchain(d, hwnd, width, height)
	if !ok {
		return false
	}
	gw^ = ngw
	return true
}

// create_rgba_srv builds an R8G8B8A8_UNORM texture from premultiplied RGBA8
// pixels and returns its SRV (§4.1 External_RGBA). Used for icon rails and
// image viewports; `pixels` is copied into the immutable texture.
create_rgba_srv :: proc(d: ^Device, w, h: int, pixels: []u8) -> rawptr {
	if len(pixels) < w * h * 4 {
		return nil
	}
	tex: ^d3d11.ITexture2D
	desc := d3d11.TEXTURE2D_DESC {
		Width      = u32(w),
		Height     = u32(h),
		MipLevels  = 1,
		ArraySize  = 1,
		Format     = .R8G8B8A8_UNORM,
		SampleDesc = {1, 0},
		Usage      = .IMMUTABLE,
		BindFlags  = {.SHADER_RESOURCE},
	}
	init := d3d11.SUBRESOURCE_DATA {
		pSysMem     = raw_data(pixels),
		SysMemPitch = u32(w * 4),
	}
	if d.device->CreateTexture2D(&desc, &init, &tex) < 0 {
		return nil
	}
	srv: ^d3d11.IShaderResourceView
	if d.device->CreateShaderResourceView((^d3d11.IResource)(tex), nil, &srv) < 0 {
		tex->Release()
		return nil
	}
	tex->Release()
	return rawptr(srv)
}

// create_gray16_srv builds an R16_UNORM texture and returns its SRV as an
// opaque handle for core's External_Gray16 box (§4.1/§4.2).
create_gray16_srv :: proc(d: ^Device, w, h: int) -> rawptr {
	tex: ^d3d11.ITexture2D
	desc := d3d11.TEXTURE2D_DESC {
		Width      = u32(w),
		Height     = u32(h),
		MipLevels  = 1,
		ArraySize  = 1,
		Format     = .R16_UNORM,
		SampleDesc = {1, 0},
		Usage      = .IMMUTABLE,
		BindFlags  = {.SHADER_RESOURCE},
	}
	// Horizontal ramp + vertical gradient so window/level is visible.
	pixels := make([]u16, w * h, context.temp_allocator)
	for y in 0 ..< h {
		for x in 0 ..< w {
			v := u16((x * 65535) / max(w - 1, 1))
			grad := u16((y * 20000) / max(h - 1, 1))
			pixels[y * w + x] = min(u16(65535), v / 2 + grad + 1000)
		}
	}
	init := d3d11.SUBRESOURCE_DATA {
		pSysMem     = raw_data(pixels),
		SysMemPitch = u32(w * 2),
	}
	if d.device->CreateTexture2D(&desc, &init, &tex) < 0 {
		return nil
	}
	srv: ^d3d11.IShaderResourceView
	if d.device->CreateShaderResourceView((^d3d11.IResource)(tex), nil, &srv) < 0 {
		tex->Release()
		return nil
	}
	// The texture stays alive through the SRV's reference; release our handle.
	tex->Release()
	return rawptr(srv)
}

// Readback_Target lets §8 Gate 3.2 capture a frame without changing the
// production path: set it before render_window_frame, and the backend's
// in-frame flush renders into this offscreen target and copies the result out.
Readback_Target :: struct {
	width, height: u32,
	pixels:        []u8, // RGBA8, allocated by the flush
	done:          bool,
}

readback_target: ^Readback_Target

// begin_readback arms the next frame's flush to capture pixels.
begin_readback :: proc(target: ^Readback_Target) {
	readback_target = target
	target.done = false
	target.pixels = nil
}

// readback_segments > 0 routes the armed readback through the segmented
// upload path (§8 Gate 3.4's audit mode); 0 = normal single-shot readback.
readback_segments: int

set_readback_segments :: proc(segments: int) {
	readback_segments = segments
}

// render_to_rgba_buffer is §8 Gate 3.2's offscreen readback: it renders the
// scene into a B8G8R8A8_UNORM target (the shader end-encodes; the bytes are the
// presented sRGB-encoded ones), copies to a staging texture, and
// returns RGBA8. It must be called while the frame's primitives are alive —
// i.e. from inside the frame (the backend flush path), never after frame_end.
// gpu_wait_idle blocks until every queued command has retired. D3D11's
// Flush() only submits; Map() does not implicitly wait for a preceding
// CopyResource, so a readback without a completion query races the GPU and
// returns a few stale pixels now and then (§8 Gate 3.2 flake).
@(private)
gpu_wait_idle :: proc(d: ^Device) {
	if d.device != nil && d.ctx != nil {
		desc := d3d11.QUERY_DESC{Query = .EVENT}
		q: ^d3d11.IQuery
		if d.device->CreateQuery(&desc, &q) >= 0 && q != nil {
			as := (^d3d11.IAsynchronous)(q)
			d.ctx->End(as)
			for spin in 0 ..< 100_000_000 {
				hr := d.ctx->GetData(as, nil, 0, 0)
				if hr == 0 || hr < 0 {
					q->Release()
					return
				}
				d.ctx->Flush()
				if spin & 0xFFF == 0 {
					win.Sleep(0)
				}
			}
			q->Release()
		}
	}
	d.ctx->Flush()
}

render_to_rgba_buffer :: proc(
	d: ^Device, win: ^Window, width, height: u32,
) -> (pixels: []u8, ok: bool) {
	// Offscreen target with the same format as the swapchain RTV (plain UNORM;
	// the shader end-encodes).
	color_desc := d3d11.TEXTURE2D_DESC {
		Width = width, Height = height, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_UNORM, SampleDesc = {1, 0},
		Usage = .DEFAULT, BindFlags = {.RENDER_TARGET, .SHADER_RESOURCE},
	}
	color_tex: ^d3d11.ITexture2D
	if d.device->CreateTexture2D(&color_desc, nil, &color_tex) < 0 {
		return nil, false
	}
	defer color_tex->Release()

	rtv: ^d3d11.IRenderTargetView
	if d.device->CreateRenderTargetView((^d3d11.IResource)(color_tex), nil, &rtv) < 0 {
		return nil, false
	}
	defer rtv->Release()

	// Staging texture the CPU can map. §4.5: CopyResource demands identical
	// formats; the color target is UNORM, so the staging must be too (the
	// stored bytes are the shader's sRGB-encoded exit values; mapping just
	// reads them).
	staging_desc := d3d11.TEXTURE2D_DESC {
		Width = width, Height = height, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_UNORM, SampleDesc = {1, 0},
		Usage = .STAGING, CPUAccessFlags = {.READ},
		BindFlags = {},
	}
	staging: ^d3d11.ITexture2D
	if d.device->CreateTexture2D(&staging_desc, nil, &staging) < 0 {
		return nil, false
	}
	defer staging->Release()

	// Temporarily render against the offscreen RTV. The scene buffer is still
	// live here because the caller owns it (verify/bench copy it out first).
	gw := GPU_Window{rtv = rtv, width = width, height = height}

	// §4 Backdrop_Blur: the flush copies the in-progress target into the
	// backdrop texture at the first Backdrop_Blur primitive, so one pass
	// suffices (the copy point may leave backdrop_ready unset for the
	// tint fallback when no copy happened).
	{
		upload_frame_constants(d, f32(width), f32(height), false)
		bind_backdrop(d)
		vp := d3d11.VIEWPORT{0, 0, f32(width), f32(height), 0, 1}
		d.ctx->RSSetViewports(1, &vp)
		d.ctx->OMSetRenderTargets(1, &rtv, nil)
		d.ctx->OMSetBlendState(d.blend, nil, 0xFFFF_FFFF)
		d.ctx->RSSetState(d.raster)
		d.ctx->IASetInputLayout(d.input_layout)
		d.ctx->IASetPrimitiveTopology(.TRIANGLELIST)
		d.ctx->VSSetShader(d.vs, nil, 0)
		d.ctx->PSSetShader(d.ps, nil, 0)
		d.ctx->PSSetSamplers(0, 1, &d.sampler)
		clear := [4]f32{odui_gpu.srgb_encode(0.09), odui_gpu.srgb_encode(0.10),
			odui_gpu.srgb_encode(0.12), 1}
		d.ctx->ClearRenderTargetView(rtv, &clear)
		upload_atlas_if_dirty(d)
		when #config(ODUI_TRACE, false) {
			fmt.printf("readback: prims=%d batches=%d rtv=%v first=%v\n",
				win.scene.prim_count, win.scene.batch_count, rtv,
				win.scene.prim_count > 0 ? win.scene.primitives[0].rect : [4]f32{})
		}
		gpu_flush_scene_batches(d, &gw, win)
		d.ctx->OMSetRenderTargets(0, nil, nil)
	}
	d.backdrop_ready = false

	d.ctx->CopyResource((^d3d11.IResource)(staging), (^d3d11.IResource)(color_tex))
	gpu_wait_idle(d)

	mapped: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(staging), 0, .READ, {}, &mapped) < 0 {
		return nil, false
	}
	defer d.ctx->Unmap((^d3d11.IResource)(staging), 0)

	out := make([]u8, int(width) * int(height) * 4)
	src := ([^]u8)(mapped.pData)
	for y in 0 ..< int(height) {
		row := src[int(u32(y) * mapped.RowPitch):]
		for x in 0 ..< int(width) {
			// Staging is B8G8R8A8; the caller wants RGBA8.
			b := row[x * 4 + 0]
			g := row[x * 4 + 1]
			r := row[x * 4 + 2]
			a := row[x * 4 + 3]
			o := (y * int(width) + x) * 4
			out[o + 0] = r
			out[o + 1] = g
			out[o + 2] = b
			out[o + 3] = a
		}
	}
	return out, true
}

// render_to_rgba_buffer_segments is §8 Gate 3.4's upload-timing audit: the
// same scene drawn in fixed-size segments, each with its own ring buffer +
// Map(WRITE_DISCARD) + DrawInstanced — proving that repeated in-frame
// uploads with an advancing ring produce pixel-identical output to one draw.
render_to_rgba_buffer_segments :: proc(
	d: ^Device, scene_prims: []odui_core.UI_Primitive, scene_xforms: []Transform,
	width, height: u32, seg_prims: u32,
) -> (pixels: []u8, ok: bool) {
	color_desc := d3d11.TEXTURE2D_DESC {
		Width = width, Height = height, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_UNORM, SampleDesc = {1, 0},
		Usage = .DEFAULT, BindFlags = {.RENDER_TARGET, .SHADER_RESOURCE},
	}
	color_tex: ^d3d11.ITexture2D
	if d.device->CreateTexture2D(&color_desc, nil, &color_tex) < 0 {
		return nil, false
	}
	defer color_tex->Release()
	rtv: ^d3d11.IRenderTargetView
	if d.device->CreateRenderTargetView((^d3d11.IResource)(color_tex), nil, &rtv) < 0 {
		return nil, false
	}
	defer rtv->Release()
	staging_desc := d3d11.TEXTURE2D_DESC {
		Width = width, Height = height, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_UNORM, SampleDesc = {1, 0},
		Usage = .STAGING, CPUAccessFlags = {.READ}, BindFlags = {},
	}
	staging: ^d3d11.ITexture2D
	if d.device->CreateTexture2D(&staging_desc, nil, &staging) < 0 {
		return nil, false
	}
	defer staging->Release()

	upload_frame_constants(d, f32(width), f32(height), false)
	vp := d3d11.VIEWPORT{0, 0, f32(width), f32(height), 0, 1}
	d.ctx->RSSetViewports(1, &vp)
	d.ctx->OMSetRenderTargets(1, &rtv, nil)
	d.ctx->OMSetBlendState(d.blend, nil, 0xFFFF_FFFF)
	d.ctx->RSSetState(d.raster)
	d.ctx->IASetInputLayout(d.input_layout)
	d.ctx->IASetPrimitiveTopology(.TRIANGLELIST)
	d.ctx->VSSetShader(d.vs, nil, 0)
	d.ctx->PSSetShader(d.ps, nil, 0)
	d.ctx->PSSetSamplers(0, 1, &d.sampler)
	// Encoded: the plain UNORM target stores raw bytes (§4.5.2 composite
	// switch), so clear with the presented sRGB-encoded values.
	clear := [4]f32{odui_gpu.srgb_encode(0.09), odui_gpu.srgb_encode(0.10),
		odui_gpu.srgb_encode(0.12), 1}
	d.ctx->ClearRenderTargetView(rtv, &clear)
	upload_atlas_if_dirty(d)
	// First-ever atlas upload immediately before the first draw: retire it
	// before queuing draws so WARP can never sample a half-applied texture.
	gpu_wait_idle(d)
	d.ctx->PSSetShaderResources(0, 1, &d.atlas_srv)
	// The segmented audit uploads no clip slices, so bind the zero entry: every
	// instance keeps the legacy clip_rect branch even when the regular flush
	// advertises exact clip.
	if d.clip_fallback_srv != nil {
		d.ctx->PSSetShaderResources(8, 1, &d.clip_fallback_srv)
	}

	prims := scene_prims
	stride := u32(size_of(Instance))
	total := u32(len(prims))
	draw_start := u32(0)
	for draw_start < total {
		count := min(seg_prims, total - draw_start, u32(INSTANCE_CAP))
		ring := d.ring_index
		d.ring_index = (ring + 1) % INSTANCE_RING
		if !ensure_instance_buffers(d, ring, int(count)) {
			return nil, false
		}
		buf := d.instance_buffers[ring]
		xbuf := d.transform_buffers[ring]
		mapped: d3d11.MAPPED_SUBRESOURCE
		if d.ctx->Map((^d3d11.IResource)(buf), 0, .WRITE_DISCARD, {}, &mapped) < 0 {
			return nil, false
		}
		copy(mem.slice_ptr((^Instance)(mapped.pData), int(count)), prims[draw_start:draw_start + count])
		d.ctx->Unmap((^d3d11.IResource)(buf), 0)
		xmapped: d3d11.MAPPED_SUBRESOURCE
		if d.ctx->Map((^d3d11.IResource)(xbuf), 0, .WRITE_DISCARD, {}, &xmapped) < 0 {
			return nil, false
		}
		xforms := mem.slice_ptr((^Transform)(xmapped.pData), int(count))
		for i in 0 ..< int(count) {
			idx := int(draw_start) + i
			xforms[i] = idx < len(scene_xforms) ? scene_xforms[idx] : odui_core.MAT4_IDENTITY
		}
		d.ctx->Unmap((^d3d11.IResource)(xbuf), 0)
		offset := u32(0)
		xstride := u32(size_of(Transform))
		d.ctx->IASetVertexBuffers(0, 1, &buf, &stride, &offset)
		d.ctx->IASetVertexBuffers(1, 1, &xbuf, &xstride, &offset)
		d.ctx->DrawInstanced(6, count, 0, 0)
		draw_start += count
	}
	d.ctx->OMSetRenderTargets(0, nil, nil)
	d.ctx->CopyResource((^d3d11.IResource)(staging), (^d3d11.IResource)(color_tex))
	gpu_wait_idle(d)

	out := make([]u8, width * height * 4, context.allocator)
	rb: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(staging), 0, .READ, {}, &rb) < 0 {
		return nil, false
	}
	fmt.printf("seg-readback: w=%d h=%d pitch=%d\n", width, height, rb.RowPitch)
	src := transmute([]u8)mem.slice_ptr((^u8)(rb.pData), int(rb.RowPitch) * int(height))
	for y in 0 ..< int(height) {
		copy(out[y * int(width) * 4:], src[y * int(rb.RowPitch):][:int(width) * 4])
	}
	d.ctx->Unmap((^d3d11.IResource)(staging), 0)
	return out, true
}

// gpu_flush_batches is the Render_Backend entry point core calls inside the
// frame (§4.4). When a readback target is armed it renders offscreen and copies
// the pixels out; otherwise it draws to the swapchain target.
gpu_flush_batches :: proc(user_data: rawptr, win: ^Window) {
	d := (^Device)(user_data)
	if d == nil {
		return
	}
	// §5.3: the LRU clock must advance on every frame's first flush even when
	// the host drives frames without gpu_begin_frame (bench/golden).
	if win.frame_index != d.atlas_last_frame {
		d.atlas_last_frame = win.frame_index
		d.atlas.frame += 1
	}
	if t := readback_target; t != nil && !t.done {
		t.done = true
		readback_target = nil
		px: []u8
		ok: bool
		if readback_segments > 0 {
			px, ok = render_to_rgba_buffer_segments(d, win.scene.primitives[:win.scene.prim_count], ([]Transform)(win.scene.transforms), t.width, t.height, u32(readback_segments))
		} else {
			px, ok = render_to_rgba_buffer(d, win, t.width, t.height)
		}
		if ok {
			t.pixels = px
		}
		return
	}
	// §4.5: each window owns its swapchain; draw into the flushing window's
	// target, never a global one (multi-window tearing needs this).
	gw := (^GPU_Window)(win.gpu_win)
	if gw != nil {
		gpu_flush_scene_batches(d, gw, win)
	}
}

// gray16_probe reads back the R16 texture content to prove the SRV sources the
// ramp correctly (diagnostics for Gate 3 golden comparisons).
gray16_probe :: proc(d: ^Device, srv: rawptr) -> (minv, maxv: f32, ok: bool) {
	if srv == nil { return 0, 0, false }
	// The texture object lives behind the SRV; query its resource.
	res: ^d3d11.IResource
	srvp := (^d3d11.IShaderResourceView)(srv)
	srvp->GetResource(&res)
	if res == nil { return 0, 0, false }
	defer res->Release()
	tex := (^d3d11.ITexture2D)(res)
	desc: d3d11.TEXTURE2D_DESC
	tex->GetDesc(&desc)
	if desc.Format != .R16_UNORM { return 0, 0, false }
	staging_desc := desc
	staging_desc.Usage = .STAGING
	staging_desc.BindFlags = {}
	staging_desc.CPUAccessFlags = {.READ}
	st: ^d3d11.ITexture2D
	if d.device->CreateTexture2D(&staging_desc, nil, &st) < 0 { return 0, 0, false }
	defer st->Release()
	d.ctx->CopyResource((^d3d11.IResource)(st), (^d3d11.IResource)(tex))
	m: d3d11.MAPPED_SUBRESOURCE
	if d.ctx->Map((^d3d11.IResource)(st), 0, .READ, {}, &m) < 0 { return 0, 0, false }
	defer d.ctx->Unmap((^d3d11.IResource)(st), 0)
	src := ([^]u16)(m.pData)
	mnv := u16(65535); mxv := u16(0)
	for i in 0 ..< int(desc.Width) * int(desc.Height) {
		v := src[i]
		mnv = min(mnv, v)
		mxv = max(mxv, v)
	}
	return f32(mnv) / 65535.0, f32(mxv) / 65535.0, true
}

// set_font_system wires the Font_System the device rasterizes from.
set_font_system :: proc(fs: ^odui_shape.Font_System) {
	font_system_ptr = fs
}
