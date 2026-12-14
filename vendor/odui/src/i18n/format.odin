package odui_i18n

// Deterministic formatters. Each formatter owns no state and allocates
// nothing: it writes into the caller's slice and returns that prefix. Digits
// are converted with core:strconv's buffer procedures, so even the float path
// stays on the stack.

import "core:strconv"
import "core:strings"

Out :: struct {
	buf:  []u8,
	n:    int,
	zero: rune, // locale digit zero; 0 = ASCII digits
}

put_bytes :: proc(o: ^Out, s: string) {
	if o.n >= len(o.buf) {
		return
	}
	o.n += copy(o.buf[o.n:], s)
}

put_byte :: proc(o: ^Out, b: u8) {
	if o.n < len(o.buf) {
		o.buf[o.n] = b
		o.n += 1
	}
}

// put_digit writes one ASCII digit in the locale's numbering system.
@(private="file")
put_digit :: proc(o: ^Out, ascii: u8) {
	if o.zero == 0 {
		put_byte(o, ascii)
		return
	}
	r := o.zero + rune(ascii - '0')
	if r < 0x80 {
		put_byte(o, u8(r))
		return
	}
	if r < 0x800 {
		put_byte(o, 0xC0 | u8(r >> 6))
		put_byte(o, 0x80 | u8(r & 0x3F))
		return
	}
	if r < 0x10000 {
		put_byte(o, 0xE0 | u8(r >> 12))
		put_byte(o, 0x80 | u8((r >> 6) & 0x3F))
		put_byte(o, 0x80 | u8(r & 0x3F))
		return
	}
	put_byte(o, 0xF0 | u8(r >> 18))
	put_byte(o, 0x80 | u8((r >> 12) & 0x3F))
	put_byte(o, 0x80 | u8((r >> 6) & 0x3F))
	put_byte(o, 0x80 | u8(r & 0x3F))
}

@(private="file")
put_padded :: proc(o: ^Out, value: int, width: int) {
	v := value
	if v < 0 {
		put_byte(o, '-')
		v = -v
	}
	tmp: [24]u8
	s := strconv.write_int(tmp[:], i64(v), 10)
	if len(s) < width {
		for _ in 0..<(width - len(s)) {
			put_digit(o, '0')
		}
	}
	for i := 0; i < len(s); i += 1 {
		put_digit(o, s[i])
	}
}

@(private="file")
minus_for :: proc(loc: ^Locale) -> string {
	if loc != nil && loc.minus != "" {
		return loc.minus
	}
	return "-"
}

@(private="file")
effective_locale :: proc(loc: ^Locale) -> ^Locale {
	if loc != nil {
		return loc
	}
	return &LOCALES[0]
}

@(private="file")
out_for :: proc(loc: ^Locale, buf: []u8) -> Out {
	o := Out{buf = buf}
	if loc != nil {
		o.zero = loc.digit_zero
	}
	return o
}

@(private="file")
decimal_for :: proc(loc: ^Locale) -> string {
	if loc != nil && loc.decimal_sep != "" {
		return loc.decimal_sep
	}
	return "."
}

// write_grouped splits only the integer digits; the caller appends the
// fraction. Indian grouping puts the last three digits in one group and then
// pairs (1,23,45,678), matching the gallery's hi-IN sample.
@(private="file")
write_grouped :: proc(o: ^Out, digits: string, grouping: Grouping, sep: string) {
	n := len(digits)
	for i in 0..<n {
		if i > 0 && len(sep) > 0 {
			rem := n - i
			group := false
			switch grouping {
			case .Western:
				group = rem % 3 == 0
			case .Indian:
				group = rem == 3 || (rem > 3 && (rem - 3) % 2 == 0)
			case .None:
			}
			if group {
				put_bytes(o, sep)
			}
		}
		put_digit(o, digits[i])
	}
}

// write_number_text accepts strconv's ASCII spelling ("-1234.50", "NaN") and
// inserts the locale separators. Signs are stripped and rewritten so a locale
// can supply its own minus.
@(private="file")
write_number_text :: proc(o: ^Out, loc: ^Locale, text: string) {
	s := text
	negative := false
	if len(s) > 0 && s[0] == '-' {
		negative = true
		s = s[1:]
	} else if len(s) > 0 && s[0] == '+' {
		s = s[1:]
	}
	if len(s) == 0 || s[0] < '0' || s[0] > '9' {
		if negative {
			put_bytes(o, minus_for(loc))
		}
		put_bytes(o, s)
		return
	}
	int_part := s
	frac := ""
	if dot := strings.index_byte(s, '.'); dot >= 0 {
		int_part = s[:dot]
		frac = s[dot+1:]
	}
	if negative {
		put_bytes(o, minus_for(loc))
	}
	grouping := Grouping.Western
	group_sep := ","
	if loc != nil {
		grouping = loc.grouping
		group_sep = loc.group_sep
	}
	write_grouped(o, int_part, grouping, group_sep)
	if len(frac) > 0 {
		put_bytes(o, decimal_for(loc))
		for i := 0; i < len(frac); i += 1 {
			put_digit(o, frac[i])
		}
	}
}

