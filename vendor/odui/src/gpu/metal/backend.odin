package metal

import "core:math"

import "core:mem"

import NS  "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import odui_core "odui:core"
import odui_gpu "odui:gpu"
import odui_coretext "odui:text/coretext"
import odui_shape "odui:text/shape"

// §4.4 batch flush, §4.2 texture binding, §5.3 glyph residency and Gate 3.2's
// offscreen readback: the macOS half of the D3D11 backend, same names and same
// frozen upload ordering.

Window :: odui_core.Window

// Transform is the 64-byte Mat4 (16 f32, column-major) uploaded one-per-
// primitive in a second per-frame buffer (vertex buffer 2).
Transform :: odui_core.Mat4
#assert(size_of(Transform) == 64)

// Clip_Poly is the 272-byte exact clip region (count + sixteen screen-space
// half-planes), one per primitive in a third per-frame buffer. The vertex
// stage forwards its flat instance id so the fragment stage can index it.
Clip_Poly :: odui_core.Clip_Poly
#assert(size_of(Clip_Poly) == 272)

// Frame_Uniforms mirrors ui.metal's Frame_Uniforms (b0): physical viewport
// plus the presentation colorspace selector. extended_gamut != 0 tells the
// fragment shader to convert its final linear-sRGB color to linear Display-P3
// (the CAMetalLayer's tagged primaries); 0 leaves it sRGB, which is what the
// offscreen readback/golden path uses.
Frame_Uniforms :: struct {
	viewport_px:        [2]f32,
	extended_gamut:     u32,
	backdrop_available: u32, // 1 = fragment slot 8 holds the previous frame
}

// upload_atlas_if_dirty pushes the CPU shadow of every dirty slice into the
// R8Unorm array (§5.3). The generation guard mirrors the D3D11 backend.
@(private)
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
	dim := NS.UInteger(d.atlas.dim)
	for i in 0 ..< odui_gpu.ATLAS_SLICES {
		if !d.atlas.dirty[i] {
			continue
		}
		region := MTL.Region{origin = {0, 0, 0}, size = {dim, dim, 1}}
		d.glyph_atlas->replaceRegion_mipmapLevel_slice_withBytes_bytesPerRow_bytesPerImage(
			region, 0, NS.UInteger(i), raw_data(d.atlas.pixels[i]),
			dim, dim * dim,
		)
		d.atlas.dirty[i] = false
	}
	d.atlas_uploaded_gen = d.atlas.generation
}

// grow_capacity doubles `cap` from `min_cap` until it covers `needed`, capped
// at `max_cap` (mirrors the D3D11 grow path).
@(private)
grow_capacity :: proc(current, min_cap, needed, max_cap: int) -> int {
	cap := max(current, min_cap)
	for cap < needed && cap < max_cap {
		cap *= 2
	}
	return min(cap, max_cap)
}

