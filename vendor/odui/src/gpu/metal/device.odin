package metal

import CF  "core:sys/darwin/CoreFoundation"
import CG  "core:sys/darwin/CoreGraphics"
import NS  "vendor:darwin/AppKit" // re-exports Foundation
import CA  "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

import odui_gpu "odui:gpu"
import odui_shape "odui:text/shape"

// §4.4/§4.5 macOS mirror (D2/D3): Metal device + command queue + the
// CAMetalLayer the platform attaches to its NSView. No WARP equivalent exists
// (D8: mac baselines are frozen on real GPUs); Metal has no device-lost state,
// so gpu_recover collapses to pipeline rebuild in M2.

// §4.4: a ring of instance buffers, each fully rewritten per flush, so a frame
// never writes a range the GPU may still be reading. Buffers allocate lazily
// at INSTANCE_INITIAL_CAP and double up to INSTANCE_CAP on demand (mirrors the
// D3D11 ensure_*_buffers growth), so an idle/small window never pays for the
// full 65536-entry ring slots: at full size one slot is ~29 MiB (Instance 128B
// + Transform 64B + Clip_Poly 272B per entry).
INSTANCE_RING :: 8
INSTANCE_CAP :: 65536
INSTANCE_INITIAL_CAP :: 2048
CLIP_INITIAL_CAP :: 256

Instance :: odui_gpu.UI_Primitive
#assert(size_of(Instance) == 128)

Device :: struct {
	device: ^MTL.Device,
	queue:  ^MTL.CommandQueue,

	library:  ^MTL.Library,
	pipeline: ^MTL.RenderPipelineState,
	sampler:  ^MTL.SamplerState,

	glyph_atlas:       ^MTL.Texture, // R8Unorm 2D array, ATLAS_SLICES
	atlas_uploaded_gen: u32,
	atlas_last_frame:   u64,
	atlas_thrash_epoch: u32, // §5.3.4: set when a prepare failed this epoch
	atlas_max_dim:     int, // growth ceiling; atlas starts at ATLAS_INIT_DIM (mirrors D3D11)
	atlas:              odui_gpu.Atlas,

	// §8 Gate 3.3: CPU-side bitmap cache; a thrashing atlas re-blits from here
	// instead of re-running stb's rasterizer.
	glyph_bitmaps: map[odui_gpu.Glyph_Key][]u8,

	instance_buffers:  [INSTANCE_RING]^MTL.Buffer,
	transform_buffers: [INSTANCE_RING]^MTL.Buffer,
	clip_buffers:      [INSTANCE_RING]^MTL.Buffer,
	// Lazy growth: entries actually allocated per ring slot (0 = unallocated).
	instance_caps: [INSTANCE_RING]int,
	clip_caps:     [INSTANCE_RING]int,
	ring_index:    int,

	// §4 Backdrop_Blur: device-owned copy of the last presented drawable, at
	// the drawable size. gpu_present blits into it after the render pass, so a
	// frame never samples its own drawable and the allocation happens only on
	// first use or resize. `backdrop_valid` is false until that first blit, and
	// the shader then paints the tint fallback.
	backdrop:       ^MTL.Texture,
	backdrop_w:     u32,
	backdrop_h:     u32,
	backdrop_valid: bool,
	backdrop_dummy: ^MTL.Texture, // 1x1 transparent for readback/offscreen paths

	// Device-lost recovery does not exist on Metal; the generation still tells
	// glyphs apart after a manual pipeline rebuild (M2 keeps it at 1).
	generation: u32,

	// Active present frame (begin_frame .. present). Only one window may be
	// mid-frame at a time, same as the D3D11 immediate context.
	frame_active:   bool,
	frame_gw:       ^GPU_Window,
	frame_cb:       ^MTL.CommandBuffer,
	frame_enc:      ^MTL.RenderCommandEncoder,
	frame_drawable: ^CA.MetalDrawable,

	// Draws issued by the last flush: conformance/Gate 3.1 assert it equals the
	// batch count (never more).
	draw_calls: int,

	// Extended-gamut presentation: when the host asks for it (app.Config) the
	// layers are tagged Display-P3 and shaders convert linear sRGB primitives
	// to linear P3 before the fragment end-encodes with the sRGB transfer (the
	// drawable is a plain UNORM view; see UI_Pixel_Format). The
	// colorspace object is device-owned: created once in gpu_init, retained by
	// every CAMetalLayer, released in gpu_shutdown. Colorspace creation failure
	// degrades to the sRGB fallback (extended_gamut stays false).
	extended_gamut: bool,
	colorspace:     CG.ColorSpaceRef,
}

