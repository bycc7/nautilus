package odui_i18n

// Pseudo-locales make layout problems visible before a real translation
// exists. en-XA accents ASCII letters, brackets the result and adds about a
// third more runes; ar-XB wraps the source in right-to-left embedding marks so
// bidi plumbing can be tested without an Arabic catalog. Both are pure
// functions of the source and the caller's buffer.

import "core:unicode/utf8"

@(private="file")
put_rune :: proc(o: ^Out, r: rune) {
	bytes, n := utf8.encode_rune(r)
	for i in 0..<n {
		put_byte(o, bytes[i])
	}
}

// accent_rune maps ASCII letters to a nearby accented letter. Non-letters
// (spaces, digits, punctuation and existing non-ASCII) pass through unchanged,
// so formatting results stay recognizable while their byte length grows.
@(private="file")
accent_rune :: proc(r: rune) -> rune {
	switch r {
	case 'a':
		return 'á'
	case 'b':
		return 'ḃ'
	case 'c':
		return 'ç'
	case 'd':
		return 'ð'
	case 'e':
		return 'é'
	case 'f':
		return 'ƒ'
	case 'g':
		return 'ĝ'
	case 'h':
		return 'ĥ'
	case 'i':
		return 'í'
	case 'j':
		return 'ĵ'
	case 'k':
		return 'ķ'
	case 'l':
		return 'ļ'
	case 'm':
		return 'ɱ'
	case 'n':
		return 'ñ'
	case 'o':
		return 'ó'
	case 'p':
		return 'þ'
	case 'q':
		return 'ǫ'
	case 'r':
		return 'ŕ'
	case 's':
		return 'š'
	case 't':
		return 'ţ'
	case 'u':
		return 'ú'
	case 'v':
		return 'ṽ'
	case 'w':
		return 'ŵ'
	case 'x':
		return 'ẋ'
	case 'y':
		return 'ý'
	case 'z':
		return 'ž'
	case 'A':
		return 'Á'
	case 'B':
		return 'Ḃ'
	case 'C':
		return 'Ç'
	case 'D':
		return 'Ð'
	case 'E':
		return 'É'
	case 'F':
		return 'Ƒ'
	case 'G':
		return 'Ĝ'
	case 'H':
		return 'Ĥ'
	case 'I':
		return 'Í'
	case 'J':
		return 'Ĵ'
	case 'K':
		return 'Ķ'
	case 'L':
		return 'Ļ'
	case 'M':
		return 'Ṁ'
	case 'N':
		return 'Ñ'
	case 'O':
		return 'Ó'
	case 'P':
		return 'Þ'
	case 'Q':
		return 'Ǫ'
	case 'R':
		return 'Ŕ'
	case 'S':
		return 'Š'
	case 'T':
		return 'Ţ'
	case 'U':
		return 'Ú'
	case 'V':
		return 'Ṽ'
	case 'W':
		return 'Ŵ'
	case 'X':
		return 'Ẋ'
	case 'Y':
		return 'Ý'
	case 'Z':
		return 'Ž'
	}
	return r
}

// pseudo_expand is the en-XA transform: "[", accented source, one middle dot
// per three source runes, "]". The padding is what makes missing truncation
// and wrapping obvious.
pseudo_expand :: proc(src: string, buf: []u8) -> string {
	o := Out{buf = buf}
	put_byte(&o, '[')
	i := 0
	for i < len(src) {
		r, size := utf8.decode_rune_in_string(src[i:])
		put_rune(&o, accent_rune(r))
		i += size
	}
	runes := utf8.rune_count_in_string(src)
	for _ in 0..<(runes / 3) {
		put_rune(&o, '·')
	}
	put_byte(&o, ']')
	return string(o.buf[:o.n])
}

// pseudo_bidi is the ar-XB transform: U+202B RIGHT-TO-LEFT EMBEDDING, the
// source, then U+202C POP DIRECTIONAL FORMATTING. The marks are invisible; the
// gallery's note tells the viewer what is being exercised.
pseudo_bidi :: proc(src: string, buf: []u8) -> string {
	o := Out{buf = buf}
	put_rune(&o, rune(0x202B))
	put_bytes(&o, src)
	put_rune(&o, rune(0x202C))
	return string(o.buf[:o.n])
}