// ensure_ring_buffers lazily allocates (or grows) the ring slot's instance,
// transform and clip buffers to cover `needed` primitives. Growth releases
// the old buffers immediately: a retired slot can still be read by an
// in-flight command buffer, and Metal gives no completion signal here, so the
// caller must not grow a slot whose previous flush is unsubmitted/unretired.
// flush_into is only called inside an open frame whose command buffer has not
// been committed, and slots rotate every flush, so by the time a slot is
// reused the previous submission has retired at drawable cadence. Returns
// false (leaving the slot untouched) on allocation failure; the caller then
// skips the flush rather than binding a stale slot.
@(private)
ensure_ring_buffers :: proc(d: ^Device, ring, needed: int) -> bool {
	want_clip := needed
	if needed <= d.instance_caps[ring] && d.instance_buffers[ring] != nil &&
	   d.transform_buffers[ring] != nil && want_clip <= d.clip_caps[ring] &&
	   d.clip_buffers[ring] != nil {
		return true
	}
	new_cap := grow_capacity(d.instance_caps[ring], INSTANCE_INITIAL_CAP, needed, INSTANCE_CAP)
	new_clip_cap := grow_capacity(d.clip_caps[ring], CLIP_INITIAL_CAP, want_clip, INSTANCE_CAP)

	new_buf := d.device->newBufferWithLength(NS.UInteger(new_cap * size_of(Instance)), {})
	if new_buf == nil {
		return false
	}
	new_xbuf := d.device->newBufferWithLength(NS.UInteger(new_cap * size_of(Transform)), {})
	if new_xbuf == nil {
		new_buf->release()
		return false
	}
	new_cbuf := d.device->newBufferWithLength(NS.UInteger(new_clip_cap * size_of(Clip_Poly)), {})
	if new_cbuf == nil {
		new_buf->release()
		new_xbuf->release()
		return false
	}
	if d.instance_buffers[ring] != nil {
		d.instance_buffers[ring]->release()
	}
	if d.transform_buffers[ring] != nil {
		d.transform_buffers[ring]->release()
	}
	if d.clip_buffers[ring] != nil {
		d.clip_buffers[ring]->release()
	}
	d.instance_buffers[ring] = new_buf
	d.transform_buffers[ring] = new_xbuf
	d.clip_buffers[ring] = new_cbuf
	d.instance_caps[ring] = new_cap
	d.clip_caps[ring] = new_clip_cap
	return true
}

// flush_into implements §4.4's frozen order: upload THIS segment now, draw it
// now, then advance the ring. One upload covers every recorded primitive; the
// batches only describe draw ranges inside it, and D17 binds the ring buffer
// once at offset 0 with baseInstance = draw_start.
@(private)
flush_into :: proc(d: ^Device, enc: ^MTL.RenderCommandEncoder, win: ^Window) {
	if win == nil || win.scene.prim_count == 0 {
		return
	}
	prims := win.scene.primitives[:win.scene.prim_count]
	ring := d.ring_index
	d.ring_index = (d.ring_index + 1) % INSTANCE_RING

	n := min(len(prims), INSTANCE_CAP)
	if !ensure_ring_buffers(d, ring, n) {
		return
	}
	buf := d.instance_buffers[ring]
	xbuf := d.transform_buffers[ring]
	cbuf := d.clip_buffers[ring]
	copy(mem.slice_ptr((^Instance)(buf->contents()), n), prims[:n])

	// §4.4 (transforms): one Mat4 per primitive, same ring slot. A short/nil
	// transforms slice (only possible if the extra arena alloc failed) falls
	// back to identity rather than uploading the ring's stale tail.
	xforms := mem.slice_ptr((^Transform)(xbuf->contents()), n)
	nx := min(n, len(win.scene.transforms))
	if nx > 0 {
		copy(xforms[:nx], ([]Transform)(win.scene.transforms)[:nx])
	}
	for i in nx ..< n {
		xforms[i] = odui_core.MAT4_IDENTITY
	}

	// §3.2 exact clip: one Clip_Poly per primitive in the same ring slot. A
	// short/nil slice (only possible when its arena allocation failed) zeroes
	// the tail so every primitive keeps the legacy clip_rect path instead of
	// reading a previous flush's stale half-planes.
	clips := mem.slice_ptr((^Clip_Poly)(cbuf->contents()), n)
	if len(win.scene.clip_polys) > 0 {
		nc := min(n, len(win.scene.clip_polys))
		copy(clips[:nc], ([]Clip_Poly)(win.scene.clip_polys)[:nc])
		for i in nc ..< n {
			clips[i].count = 0
		}
	} else {
		// Flat tree: invalidate only the count word. The stale planes are
		// never read when count == 0, so this avoids a 272-byte memset per
		// primitive on the common golden path.
		for i in 0 ..< n {
			clips[i].count = 0
		}
	}
	enc->setVertexBuffer_offset_atIndex(buf, 0, 0)
	enc->setVertexBuffer_offset_atIndex(xbuf, 0, 2)
	// Fragment buffer 0: flat-instance-indexed half-planes (VSOut.clip_index).
	enc->setFragmentBuffer(cbuf, 0, 0)
	upload_atlas_if_dirty(d)
	enc->setFragmentTexture(d.glyph_atlas, 0)

	draw_start: u32 = 0
	for b in win.scene.batches[:win.scene.batch_count] {
		count := b.instance_count
		if count == 0 {
			continue
		}
		// §4.4: never draw past what this upload wrote (the ring's tail is
		// stale; drawing it would render garbage).
		if draw_start + count > u32(n) {
			count = u32(n) - draw_start
		}
		if count == 0 {
			break
		}
		for i in 0 ..< int(b.ext_srv_count) {
			enc->setFragmentTexture((^MTL.Texture)(b.external_srvs[i]), NS.UInteger(2 + i))
		}
		enc->drawPrimitives_vertexStart_vertexCount_instanceCount_baseInstance(
			.Triangle, 0, 6, NS.UInteger(count), NS.UInteger(draw_start),
		)
		d.draw_calls += 1
		draw_start += count
	}
}

