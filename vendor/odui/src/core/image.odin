package odui_core

// §12 (M9): host textures and the `image` widget.
//
// Image is a texture the backend owns: created once through the window's
// backend hooks, refreshed in place with image_update, released with
// image_destroy. The pixel formats are the two the shader understands:
//   .RGBA8  - w*h*4 bytes, straight-alpha RGBA8 in *sRGB* space; the core
//             premultiplies in linear space before upload (external icons and
//             photos), so the texture holds premultiplied-linear bytes.
//   .Gray16 - w*h*2 little-endian 16-bit samples, windowed in the shader (§4.1).
// No mip chain is generated: images draw 1:1 or scaled by the sampler, which
// is what a viewport, a thumbnail or a probe needs.

Image :: struct {
	srv:    rawptr, // backend texture handle; nil = none
	width:  int,
	height: int,
	format: Texture_Format,
}

// image_create uploads `pixels` through the window backend's texture hook
// (textures belong to the device that draws the window). A nil backend
// (headless tests) or a short buffer returns the zero Image.
image_create :: proc(win: ^Window, width, height: int, format: Texture_Format, pixels: []u8) -> Image {
	if win == nil || win.backend == nil || win.backend.create_texture == nil {
		return {}
	}
	if width <= 0 || height <= 0 {
		return {}
	}
	bpp := format == .Gray16 ? 2 : 4
	if len(pixels) < width * height * bpp {
		return {}
	}
	srv := win.backend.create_texture(win.backend.user_data, width, height, pixels, format)
	if srv == nil {
		return {}
	}
	return Image{srv = srv, width = width, height = height, format = format}
}

// image_update replaces the whole texture in place.
image_update :: proc(win: ^Window, img: ^Image, pixels: []u8) -> bool {
	if win == nil || win.backend == nil || win.backend.update_texture == nil {
		return false
	}
	if img == nil || img.srv == nil {
		return false
	}
	bpp := img.format == .Gray16 ? 2 : 4
	if len(pixels) < img.width * img.height * bpp {
		return false
	}
	return win.backend.update_texture(win.backend.user_data, img.srv, img.width, img.height, pixels, img.format)
}

// image_destroy releases the texture. Safe on a zero Image; the handle is
// cleared so a second call is a no-op.
image_destroy :: proc(win: ^Window, img: ^Image) {
	if win == nil || win.backend == nil || img == nil || img.srv == nil {
		return
	}
	if win.backend.destroy_texture != nil {
		win.backend.destroy_texture(win.backend.user_data, img.srv)
	}
	img.srv = nil
	img.width = 0
	img.height = 0
}

// image draws `img` in `rect` (DIP, parent-relative). `fit` decides how the
// texture fills the rect: Stretch distorts, Contain letterboxes, Cover crops
// (clipped to the rect). The pixel size comes from the Image, so no separate
// ext_params bookkeeping is needed.
image :: proc(cx: ^Context, img: Image, rect: [4]f32, fit: Image_Fit = .Contain, loc := #caller_location) -> ^Box {
	if img.srv == nil || img.width <= 0 || img.height <= 0 {
		return nil
	}
	if rect[2] <= rect[0] || rect[3] <= rect[1] {
		return nil
	}
	flags := Box_Flags{.External_RGBA}
	if img.format == .Gray16 {
		flags = {.External_Gray16}
	}
	// ext_size drives the fit math; ext_params is the shader's window/level and
	// must stay the identity for a plain image draw (1.0 wide, centred at 0.5),
	// or a 512x512 Gray16 image would be windowed to black.
	params: [2]f32 = {0, 0}
	if img.format == .Gray16 {
		params = {1, 0.5}
	}
	b := box_from(cx, rect, {
		flags      = flags,
		ext_srv    = img.srv,
		ext_size   = {f32(img.width), f32(img.height)},
		ext_params = params,
		image_fit  = fit,
	}, loc)
	// A leaf: the image owns no children, so siblings stay siblings.
	pop_box(cx)
	return b
}

// image_premul_rgba8 converts straight-alpha sRGB RGBA8 bytes to the
// premultiplied-linear bytes the backend uploads: c_lin = srgb_to_linear(c) * a.
// Writing straight bytes and letting the GPU blend in sRGB space would darken
// every soft edge (§4.1/§4.3); this is the one portable CPU conversion. The
// destination may alias the source. Returns the number of bytes written.
image_premul_rgba8 :: proc(dst, src: []u8) -> int {
	n := min(len(dst), len(src)) / 4 * 4
	for i := 0; i < n; i += 4 {
		a := f32(src[i + 3]) / 255
		for c in 0 ..< 3 {
			lin := srgb_to_linear(f32(src[i + c]) / 255)
			v := lin * a
			dst[i + c] = u8(clamp(v, 0, 1) * 255 + 0.5)
		}
		dst[i + 3] = src[i + 3]
	}
	return n
}