// UI_Pixel_Format is the drawable format. §4.5.2 composite switch: the
// fragment end-encodes to the sRGB transfer and the hardware blends those
// encoded premultiplied values in sRGB space (skia's compositing space), so
// the drawable is a plain UNORM view and the stored bytes stay sRGB-encoded.
// UNVERIFIED on this Windows tree: no macOS toolchain here.
UI_Pixel_Format :: MTL.PixelFormat.BGRA8Unorm

metal_init :: proc(d: ^Device) -> bool {
	d.device = MTL.CreateSystemDefaultDevice()
	if d.device == nil {
		return false
	}
	d.queue = d.device->newCommandQueue()
	if d.queue == nil {
		d.device->release()
		d.device = nil
		return false
	}
	return true
}

metal_shutdown :: proc(d: ^Device) {
	if d.queue != nil {
		d.queue->release()
		d.queue = nil
	}
	if d.device != nil {
		d.device->release()
		d.device = nil
	}
}

// gpu_init mirrors the D3D11 entry point: device, queue, embedded metallib,
// the uber pipeline, the linear-clamp sampler, the four-slice glyph atlas and
// the instance ring.
gpu_init :: proc(d: ^Device, atlas_dim: int = odui_gpu.ATLAS_DIM, extended_gamut: bool = false) -> bool {
	d.ring_index = 0
	d.generation = 1
	d.glyph_bitmaps = make(map[odui_gpu.Glyph_Key][]u8, context.allocator)
	// Start small and grow on thrash (grow_atlas_texture), mirroring D3D11:
	// the caller-named dim (default ATLAS_DIM) is the ceiling, not day-one.
	d.atlas_max_dim = atlas_dim
	odui_gpu.atlas_init(&d.atlas, context.allocator, odui_gpu.ATLAS_INIT_DIM)

	if !metal_init(d) {
		return false
	}
	// Create the presentation colorspace once. A Display-P3 layer keeps the
	// BGRA8Unorm drawable and changes only the display primaries; the sRGB
	// transfer lives in the fragment end-encode, which converts linear sRGB
	// output into linear P3 first so both sRGB-authored and P3-authored colors
	// land correctly. Without the request
	// (or if kCGColorSpaceDisplayP3 is unavailable) the layer is explicitly
	// tagged sRGB, the legacy fallback. The layer retains the colorspace, so the
	// device can release its reference on shutdown.
	if extended_gamut {
		d.colorspace = CG.ColorSpaceCreateWithName(CG.ColorSpaceDisplayP3)
		d.extended_gamut = d.colorspace != nil
	}
	if d.colorspace == nil {
		d.colorspace = CG.ColorSpaceCreateWithName(CG.ColorSpaceSRGB)
	}
	lib, lib_ok := metal_make_ui_library(d)
	if !lib_ok {
		gpu_shutdown(d)
		return false
	}
	d.library = lib
	pso, pso_ok := metal_make_ui_pipeline(d, lib)
	if !pso_ok {
		gpu_shutdown(d)
		return false
	}
	d.pipeline = pso

	sdesc := MTL.SamplerDescriptor.alloc()->init()
	defer sdesc->release()
	sdesc->setMinFilter(.Linear)
	sdesc->setMagFilter(.Linear)
	sdesc->setSAddressMode(.ClampToEdge)
	sdesc->setTAddressMode(.ClampToEdge)
	sdesc->setRAddressMode(.ClampToEdge)
	d.sampler = d.device->newSamplerStateWithDescriptor(sdesc)
	if d.sampler == nil {
		gpu_shutdown(d)
		return false
	}

	if !create_atlas_texture(d) {
		gpu_shutdown(d)
		return false
	}

	// One transparent texel stands in for slot 8 on the offscreen/readback path
	// and before the first presented frame. It keeps every declared fragment
	// texture bound without a per-frame allocation.
	ddesc := MTL.TextureDescriptor.alloc()->init()
	defer ddesc->release()
	ddesc->setTextureType(._2D)
	ddesc->setPixelFormat(UI_Pixel_Format)
	ddesc->setWidth(1)
	ddesc->setHeight(1)
	ddesc->setMipmapLevelCount(1)
	ddesc->setUsage({.ShaderRead})
	ddesc->setStorageMode(.Shared)
	d.backdrop_dummy = d.device->newTextureWithDescriptor(ddesc)
	if d.backdrop_dummy == nil {
		gpu_shutdown(d)
		return false
	}
	zero := [4]u8{0, 0, 0, 0}
	d.backdrop_dummy->replaceRegion_mipmapLevel_withBytes_bytesPerRow(
		MTL.Region{origin = {0, 0, 0}, size = {1, 1, 1}}, 0, &zero, 4,
	)

	// Ring buffers allocate lazily in flush_into (ensure_ring_buffers) at
	// INSTANCE_INITIAL_CAP and grow by doubling, so a fresh window holds no
	// GPU buffers until its first primitive flush.
	return true
}