// ---------------------------------------------------------------- textures

// create_rgba_srv builds a premultiplied RGBA8 texture and returns it as an
// opaque handle (§4.1 External_RGBA). Per §4.1 the texel bytes are display
// (sRGB-encoded) values, so the view is RGBA8Unorm_sRGB and sampling decodes
// to linear — the D3D11 UNORM view is a known Windows-side drift.
create_rgba_srv :: proc(d: ^Device, w, h: int, pixels: []u8) -> rawptr {
	if d == nil || w <= 0 || h <= 0 || len(pixels) < w * h * 4 {
		return nil
	}
	desc := MTL.TextureDescriptor.alloc()->init()
	defer desc->release()
	desc->setTextureType(._2D)
	desc->setPixelFormat(.RGBA8Unorm_sRGB)
	desc->setWidth(NS.UInteger(w))
	desc->setHeight(NS.UInteger(h))
	desc->setMipmapLevelCount(1)
	desc->setUsage({.ShaderRead})
	desc->setStorageMode(.Shared)
	tex := d.device->newTextureWithDescriptor(desc)
	if tex == nil {
		return nil
	}
	region := MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(w), NS.UInteger(h), 1}}
	tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, raw_data(pixels), NS.UInteger(w * 4))
	return rawptr(tex)
}

// create_gray16_srv builds an R16_UNORM texture with a horizontal ramp plus a
// vertical gradient so window/level is visible without an external host (§4.1).
create_gray16_srv :: proc(d: ^Device, w, h: int) -> rawptr {
	if d == nil || w <= 0 || h <= 0 {
		return nil
	}
	pixels := make([]u16, w * h, context.temp_allocator)
	for y in 0 ..< h {
		for x in 0 ..< w {
			v := u16((x * 65535) / max(w - 1, 1))
			grad := u16((y * 20000) / max(h - 1, 1))
			pixels[y * w + x] = min(u16(65535), v / 2 + grad + 1000)
		}
	}
	desc := MTL.TextureDescriptor.alloc()->init()
	defer desc->release()
	desc->setTextureType(._2D)
	desc->setPixelFormat(.R16Unorm)
	desc->setWidth(NS.UInteger(w))
	desc->setHeight(NS.UInteger(h))
	desc->setMipmapLevelCount(1)
	desc->setUsage({.ShaderRead})
	desc->setStorageMode(.Shared)
	tex := d.device->newTextureWithDescriptor(desc)
	if tex == nil {
		return nil
	}
	region := MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(w), NS.UInteger(h), 1}}
	tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, raw_data(pixels), NS.UInteger(w * 2))
	return rawptr(tex)
}