// format_number renders value with exactly `decimals` fraction digits. The
// rounding comes from strconv's fixed formatter, so it is the same on every
// platform, and grouping/decimal separators come from the locale.
format_number :: proc(loc: ^Locale, value: f64, decimals: int, buf: []u8) -> string {
	o := out_for(loc, buf)
	d := clamp(decimals, 0, 9)
	tmp: [384]u8
	s := strconv.write_float(tmp[:], value, 'f', d, 64, {})
	write_number_text(&o, loc, s)
	return string(o.buf[:o.n])
}

format_int :: proc(loc: ^Locale, value: i64, buf: []u8) -> string {
	o := out_for(loc, buf)
	tmp: [32]u8
	s := strconv.write_int(tmp[:], value, 10)
	write_number_text(&o, loc, s)
	return string(o.buf[:o.n])
}

// format_percent takes a fraction (0.26 -> "26%", de-DE -> "26 %"). The
// percent-space choice is a locale flag, not a post-processing step.
format_percent :: proc(loc: ^Locale, fraction: f64, decimals: int, buf: []u8) -> string {
	o := out_for(loc, buf)
	d := clamp(decimals, 0, 9)
	tmp: [384]u8
	s := strconv.write_float(tmp[:], fraction * 100.0, 'f', d, 64, {})
	write_number_text(&o, loc, s)
	if loc != nil && loc.percent_space {
		put_byte(&o, ' ')
	}
	sign := "%"
	if loc != nil && loc.percent_sign != "" {
		sign = loc.percent_sign
	}
	put_bytes(&o, sign)
	return string(o.buf[:o.n])
}

// weekday_of returns the weekday for a civil date. The algorithm is Zeller's
// congruence laid out for weeks starting on Sunday; 2026-11-26 is a Thursday.
weekday_of :: proc(year, month, day: int) -> Weekday {
	y := year
	m := clamp(month, 1, 12)
	d := clamp(day, 1, 31)
	t := [12]int{0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4}
	if m < 3 {
		y -= 1
	}
	w := (y + y/4 - y/100 + y/400 + t[m - 1] + d) % 7
	if w < 0 {
		w += 7
	}
	return Weekday(w)
}

@(private="file")
write_date_pattern :: proc(o: ^Out, loc: ^Locale, pattern: string, year, month, day: int, weekday: Weekday) {
	m := clamp(month, 1, 12)
	d := clamp(day, 1, 31)
	w := int(weekday)
	if w < 0 || w > 6 {
		w = 0
	}
	i := 0
	for i < len(pattern) {
		if pattern[i] == '{' {
			end := i + 1
			for end < len(pattern) && pattern[end] != '}' {
				end += 1
			}
			if end < len(pattern) {
				token := pattern[i + 1:end]
				switch token {
				case "Y":
					put_padded(o, year, 4)
				case "YY":
					put_padded(o, year % 100, 2)
				case "M":
					put_bytes(o, loc.months[m - 1])
				case "Ms":
					put_bytes(o, loc.months_short[m - 1])
				case "Mo":
					put_padded(o, m, 2)
				case "D":
					put_padded(o, d, 1)
				case "Do":
					put_padded(o, d, 2)
				case "Wd":
					put_bytes(o, weekday_name(loc, Weekday(w)))
				case "Ws":
					put_bytes(o, weekday_short_name(loc, Weekday(w)))
				case:
					put_byte(o, '{')
					put_bytes(o, token)
					put_byte(o, '}')
				}
				i = end + 1
				continue
			}
		}
		put_byte(o, pattern[i])
		i += 1
	}
}

format_date :: proc(loc: ^Locale, year, month, day: int, buf: []u8) -> string {
	l := effective_locale(loc)
	o := out_for(l, buf)
	pattern := "{M} {D}, {Y}"
	if l.date_pattern != "" {
		pattern = l.date_pattern
	}
	write_date_pattern(&o, l, pattern, year, month, day, weekday_of(year, month, day))
	return string(o.buf[:o.n])
}