// create_atlas_texture builds the R8 slice-array texture at the atlas's
// current dim. Called by gpu_init and by grow_atlas_texture after a reset.
@(private)
create_atlas_texture :: proc(d: ^Device) -> bool {
	tdesc := MTL.TextureDescriptor.alloc()->init()
	defer tdesc->release()
	tdesc->setTextureType(._2DArray)
	tdesc->setPixelFormat(.R8Unorm)
	tdesc->setWidth(NS.UInteger(d.atlas.dim))
	tdesc->setHeight(NS.UInteger(d.atlas.dim))
	tdesc->setMipmapLevelCount(1)
	tdesc->setArrayLength(odui_gpu.ATLAS_SLICES)
	tdesc->setUsage({.ShaderRead})
	tdesc->setStorageMode(.Shared)
	d.glyph_atlas = d.device->newTextureWithDescriptor(tdesc)
	return d.glyph_atlas != nil
}

// grow_atlas_texture replaces the atlas texture at a larger dim (mirrors the
// D3D11 path): the old texture is released, atlas state resets at the new
// dim, and a fresh texture is created. Only valid when NO encoder has the
// old texture bound — callers invoke it from the §5.3.4 retry path, where core
// has already flushed the recorded primitives, so the old contents are
// sacrificeable. The current frame encoder (if any) still references the
// released texture object harmlessly: Metal retains it until the command
// buffer completes, and flush_into rebinds d.glyph_atlas before drawing.
@(private)
grow_atlas_texture :: proc(d: ^Device, new_dim: int) -> bool {
	if new_dim <= d.atlas.dim || new_dim > d.atlas_max_dim {
		return false
	}
	if d.glyph_atlas != nil {
		d.glyph_atlas->release()
		d.glyph_atlas = nil
	}
	odui_gpu.atlas_reset(&d.atlas, d.atlas.allocator, new_dim)
	return create_atlas_texture(d)
}

gpu_shutdown :: proc(d: ^Device) {
	if d.frame_active {
		// An abandoned frame still owns a command buffer; ending the encoder
		// without presenting is legal and releases the drawable.
		if d.frame_enc != nil {
			d.frame_enc->endEncoding()
		}
		if d.frame_cb != nil {
			d.frame_cb->commit()
		}
		d.frame_active = false
		d.frame_enc = nil
		d.frame_cb = nil
		d.frame_drawable = nil
	}
	for i in 0 ..< INSTANCE_RING {
		if d.instance_buffers[i] != nil {
			d.instance_buffers[i]->release()
			d.instance_buffers[i] = nil
		}
		if d.transform_buffers[i] != nil {
			d.transform_buffers[i]->release()
			d.transform_buffers[i] = nil
		}
		if d.clip_buffers[i] != nil {
			d.clip_buffers[i]->release()
			d.clip_buffers[i] = nil
		}
		d.instance_caps[i] = 0
		d.clip_caps[i] = 0
	}
	if d.backdrop != nil {
		d.backdrop->release()
		d.backdrop = nil
	}
	d.backdrop_w = 0
	d.backdrop_h = 0
	d.backdrop_valid = false
	if d.backdrop_dummy != nil {
		d.backdrop_dummy->release()
		d.backdrop_dummy = nil
	}
	if d.glyph_atlas != nil {
		d.glyph_atlas->release()
		d.glyph_atlas = nil
	}
	for _, bm in d.glyph_bitmaps {
		delete(bm, context.allocator)
	}
	delete(d.glyph_bitmaps)
	d.glyph_bitmaps = nil
	if d.sampler != nil {
		d.sampler->release()
		d.sampler = nil
	}
	if d.pipeline != nil {
		d.pipeline->release()
		d.pipeline = nil
	}
	if d.library != nil {
		d.library->release()
		d.library = nil
	}
	odui_gpu.atlas_destroy(&d.atlas)
	if d.colorspace != nil {
		CG.ColorSpaceRelease(d.colorspace)
		d.colorspace = nil
	}
	d.extended_gamut = false
	metal_shutdown(d)
}