// gpu_create_texture satisfies core's Render_Backend hook (§12 M9): RGBA8
// (premultiplied linear, non-sRGB view) or R16_UNORM Gray16, shared storage so
// gpu_update_texture can replace regions in place.
gpu_create_texture :: proc(user_data: rawptr, w, h: int, pixels: []u8, format: odui_core.Texture_Format) -> rawptr {
	d := (^Device)(user_data)
	bpp := format == .Gray16 ? 2 : 4
	if d == nil || w <= 0 || h <= 0 || len(pixels) < w * h * bpp {
		return nil
	}
	desc := MTL.TextureDescriptor.alloc()->init()
	defer desc->release()
	desc->setTextureType(._2D)
	desc->setPixelFormat(format == .Gray16 ? .R16Unorm : .RGBA8Unorm)
	desc->setWidth(NS.UInteger(w))
	desc->setHeight(NS.UInteger(h))
	desc->setMipmapLevelCount(1)
	desc->setUsage({.ShaderRead})
	desc->setStorageMode(.Shared)
	tex := d.device->newTextureWithDescriptor(desc)
	if tex == nil {
		return nil
	}
	region := MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(w), NS.UInteger(h), 1}}
	tex->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, raw_data(pixels), NS.UInteger(w * bpp))
	return rawptr(tex)
}

gpu_update_texture :: proc(user_data, tex: rawptr, w, h: int, pixels: []u8, format: odui_core.Texture_Format) -> bool {
	d := (^Device)(user_data)
	t := (^MTL.Texture)(tex)
	bpp := format == .Gray16 ? 2 : 4
	if d == nil || t == nil || w <= 0 || h <= 0 || len(pixels) < w * h * bpp {
		return false
	}
	region := MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(w), NS.UInteger(h), 1}}
	t->replaceRegion_mipmapLevel_withBytes_bytesPerRow(region, 0, raw_data(pixels), NS.UInteger(w * bpp))
	return true
}

release_srv :: proc(srv: rawptr) {
	if srv != nil {
		(^MTL.Texture)(srv)->release()
	}
}

// ---------------------------------------------------------------- glyphs

// font_system_ptr is set by the host so the device can rasterize glyphs (the
// Font_System is owned by App, not by the device).
font_system_ptr: rawptr

set_font_system :: proc(fs: ^odui_shape.Font_System) {
	font_system_ptr = fs
}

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

// native_backend_enabled reports whether the process selected CoreText for
// face/glyph/advance/metrics/raster (ODUI_TEXT_BACKEND=native on macOS).
@(private)
native_backend_enabled :: proc() -> bool {
	fs := (^odui_shape.Font_System)(font_system_ptr)
	return fs != nil && fs.backend_kind == .CoreText
}

// gpu_glyph_snap tells core to quarter-pixel snap glyph pens when the native
// text path is on: the atlas then holds four subpixel phases per glyph and the
// pen's fraction picks one (§19). stb mode keeps whole-pixel snapping so the
// pinned stb goldens stay byte-identical.
gpu_glyph_snap :: proc(user_data: rawptr) -> bool {
	return native_backend_enabled()
}