format_date_full :: proc(loc: ^Locale, year, month, day: int, buf: []u8) -> string {
	l := effective_locale(loc)
	o := out_for(l, buf)
	pattern := "{Wd}, {M} {D}, {Y}"
	if l.date_full_pattern != "" {
		pattern = l.date_full_pattern
	}
	write_date_pattern(&o, l, pattern, year, month, day, weekday_of(year, month, day))
	return string(o.buf[:o.n])
}

// format_date_medium renders the ICU medium date style (abbreviated month
// where the locale has one, numeric where CLDR writes it numerically).
format_date_medium :: proc(loc: ^Locale, year, month, day: int, buf: []u8) -> string {
	o := out_for(effective_locale(loc), buf)
	l := effective_locale(loc)
	pattern := "{Ms} {D}, {Y}"
	if l.date_medium_pattern != "" {
		pattern = l.date_medium_pattern
	} else if l.date_pattern != "" {
		pattern = l.date_pattern
	}
	write_date_pattern(&o, l, pattern, year, month, day, weekday_of(year, month, day))
	return string(o.buf[:o.n])
}

format_date_short :: proc(loc: ^Locale, year, month, day: int, buf: []u8) -> string {
	l := effective_locale(loc)
	o := out_for(l, buf)
	pattern := "{Mo}/{Do}/{YY}"
	if l.date_short_pattern != "" {
		pattern = l.date_short_pattern
	}
	write_date_pattern(&o, l, pattern, year, month, day, weekday_of(year, month, day))
	return string(o.buf[:o.n])
}

// format_month_day is the compact "Nov 26" / "26. Nov." / "11月26日" form used
// by chips and due-date buttons.
format_month_day :: proc(loc: ^Locale, month, day: int, buf: []u8) -> string {
	l := effective_locale(loc)
	o := out_for(l, buf)
	pattern := "{Ms} {D}"
	if l.month_day_pattern != "" {
		pattern = l.month_day_pattern
	}
	write_date_pattern(&o, l, pattern, 0, month, day, .Sunday)
	return string(o.buf[:o.n])
}

format_month_year :: proc(loc: ^Locale, year, month: int, buf: []u8) -> string {
	l := effective_locale(loc)
	o := out_for(l, buf)
	pattern := "{M} {Y}"
	if l.month_year_pattern != "" {
		pattern = l.month_year_pattern
	}
	write_date_pattern(&o, l, pattern, year, month, 1, .Sunday)
	return string(o.buf[:o.n])
}

// format_time renders a 24-hour clock value through the locale's 12/24-hour
// choice. A nonzero second is appended; the common UI case leaves it zero.
format_time :: proc(loc: ^Locale, hour, minute, second: int, buf: []u8) -> string {
	o := out_for(loc, buf)
	h := hour % 24
	if h < 0 {
		h += 24
	}
	m := clamp(minute, 0, 59)
	s := clamp(second, 0, 59)
	twelve := loc != nil && loc.hour12
	leading_zero := loc != nil && loc.hour_leading_zero
	if twelve {
		h12 := h % 12
		if h12 == 0 {
			h12 = 12
		}
		if leading_zero {
			put_padded(&o, h12, 2)
		} else {
			put_padded(&o, h12, 1)
		}
	} else {
		if leading_zero {
			put_padded(&o, h, 2)
		} else {
			put_padded(&o, h, 1)
		}
	}
	put_byte(&o, ':')
	put_padded(&o, m, 2)
	if s != 0 {
		put_byte(&o, ':')
		put_padded(&o, s, 2)
	}
	if twelve {
		ampm := "AM"
		if h >= 12 {
			ampm = "PM"
		}
		if loc != nil {
			if h >= 12 && loc.pm != "" {
				ampm = loc.pm
			} else if h < 12 && loc.am != "" {
				ampm = loc.am
			}
		}
		put_byte(&o, ' ')
		put_bytes(&o, ampm)
	}
	return string(o.buf[:o.n])
}

format_datetime :: proc(loc: ^Locale, year, month, day, hour, minute: int, buf: []u8) -> string {
	o := out_for(loc, buf)
	date_buf: [64]u8
	date := format_date_short(loc, year, month, day, date_buf[:])
	put_bytes(&o, date)
	sep := ", "
	if loc != nil && loc.datetime_sep != "" {
		sep = loc.datetime_sep
	}
	put_bytes(&o, sep)
	time_buf: [32]u8
	time := format_time(loc, hour, minute, 0, time_buf[:])
	put_bytes(&o, time)
	return string(o.buf[:o.n])
}