// gpu_exact_clip_supported reports whether quad_fs applies Scene.clip_polys.
// The shipped metallib carries the half-plane path; core then builds exact
// polygons for transformed .Clip chains and leaves identity scenes on the
// legacy clip_rect path.
gpu_exact_clip_supported :: proc(d: ^Device) -> bool {
	return d != nil && d.pipeline != nil
}

// gpu_backdrop_blur_supported reports whether the live present path keeps a
// previous-frame copy that the Backdrop_Blur shader can sample. The offscreen
// readback path has no such copy and falls back to the tint per frame.
gpu_backdrop_blur_supported :: proc(d: ^Device) -> bool {
	return d != nil && d.pipeline != nil
}

// gpu_extended_gamut reports whether this device presents through a
// Display-P3 CAMetalLayer. False means the sRGB-only path (either not
// requested or colorspace creation failed).
gpu_extended_gamut :: proc(d: ^Device) -> bool {
	return d != nil && d.extended_gamut
}

// gpu_info_counts reports device-validation counters. Metal has no InfoQueue;
// the conformance probe and Gate 3.1 assert behavior instead.
gpu_info_counts :: proc(_: ^Device) -> (errors, warnings: int) {
	return 0, 0
}

// metal_make_layer creates the CAMetalLayer the platform's NSView hosts.
// maximumDrawableCount = 2 mirrors SetMaximumFrameLatency(1) (D11); the
// BGRA8Unorm pixel format matches the D3D11 RTV after the §4.5.2 composite
// switch: the fragment end-encodes to the sRGB transfer, so blending happens
// in sRGB space and the stored bytes are sRGB-encoded. The colorspace tags the
// drawable's primaries: Display-P3 when the
// device negotiated extended gamut, otherwise explicit sRGB. Either way the
// drawable keeps the sRGB transfer curve.
metal_make_layer :: proc(d: ^Device) -> ^CA.MetalLayer {
	// layer() returns an autoreleased instance; retain() gives us the +1 that
	// gpu_destroy_swapchain releases. The NSView additionally retains it via
	// setLayer, so the counts balance across the window's teardown (the torn
	// pane's close/destroy is the exercised path).
	layer := CA.MetalLayer.layer()
	if layer == nil {
		return nil
	}
	layer->setDevice(d.device)
	layer->setPixelFormat(UI_Pixel_Format)
	layer->setMaximumDrawableCount(2)
	// Backdrop_Blur blits the presented drawable into a device texture. Metal
	// otherwise marks drawables framebuffer-only, which forbids that read.
	layer->setFramebufferOnly(false)
	if d.colorspace != nil {
		// CAMetalLayer retains the colorspace; the device keeps the +1 from
		// ColorSpaceCreateWithName until gpu_shutdown.
		layer->setColorspace(d.colorspace)
	}
	layer->retain() // layer() returns an autoreleased instance
	return layer
}

// metal_attach_layer hosts the CAMetalLayer in the platform's layer-backed
// NSView and sizes the drawable in physical pixels. This is the macOS
// equivalent of the D3D11 swapchain's CreateSwapChainForHwnd: the window shell
// hands over its view, the backend owns the layer.
metal_attach_layer :: proc(view: ^NS.View, d: ^Device, width_px, height_px: u32) -> ^CA.MetalLayer {
	if view == nil || d == nil {
		return nil
	}
	view->setWantsLayer(true)
	layer := metal_make_layer(d)
	if layer == nil {
		return nil
	}
	view->setLayer(layer)
	layer->setDrawableSize(CG.Size{f64(width_px), f64(height_px)})
	return layer
}

// GPU_Window is the per-window present state, mirroring the D3D11 swapchain
// handle: the layer itself plus the tracked physical size.
GPU_Window :: struct {
	layer:  ^CA.MetalLayer,
	width:  u32,
	height: u32,
	vsync:  bool,
}

// gpu_create_swapchain mirrors its D3D11 namesake: bind the (already attached)
// layer to this device and record its size.
gpu_create_swapchain :: proc(d: ^Device, layer: ^CA.MetalLayer, width, height: u32) -> (gw: ^GPU_Window, ok: bool) {
	if d == nil || layer == nil {
		return nil, false
	}
	layer->setDevice(d.device)
	// The backdrop copy reads the drawable, which a framebuffer-only layer
	// forbids. The host may have created this layer itself.
	layer->setFramebufferOnly(false)
	if d.colorspace != nil {
		// The host may have created the layer itself; make sure the present
		// surface carries the same primaries the shader writes for.
		layer->setColorspace(d.colorspace)
	}
	gw = new(GPU_Window)
	gw.layer = layer
	gw.width = width
	gw.height = height
	gw.vsync = true
	return gw, true
}

