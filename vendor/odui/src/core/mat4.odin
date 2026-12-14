package odui_core

import "core:math"

// Mat4 is a 4x4 affine/projective transform in COLUMN-MAJOR order:
//
//	m[col * 4 + row]
//
// This is the layout a GPU expects for `float4x4` (Metal/MSL) and for the
// transposed `mul(row_vector, matrix)` form used by the HLSL vertex stage, so
// Scene.transforms can be uploaded/read as 16 floats with no repacking.
//
// Translation lives in m[12], m[13], m[14]. Mat4 fields on Box/Box_Options
// treat those translation components as DIP and are converted to physical px
// once in push_box; rotation and scale are unitless.
//
// The zero value is NOT the identity. A zero matrix means "no transform" and
// is treated as identity everywhere (flag .Transform_3D is set only when a
// non-zero local matrix was supplied), so boxes that never ask for a transform
// are byte-identical to the pre-transform build.
Mat4 :: [16]f32

MAT4_IDENTITY :: Mat4{
	1, 0, 0, 0,
	0, 1, 0, 0,
	0, 0, 1, 0,
	0, 0, 0, 1,
}

MAT4_ZERO :: Mat4{}

mat4_identity :: #force_inline proc() -> Mat4 {
	return MAT4_IDENTITY
}

mat4_zero :: #force_inline proc() -> Mat4 {
	return MAT4_ZERO
}

mat4_is_zero :: #force_inline proc(m: Mat4) -> bool {
	return m == MAT4_ZERO
}

// mat4_is_identity answers whether m is the identity within eps. A zero matrix
// is NOT identity here (callers that accept "unset" use mat4_is_zero).
mat4_is_identity :: proc(m: Mat4, eps: f32 = 1e-6) -> bool {
	for i in 0 ..< 16 {
		want: f32 = (i % 5 == 0) ? 1 : 0
		if abs(m[i] - want) > eps {
			return false
		}
	}
	return true
}

mat4_equal :: proc(a, b: Mat4, eps: f32 = 1e-6) -> bool {
	for i in 0 ..< 16 {
		if abs(a[i] - b[i]) > eps {
			return false
		}
	}
	return true
}

// mat4_compose returns a * b: b is applied to a point first, then a. This is
// the natural parent * local order for building world matrices.
mat4_compose :: proc(a, b: Mat4) -> Mat4 {
	c: Mat4
	for col in 0 ..< 4 {
		for row in 0 ..< 4 {
			s: f32 = 0
			for k in 0 ..< 4 {
				s += a[k * 4 + row] * b[col * 4 + k]
			}
			c[col * 4 + row] = s
		}
	}
	return c
}

mat4_mul :: #force_inline proc(a, b: Mat4) -> Mat4 {
	return mat4_compose(a, b)
}

mat4_translate :: proc(x, y: f32, z: f32 = 0) -> Mat4 {
	m := MAT4_IDENTITY
	m[12] = x
	m[13] = y
	m[14] = z
	return m
}

mat4_scale :: proc(x, y: f32, z: f32 = 1) -> Mat4 {
	m := MAT4_IDENTITY
	m[0] = x
	m[5] = y
	m[10] = z
	return m
}

mat4_rotate_x :: proc(rad: f32) -> Mat4 {
	c := math.cos(rad)
	s := math.sin(rad)
	m := MAT4_IDENTITY
	m[5] = c
	m[6] = s
	m[9] = -s
	m[10] = c
	return m
}

mat4_rotate_y :: proc(rad: f32) -> Mat4 {
	c := math.cos(rad)
	s := math.sin(rad)
	m := MAT4_IDENTITY
	m[0] = c
	m[2] = -s
	m[8] = s
	m[10] = c
	return m
}

mat4_rotate_z :: proc(rad: f32) -> Mat4 {
	c := math.cos(rad)
	s := math.sin(rad)
	m := MAT4_IDENTITY
	m[0] = c
	m[1] = s
	m[4] = -s
	m[5] = c
	return m
}

// mat4_perspective is the standard right-handed, look-down-(-Z) clip-space
// projection (the OpenGL/D3D convention: near maps to -w/z=0, far to +w).
// Points live at z=0 before transforms, so pair it with a negative Z translate:
//
//	P := mat4_compose(mat4_perspective(fov, aspect, near, far), mat4_translate(0, 0, -dist))
//
// The vertex stage divides by w, so keep w > 0 for UI quads.
mat4_perspective :: proc(fov_y_rad, aspect, near, far: f32) -> Mat4 {
	f := 1 / math.tan(fov_y_rad * 0.5)
	m: Mat4
	m[0] = f / max(aspect, 1e-6)
	m[5] = f
	m[10] = far / (near - far)
	m[11] = -1
	m[14] = (far * near) / (near - far)
	return m
}

// mat4_perspective_ui is the UI-space perspective factor for transforms that
// already operate on physical screen pixels: w = 1 + z/distance. It is not the
// camera/clip projection above; the vertex stage applies (x/w, y/w) directly
// and then maps the result to clip space.
mat4_perspective_ui :: proc(distance: f32) -> Mat4 {
	m := mat4_identity()
	m[11] = 1 / max(distance, 1.0)
	return m
}