// prepare_native_glyph rasterizes one CoreText glyph from the run's descriptor.
// The descriptor came from CTLine, so hidden system faces keep their own ids.
@(private)
prepare_native_glyph :: proc(d: ^Device, g: ^odui_shape.Shaped_Glyph, f: ^odui_shape.Font, size_px: f32, phase: u8, key: odui_gpu.Glyph_Key) -> bool {
	face, fok := odui_coretext.face_for_descriptor(f.native_descriptor, size_px)
	if !fok {
		return false
	}
	r, rok := odui_coretext.rasterize(face, u16(g.glyph), int(phase), context.allocator)
	if !rok {
		return false
	}
	defer delete(r.pixels, context.allocator)
	// A blank glyph (space): the run carries its advance, the atlas gets no
	// entry, and the emit pass skips the quad.
	if r.w <= 0 || r.h <= 0 {
		g.uv_valid = false
		return true
	}
	gw := max(1, r.w)
	gh := max(1, r.h)
	slice, x, y, aok := odui_gpu.atlas_alloc(&d.atlas, size_px, gw, gh)
	if !aok {
		odui_gpu.atlas_flush_reencode(&d.atlas)
		slice, x, y, aok = odui_gpu.atlas_alloc(&d.atlas, size_px, gw, gh)
	}
	if !aok {
		d.atlas_thrash_epoch = d.atlas.generation
		return false
	}
	odui_gpu.atlas_blit(&d.atlas, slice, x, y, gw, gh, r.pixels)
	// CoreText baked the horizontal phase into the bitmap; subtract phase/4 so
	// frame.odin's (pen_q/4 + x_off) lands on the integer pixel.
	x_off := f32(r.left) - f32(phase) * 0.25
	y_off := f32(r.top)
	e := odui_gpu.Glyph_Entry {
		key = key, slice = u8(slice), x = x, y = y,
		w = u16(gw), h = u16(gh), last_used_frame = d.atlas.frame,
		has_metrics = true,
		x_off = x_off, y_off = y_off,
		ink_w = f32(gw), ink_h = f32(gh),
	}
	d.atlas.entries[key] = e
	g.x_off = x_off
	g.y_off = y_off
	g.ink_w = f32(gw)
	g.ink_h = f32(gh)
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
	// §5.3.4 retry path: a prepare already failed in this atlas epoch, so core
	// flushed the recorded primitives — everything resident is now
	// sacrificeable (those draws already consumed the old texture contents).
	// Grow-first (mirrors D3D11): doubling the texture is cheaper than
	// re-encoding every resident glyph under pressure.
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
	for i := 0; i < len(run.glyphs); i += 1 {
		g := &run.glyphs[i]
		// §19: the subpixel phase is the pen's horizontal fraction, quantized to
		// four positions (run-relative x; the text origin is a whole pixel for
		// the left-aligned text the goldens use).
		phase: u8 = 0
		if native_backend_enabled() {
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
			g.uv_valid = true
			continue
		}
		// §5.3.4: rasterize the coverage bitmap into the atlas. Synthetic fonts
		// (headless) have no bitmap; they are skipped.
		if fs == nil || int(g.font_id) >= fs.font_count {
			g.uv_valid = false
			continue
		}
		f := &fs.fonts[g.font_id]
		if f.kind == .Native {
			g.uv_valid = prepare_native_glyph(d, g, f, size_px, phase, key)
			continue
		}
		if f.kind != .Stb || f.info == nil {
			g.uv_valid = false
			continue
		}
		// §5.3 crispness: 2x-supersampled ink box, 1:1 draw rect; the linear
		// filter downsamples 2:1.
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
		g.uv = odui_gpu.atlas_uv(&d.atlas, &e)
		g.slice = e.slice
		g.uv_valid = true
	}
	return true
}

// gpu_prepare_icon makes one built-in symbol resident in the glyph atlas and
// returns its UV/slice (same miss protocol as gpu_prepare_glyphs).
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

// ---------------------------------------------------------------- readback

// Readback_Target lets Gate 3.2 capture a frame without changing the production
// path: arm it, render, and the backend's next flush renders offscreen and
// copies the pixels out.
Readback_Target :: struct {
	width, height: u32,
	pixels:        []u8, // RGBA8, allocated by the flush
	done:          bool,
}

readback_target: ^Readback_Target

begin_readback :: proc(target: ^Readback_Target) {
	readback_target = target
	target.done = false
	target.pixels = nil
}