// gpu_resize: the drawable follows the layer's drawableSize; nothing to
// rebuild (no RTV, no ResizeBuffers five-step — §4.5.3 collapses here).
gpu_resize :: proc(d: ^Device, gw: ^GPU_Window, width, height: u32) -> bool {
	if gw == nil || gw.layer == nil {
		return false
	}
	// The backdrop copy is old-sized: drop its validity so the first frame at
	// the new size takes the tint fallback while metal_ensure_backdrop rebuilds.
	if d != nil && (gw.width != width || gw.height != height) {
		d.backdrop_valid = false
	}
	gw.width = width
	gw.height = height
	gw.layer->setDrawableSize(CG.Size{f64(width), f64(height)})
	return true
}

gpu_destroy_swapchain :: proc(d: ^Device, gw: ^GPU_Window) {
	if gw == nil {
		return
	}
	if d != nil && d.frame_active && d.frame_gw == gw {
		if d.frame_enc != nil {
			d.frame_enc->endEncoding()
		}
		if d.frame_cb != nil {
			// Commit without presenting: an uncommitted command buffer keeps
			// its drawable reserved (the layer would stall on nextDrawable).
			d.frame_cb->commit()
		}
		d.frame_active = false
		d.frame_enc = nil
		d.frame_cb = nil
		d.frame_drawable = nil
	}
	if gw.layer != nil {
		gw.layer->release()
	}
	free(gw)
}

// ui_metallib is the offline-compiled shader library. tools/build_shaders.sh
// (xcrun metal) produces it; #load embeds it exactly like the D3D11 .dxbc
// blobs, so the product never links the shader compiler (§7, D7).
@(private = "file")
ui_metallib := #load("../shaders/ui.metallib")

QUAD_VS :: "quad_vs"
QUAD_FS :: "quad_fs"

// metal_load_library wraps metallib bytes in a dispatch_data and hands them to
// newLibraryWithData. A nil destructor is DISPATCH_DATA_DESTRUCTOR_DEFAULT:
// libdispatch copies the bytes, so the read-only #load blob is safe to release
// the data immediately.
metal_load_library :: proc(d: ^Device, bytes: []u8) -> (lib: ^MTL.Library, ok: bool) {
	if d == nil || d.device == nil || len(bytes) == 0 {
		return nil, false
	}
	blob := CF.dispatch_data_create(raw_data(bytes), len(bytes), nil, nil)
	if blob == nil {
		return nil, false
	}
	defer {
		obj: CF.dispatch_object_t
		obj._ddata = blob
		CF.dispatch_release(obj)
	}
	lib, _ = d.device->newLibraryWithData(blob)
	return lib, lib != nil
}

metal_make_ui_library :: proc(d: ^Device) -> (lib: ^MTL.Library, ok: bool) {
	return metal_load_library(d, ui_metallib)
}

// metal_new_function resolves one entry point; the caller owns the function.
metal_new_function :: proc(lib: ^MTL.Library, name: string) -> ^MTL.Function {
	if lib == nil {
		return nil
	}
	ns_name := NS.String.alloc()->initWithOdinString(name)
	defer ns_name->release()
	return lib->newFunctionWithName(ns_name)
}

// metal_make_ui_pipeline builds the uber pipeline from the two ui.metal entry
// points: premultiplied source-over blending over sRGB-encoded values (the
// fragment end-encodes; §4.5.2 composite switch) on the plain UNORM drawable.
metal_make_ui_pipeline :: proc(d: ^Device, lib: ^MTL.Library) -> (pso: ^MTL.RenderPipelineState, ok: bool) {
	if d == nil || d.device == nil || lib == nil {
		return nil, false
	}
	vs := metal_new_function(lib, QUAD_VS)
	if vs == nil {
		return nil, false
	}
	defer vs->release()
	fs := metal_new_function(lib, QUAD_FS)
	if fs == nil {
		return nil, false
	}
	defer fs->release()

	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	defer desc->release()
	desc->setVertexFunction(vs)
	desc->setFragmentFunction(fs)
	ca := desc->colorAttachments()->objectAtIndexedSubscript(0)
	ca->setPixelFormat(UI_Pixel_Format)
	ca->setBlendingEnabled(true)
	ca->setSourceRGBBlendFactor(.One)
	ca->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	ca->setRgbBlendOperation(.Add)
	ca->setSourceAlphaBlendFactor(.One)
	ca->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
	ca->setAlphaBlendOperation(.Add)

	pso, _ = d.device->newRenderPipelineStateWithDescriptor(desc)
	return pso, pso != nil
}