// mat4_transform_vec4 multiplies m by the column vector v (no divide).
mat4_transform_vec4 :: proc(m: Mat4, v: [4]f32) -> [4]f32 {
	out: [4]f32
	for row in 0 ..< 4 {
		out[row] = m[0 * 4 + row] * v[0] + m[1 * 4 + row] * v[1] +
		           m[2 * 4 + row] * v[2] + m[3 * 4 + row] * v[3]
	}
	return out
}

// mat4_transform_point maps a 2D point at z=0 and performs the homogeneous
// divide (w=1 for affine matrices). Returns false when w is ~0 so callers can
// reject behind-camera points instead of dividing by zero.
mat4_transform_point :: proc(m: Mat4, p: [2]f32) -> (out: [2]f32, ok: bool) {
	v := mat4_transform_vec4(m, {p[0], p[1], 0, 1})
	if abs(v[3]) < 1e-9 {
		return p, false
	}
	inv := 1 / v[3]
	return {v[0] * inv, v[1] * inv}, true
}

// mat4_about applies m around an absolute pivot (physical px): T(p) * m * T(-p).
// This is the per-box local matrix shape: rotation/scale/skew pivot on the
// box's transform_origin instead of the world origin.
mat4_about :: proc(pivot: [2]f32, m: Mat4) -> Mat4 {
	return mat4_compose(
		mat4_compose(mat4_translate(pivot[0], pivot[1], 0), m),
		mat4_translate(-pivot[0], -pivot[1], 0),
	)
}

// mat4_dip_translation converts the translation column from DIP to physical px.
// Rotation/scale/perspective entries are unitless and stay untouched.
mat4_dip_translation :: proc(m: Mat4, dpi_scale: f32) -> Mat4 {
	out := m
	out[12] *= dpi_scale
	out[13] *= dpi_scale
	return out
}

// mat4_inverse is the general 4x4 inverse (Gauss-Jordan). It handles the
// projective matrices transforms can produce; callers reject a singular matrix.
// The layout is column-major, matching mat4_transform_vec4.
mat4_inverse :: proc(m: Mat4) -> (inv: Mat4, ok: bool) {
	a: [4][8]f32
	for c in 0 ..< 4 {
		for r in 0 ..< 4 {
			a[c][r] = m[c * 4 + r]
			a[c][4 + r] = r == c ? 1 : 0
		}
	}
	for col in 0 ..< 4 {
		pivot := col
		for r in col + 1 ..< 4 {
			if abs(a[r][col]) > abs(a[pivot][col]) {
				pivot = r
			}
		}
		if abs(a[pivot][col]) < 1e-8 {
			return {}, false
		}
		if pivot != col {
			a[col], a[pivot] = a[pivot], a[col]
		}
		d := a[col][col]
		for j in 0 ..< 8 {
			a[col][j] /= d
		}
		for r in 0 ..< 4 {
			if r == col {
				continue
			}
			f := a[r][col]
			if f == 0 {
				continue
			}
			for j in 0 ..< 8 {
				a[r][j] -= f * a[col][j]
			}
		}
	}
	for c in 0 ..< 4 {
		for r in 0 ..< 4 {
			inv[c * 4 + r] = a[c][4 + r]
		}
	}
	return inv, true
}

// mat4_inverse_affine inverts a matrix whose last row is (0,0,0,1) (translate,
// rotate, scale, shear). It returns false for projective matrices.
mat4_inverse_affine :: proc(m: Mat4) -> (inv: Mat4, ok: bool) {
	if abs(m[3]) > 1e-6 || abs(m[7]) > 1e-6 || abs(m[11]) > 1e-6 || abs(m[15] - 1) > 1e-6 {
		return MAT4_IDENTITY, false
	}
	// Row-major upper 3x3 of the column-major storage.
	a := m[0]; b := m[4]; c := m[8]
	d := m[1]; e := m[5]; f := m[9]
	g := m[2]; h := m[6]; i := m[10]
	det := a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
	if abs(det) < 1e-12 {
		return MAT4_IDENTITY, false
	}
	id := 1 / det
	// Inverse of the row-major [a b c; d e f; g h i], then stored column-major.
	ia := (e * i - f * h) * id
	ib := (c * h - b * i) * id
	ic := (b * f - c * e) * id
	id_ := (f * g - d * i) * id
	ie := (a * i - c * g) * id
	if_ := (c * d - a * f) * id
	ig := (d * h - e * g) * id
	ih := (b * g - a * h) * id
	ii := (a * e - b * d) * id

	inv = MAT4_IDENTITY
	inv[0] = ia; inv[4] = ib; inv[8] = ic
	inv[1] = id_; inv[5] = ie; inv[9] = if_
	inv[2] = ig; inv[6] = ih; inv[10] = ii
	// t' = -R^-1 * t
	tx := m[12]; ty := m[13]; tz := m[14]
	inv[12] = -(ia * tx + ib * ty + ic * tz)
	inv[13] = -(id_ * tx + ie * ty + if_ * tz)
	inv[14] = -(ig * tx + ih * ty + ii * tz)
	return inv, true
}