// render_to_rgba_buffer renders the live scene into an offscreen
// BGRA8Unorm target (same format as the drawable after the §4.5.2 composite
// switch; the fragment end-encodes, so the bytes are the presented
// sRGB-encoded ones), reads it back and
// swizzles to RGBA8. Cleared with the demo colour, like the D3D11 path.
// UNVERIFIED on this Windows tree.
@(private)
render_to_rgba_buffer :: proc(d: ^Device, win: ^Window, width, height: u32) -> (pixels: []u8, ok: bool) {
	if d == nil || win == nil || width == 0 || height == 0 {
		return nil, false
	}
	desc := MTL.TextureDescriptor.alloc()->init()
	defer desc->release()
	desc->setTextureType(._2D)
	desc->setPixelFormat(.BGRA8Unorm)
	desc->setWidth(NS.UInteger(width))
	desc->setHeight(NS.UInteger(height))
	desc->setMipmapLevelCount(1)
	desc->setUsage({.RenderTarget, .ShaderRead})
	desc->setStorageMode(.Shared)
	tex := d.device->newTextureWithDescriptor(desc)
	if tex == nil {
		return nil, false
	}
	defer tex->release()

	cb := d.queue->commandBuffer()
	if cb == nil {
		return nil, false
	}
	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	color := rpd->colorAttachments()->objectAtIndexedSubscript(0)
	color->setTexture(tex)
	color->setLoadAction(.Clear)
	color->setStoreAction(.Store)
	// Encoded: the plain UNORM target stores the fragment's sRGB-encoded exit
	// bytes, so the render-pass clear (which bypasses the shader) applies the
	// same transfer. UNVERIFIED on this Windows tree.
	color->setClearColor(MTL.ClearColor{
		red   = f64(odui_gpu.srgb_encode(0.09)),
		green = f64(odui_gpu.srgb_encode(0.10)),
		blue  = f64(odui_gpu.srgb_encode(0.12)),
		alpha = 1.0,
	})
	enc := cb->renderCommandEncoderWithDescriptor(rpd)
	if enc == nil {
		return nil, false
	}
	enc->setRenderPipelineState(d.pipeline)
	enc->setFragmentSamplerState_atIndex(d.sampler, 0)
	enc->setFragmentTexture(d.glyph_atlas, 0)
	// Offscreen has no previous presented frame: bind the transparent dummy at
	// slot 8 and let the shader paint the tint fallback.
	if d.backdrop_dummy != nil {
		enc->setFragmentTexture(d.backdrop_dummy, 8)
	}
	frame := Frame_Uniforms{
		viewport_px    = {f32(width), f32(height)},
		// Readback keeps the sRGB working space so goldens/Gate 3.2 pixels are
		// unchanged regardless of the live layer's P3 tag.
		extended_gamut = 0,
		backdrop_available = 0,
		// flush_into zero-fills every clip entry it does not copy, so reads are
		// safe and transformed scenes clip exactly in offscreen readbacks too.
	}
	enc->setVertexBytes_length_atIndex(rawptr(&frame), size_of(Frame_Uniforms), 1)
	flush_into(d, enc, win)
	enc->endEncoding()
	cb->commit()
	cb->waitUntilCompleted()

	out := make([]u8, int(width) * int(height) * 4)
	region := MTL.Region{origin = {0, 0, 0}, size = {NS.UInteger(width), NS.UInteger(height), 1}}
	tex->getBytes_bytesPerRow_fromRegion_mipmapLevel(raw_data(out), NS.UInteger(width) * 4, region, 0)
	// Staging is BGRA8; the caller wants RGBA8.
	for i := 0; i < len(out); i += 4 {
		out[i], out[i + 2] = out[i + 2], out[i]
	}
	return out, true
}

// gpu_flush_batches is the Render_Backend entry point core calls inside the
// frame (§4.4). An armed readback captures offscreen; otherwise the batch is
// encoded into the active present frame.
gpu_flush_batches :: proc(user_data: rawptr, win: ^Window) {
	d := (^Device)(user_data)
	if d == nil || win == nil {
		return
	}
	// §5.3: the LRU clock must advance even when the host drives frames without
	// gpu_begin_frame (bench/golden).
	if win.frame_index != d.atlas_last_frame {
		d.atlas_last_frame = win.frame_index
		d.atlas.frame += 1
	}
	if t := readback_target; t != nil && !t.done {
		t.done = true
		readback_target = nil
		if px, ok := render_to_rgba_buffer(d, win, t.width, t.height); ok {
			t.pixels = px
		}
		return
	}
	gw := (^GPU_Window)(win.gpu_win)
	if gw != nil && d.frame_active && d.frame_gw == gw {
		flush_into(d, d.frame_enc, win)
	}
}
