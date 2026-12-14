package metal

import NS  "core:sys/darwin/Foundation"

import odui_core "odui:core"
import odui_gpu "odui:gpu"
import CA  "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

// M1/M2 frame path: begin a clear pass into the next drawable, encode batches
// through gpu_flush_batches, present on gpu_present. render_clear_offscreen
// stays as the standalone clear/readback probe helper.

// render_pass_clear encodes one render pass that loads .Clear and returns the
// encoder for the caller to finish. The descriptor is autoreleased, so it is
// never released here; the caller's per-frame autorelease pool owns it.
@(private = "file")
render_pass_clear :: proc(cb: ^MTL.CommandBuffer, texture: ^MTL.Texture, clear: [4]f32) -> ^MTL.RenderCommandEncoder {
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	color := rpd->colorAttachments()->objectAtIndexedSubscript(0)
	color->setTexture(texture)
	color->setLoadAction(.Clear)
	color->setStoreAction(.Store)
	color->setClearColor(MTL.ClearColor{
		red   = f64(clear[0]),
		green = f64(clear[1]),
		blue  = f64(clear[2]),
		alpha = f64(clear[3]),
	})
	return cb->renderCommandEncoderWithDescriptor(rpd)
}

// metal_ensure_backdrop makes the device's backdrop copy match the drawable
// size and reports whether it already holds a previous presented frame.
// A fresh allocation is not valid yet (nothing has been blitted into it).
@(private = "file")
metal_ensure_backdrop :: proc(d: ^Device, w, h: u32) -> bool {
	if d == nil || d.device == nil || w == 0 || h == 0 {
		return false
	}
	if d.backdrop != nil && d.backdrop_w == w && d.backdrop_h == h {
		return d.backdrop_valid
	}
	if d.backdrop != nil {
		d.backdrop->release()
		d.backdrop = nil
	}
	d.backdrop_w = 0
	d.backdrop_h = 0
	d.backdrop_valid = false

	desc := MTL.TextureDescriptor.alloc()->init()
	defer desc->release()
	desc->setTextureType(._2D)
	// §4.5.2 composite switch: presented bytes are sRGB-encoded (the fragment
	// end-encodes now), so this copy keeps an explicit sRGB view — the sample
	// must decode back to linear for the tint/blur math. UNVERIFIED on this
	// Windows tree.
	desc->setPixelFormat(.BGRA8Unorm_sRGB)
	desc->setWidth(NS.UInteger(w))
	desc->setHeight(NS.UInteger(h))
	desc->setMipmapLevelCount(1)
	desc->setUsage({.ShaderRead})
	desc->setStorageMode(.Private) // GPU-only: blit destination + shader read
	d.backdrop = d.device->newTextureWithDescriptor(desc)
	if d.backdrop == nil {
		return false
	}
	d.backdrop_w = w
	d.backdrop_h = h
	return false
}

// gpu_begin_frame grabs the next drawable, starts the clear pass and binds the
// uber pipeline, sampler, glyph atlas and viewport constants. Batches are then
// encoded in place by gpu_flush_batches (§4.4: never deferred to frame end).
gpu_begin_frame :: proc(d: ^Device, gw: ^GPU_Window, clear: [4]f32) {
	if d == nil || gw == nil || gw.layer == nil || d.pipeline == nil {
		return
	}
	// §5.3: advance the atlas frame clock (the LRU stamps depend on it).
	d.atlas.frame += 1
	if d.atlas.frame % 300 == 0 {
		_ = odui_gpu.atlas_evict_stale(&d.atlas, 300)
	}

	// The render-pass clear bypasses the fragment shader's end-encode, so
	// apply the same transfer here: linear sRGB (converted to linear P3 first
	// when the layer is P3-tagged) encoded exactly like quad_fs exits, since
	// the plain UNORM drawable stores raw bytes. Alpha is never encoded.
	// UNVERIFIED on this Windows tree.
	clear_c := clear
	if d.extended_gamut {
		clear_c = odui_core.color_srgb_to_p3_linear(clear[0], clear[1], clear[2], clear[3])
	}
	clear_c = {odui_gpu.srgb_encode(clear_c[0]), odui_gpu.srgb_encode(clear_c[1]),
	           odui_gpu.srgb_encode(clear_c[2]), clear_c[3]}

	drawable := gw.layer->nextDrawable()
	if drawable == nil {
		return
	}
	cb := d.queue->commandBuffer()
	if cb == nil {
		return
	}
	enc := render_pass_clear(cb, drawable->texture(), clear_c)
	if enc == nil {
		return
	}
	enc->setRenderPipelineState(d.pipeline)
	enc->setFragmentSamplerState_atIndex(d.sampler, 0)
	enc->setFragmentTexture(d.glyph_atlas, 0)
	// Slot 8: the previous presented frame (or the transparent dummy until the
	// first blit/resize). The live drawable is never sampled.
	backdrop_ready := metal_ensure_backdrop(d, gw.width, gw.height)
	if backdrop_ready {
		enc->setFragmentTexture(d.backdrop, 8)
	} else if d.backdrop_dummy != nil {
		enc->setFragmentTexture(d.backdrop_dummy, 8)
	}
	frame := Frame_Uniforms{
		viewport_px    = {f32(gw.width), f32(gw.height)},
		// One conversion per fragment, at shader exit: primitives stay in the
		// canonical linear-sRGB space (so rebuilds/presents never re-convert),
		// and the Display-P3 layer displays the converted color.
		extended_gamut = d.extended_gamut ? u32(1) : u32(0),
		backdrop_available = backdrop_ready ? u32(1) : u32(0),
		// The clip buffer is always bound for the live pass (flush_into
		// zero-fills every entry it did not copy), so the fragment may always
		// read it; a count of 0 still takes the legacy clip_rect path. The
		// scene itself is not visible here, so this cannot narrow the flag.
	}
	enc->setVertexBytes_length_atIndex(rawptr(&frame), size_of(Frame_Uniforms), 1)

	d.frame_gw = gw
	d.frame_cb = cb
	d.frame_enc = enc
	d.frame_drawable = drawable
	d.frame_active = true
	d.draw_calls = 0
}

// gpu_present closes the encoder, presents the drawable and commits. Metal has
// no device-lost state, so `lost` is always false.
gpu_present :: proc(d: ^Device, gw: ^GPU_Window, vsync: bool) -> (ok: bool, device_lost: bool) {
	if d == nil || !d.frame_active || d.frame_gw != gw {
		return false, false
	}
	_ = vsync // CAMetalLayer presents on the display's cadence
	d.frame_enc->endEncoding()

	// Keep the just-rendered drawable for the NEXT frame's Backdrop_Blur. The
	// blit runs after the render pass on the same command buffer, so sample
	// ordering is safe and we never read the drawable being presented.
	if d.backdrop != nil && d.frame_drawable != nil {
		tex := d.frame_drawable->texture()
		if tex != nil &&
		   u32(tex->width()) == d.backdrop_w && u32(tex->height()) == d.backdrop_h {
			if blit := d.frame_cb->blitCommandEncoder(); blit != nil {
				blit->copyFromTexture_toTexture(tex, d.backdrop)
				blit->endEncoding()
				d.backdrop_valid = true
			}
		}
	}

	d.frame_cb->presentDrawable(d.frame_drawable)
	d.frame_cb->commit()
	d.frame_active = false
	d.frame_enc = nil
	d.frame_cb = nil
	d.frame_drawable = nil
	return true, false
}

// gpu_begin_present_clear is the M1 one-shot frame: clear and present.
gpu_begin_present_clear :: proc(d: ^Device, gw: ^GPU_Window, clear: [4]f32) -> bool {
	gpu_begin_frame(d, gw, clear)
	ok, _ := gpu_present(d, gw, true)
	return ok
}

// render_clear_offscreen clears an offscreen RGBA8Unorm texture and reads the
// bytes back (the M1 clear proof, still used by the staging probe).
render_clear_offscreen :: proc(d: ^Device, width, height: u32, clear: [4]f32) -> []u8 {
	desc := MTL.TextureDescriptor.alloc()->init()
	defer desc->release()
	desc->setTextureType(._2D)
	desc->setPixelFormat(.RGBA8Unorm)
	desc->setWidth(NS.UInteger(width))
	desc->setHeight(NS.UInteger(height))
	desc->setUsage({.RenderTarget, .ShaderRead})
	desc->setStorageMode(.Shared) // getBytes needs CPU-visible storage
	texture := d.device->newTextureWithDescriptor(desc)
	if texture == nil {
		return nil
	}
	defer texture->release()

	cb := d.queue->commandBuffer()
	if cb == nil {
		return nil
	}
	enc := render_pass_clear(cb, texture, clear)
	if enc == nil {
		return nil
	}
	enc->endEncoding()
	cb->commit()
	cb->waitUntilCompleted()

	out := make([]u8, int(width) * int(height) * 4)
	region := MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(width), NS.UInteger(height), 1}}
	texture->getBytes_bytesPerRow_bytesPerImage_fromRegion_mipmapLevel_slice(
		raw_data(out), NS.UInteger(width) * 4, 0, region, 0, 0,
	)
	return out
}
