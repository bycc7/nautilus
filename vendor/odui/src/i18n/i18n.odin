package odui_i18n

// odui:i18n — deterministic locale tables for numbers, dates, weeks, hours,
// message catalogs and pseudo-locales.
//
// Every public formatter writes into a caller-supplied byte slice; none of
// them read the OS locale, the clock, or the heap. That keeps a frame
// allocation-free: a UI call site can format into its frame arena or a stack
// buffer and get the same bytes on every run for the same inputs.
//
// Quick reference:
//
//	locale_for(tag: string) -> ^Locale            // "" and unknown tags -> en-US
//	locale_at(index: int) -> ^Locale
//	locale_count() -> int
//
//	format_number(loc, value, decimals, buf) -> string
//	format_int(loc, value, buf) -> string
//	format_percent(loc, fraction, decimals, buf) -> string
//	format_date(loc, year, month, day, buf) -> string
//	format_date_full(loc, year, month, day, buf) -> string
//	format_date_short(loc, year, month, day, buf) -> string
//	format_month_day(loc, month, day, buf) -> string
//	format_date_medium(loc, year, month, day, buf) -> string
//	format_month_year(loc, month, year, buf) -> string
//	format_time(loc, hour, minute, second, buf) -> string
//	format_datetime(loc, year, month, day, hour, minute, buf) -> string
//	weekday_of(year, month, day) -> Weekday
//	weekday_name(loc, weekday) -> string
//	week_start_name(loc) -> string
//
//	message(loc, id) -> string                    // catalog with English fallback
//	translate(loc, id, buf) -> string             // message + pseudo transform
//	translate_text(loc, text, buf) -> string      // arbitrary text + pseudo
//	pseudo_expand(text, buf) -> string            // en-XA: accents + ~1/3 length
//	pseudo_bidi(text, buf) -> string              // ar-XB: U+202B … U+202C
//
// Out-of-range dates and times are clamped; the formatters never fail. A
// buffer that is too small truncates at a byte boundary, so callers should use
// a comfortable size (128 bytes covers every built-in sample).

import "core:strings"

// Pseudo identifies the two test locales that the tables expose. Normal
// locales use .None and keep their source text untouched.
Pseudo :: enum u8 {
	None,
	Accent_Expand, // en-XA: accented ASCII plus padding
	Bidi,          // ar-XB: right-to-left embedding marks around the text
}

// Grouping selects the digit grouping rule. Western groups every three digits
// from the right; Indian groups the last three and then pairs (12,34,567).
Grouping :: enum u8 {
	None,
	Western,
	Indian,
}

Weekday :: enum u8 {
	Sunday,
	Monday,
	Tuesday,
	Wednesday,
	Thursday,
	Friday,
	Saturday,
}

// Locale is a value table, not a handle into a runtime database. The fields
// are exported so applications can inspect the calendar/week/hour choices and
// build their own controls; formatters should still be used for output.
Locale :: struct {
	tag:               string,
	region:            string,
	rtl:               bool,
	hour12:            bool,
	hour_leading_zero: bool,
	monday_first:      bool,
	week_start:        Weekday,

	grouping:      Grouping,
	group_sep:     string,
	decimal_sep:   string,
	percent_space: bool,
	// digit_zero is the code point of the locale's zero digit (0 = ASCII).
	// percent_sign replaces the ASCII '%' when set (ar/fa use U+066A).
	digit_zero:   rune,
	percent_sign: string,
	minus:         string,

	months:             [12]string,
	months_short:       [12]string,
	weekdays:           [7]string,
	weekdays_short:     [7]string,
	date_pattern:       string,
	date_medium_pattern:  string, // ICU medium date (abbreviated month where the locale has one)
	datetime_medium_sep: string, // separator for medium date + short time; falls back to datetime_sep
	date_full_pattern:  string,
	date_short_pattern: string,
	month_day_pattern:  string,
	month_year_pattern: string,
	datetime_sep:       string,
	am:                 string,
	pm:                 string,

	pseudo:   Pseudo,
	messages: Catalog,
}

EN_MONTHS :: [12]string{
	"January", "February", "March", "April", "May", "June",
	"July", "August", "September", "October", "November", "December",
}
EN_MONTHS_SHORT :: [12]string{
	"Jan", "Feb", "Mar", "Apr", "May", "Jun",
	"Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
}
DE_MONTHS :: [12]string{
	"Januar", "Februar", "März", "April", "Mai", "Juni",
	"Juli", "August", "September", "Oktober", "November", "Dezember",
}
DE_MONTHS_SHORT :: [12]string{
	"Jan", "Feb", "März", "Apr", "Mai", "Jun",
	"Jul", "Aug", "Sep", "Okt", "Nov", "Dez",
}
FR_MONTHS :: [12]string{
	"janvier", "février", "mars", "avril", "mai", "juin",
	"juillet", "août", "septembre", "octobre", "novembre", "décembre",
}
FR_MONTHS_SHORT :: [12]string{
	"janv.", "févr.", "mars", "avr.", "mai", "juin",
	"juil.", "août", "sept.", "oct.", "nov.", "déc.",
}
CJK_MONTHS :: [12]string{
	"1月", "2月", "3月", "4月", "5月", "6月",
	"7月", "8月", "9月", "10月", "11月", "12月",
}
AR_MONTHS :: [12]string{
	"يناير", "فبراير", "مارس", "أبريل", "مايو", "يونيو",
	"يوليو", "أغسطس", "سبتمبر", "أكتوبر", "نوفمبر", "ديسمبر",
}
FA_MONTHS :: [12]string{
	"ژانویه", "فوریه", "مارس", "آوریل", "مه", "ژوئن",
	"ژوئیه", "اوت", "سپتامبر", "اکتبر", "نوامبر", "دسامبر",
}
HI_MONTHS :: [12]string{
	"जनवरी", "फ़रवरी", "मार्च", "अप्रैल", "मई", "जून",
	"जुलाई", "अगस्त", "सितंबर", "अक्टूबर", "नवंबर", "दिसंबर",
}
HI_MONTHS_SHORT :: [12]string{
	"जन॰", "फ़र॰", "मार्च", "अप्रैल", "मई", "जून",
	"जुल॰", "अग॰", "सित॰", "अक्टू॰", "नव॰", "दिस॰",
}

EN_WEEKDAYS :: [7]string{
	"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
}
EN_WEEKDAYS_SHORT :: [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
DE_WEEKDAYS :: [7]string{
	"Sonntag", "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag",
}
DE_WEEKDAYS_SHORT :: [7]string{"So", "Mo", "Di", "Mi", "Do", "Fr", "Sa"}
FR_WEEKDAYS :: [7]string{
	"dimanche", "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi",
}
FR_WEEKDAYS_SHORT :: [7]string{"dim.", "lun.", "mar.", "mer.", "jeu.", "ven.", "sam."}
JA_WEEKDAYS :: [7]string{
	"日曜日", "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日",
}
JA_WEEKDAYS_SHORT :: [7]string{"日", "月", "火", "水", "木", "金", "土"}
ZH_HANS_WEEKDAYS :: [7]string{
	"星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六",
}
ZH_HANS_WEEKDAYS_SHORT :: [7]string{"周日", "周一", "周二", "周三", "周四", "周五", "周六"}
ZH_HANT_WEEKDAYS :: [7]string{
	"星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六",
}
ZH_HANT_WEEKDAYS_SHORT :: [7]string{"週日", "週一", "週二", "週三", "週四", "週五", "週六"}
AR_WEEKDAYS :: [7]string{
	"الأحد", "الاثنين", "الثلاثاء", "الأربعاء", "الخميس", "الجمعة", "السبت",
}
FA_WEEKDAYS :: [7]string{
	"یکشنبه", "دوشنبه", "سه‌شنبه", "چهارشنبه", "پنجشنبه", "جمعه", "شنبه",
}
HI_WEEKDAYS :: [7]string{
	"रविवार", "सोमवार", "मंगलवार", "बुधवार", "गुरुवार", "शुक्रवार", "शनिवार",
}
HI_WEEKDAYS_SHORT :: [7]string{"रवि", "सोम", "मंगल", "बुध", "गुरु", "शुक्र", "शनि"}

// Constants cannot be indexed with a runtime value; keep a variable copy for
// the nil/empty fallback path.
en_weekdays_fallback := EN_WEEKDAYS
en_weekdays_short_fallback := EN_WEEKDAYS_SHORT

// LOCALES is ordered with the default first. en-XA and ar-XB are ordinary
// entries so a language picker can select them without special cases.
LOCALES := []Locale{
	{ // 0: default / system
		tag = "en-US", region = "en-US",
		hour12 = true, hour_leading_zero = false,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = EN_MONTHS, months_short = EN_MONTHS_SHORT,
		weekdays = EN_WEEKDAYS, weekdays_short = EN_WEEKDAYS_SHORT,
		date_pattern = "{M} {D}, {Y}",
		date_medium_pattern = "{Ms} {D}, {Y}",
		date_full_pattern = "{Wd}, {M} {D}, {Y}",
		date_short_pattern = "{Mo}/{Do}/{YY}",
		month_day_pattern = "{Ms} {D}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "AM", pm = "PM",
		messages = CATALOG_EN,
	},
	{
		tag = "en-GB", region = "en-GB",
		hour12 = false, hour_leading_zero = true,
		monday_first = true, week_start = .Monday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = EN_MONTHS, months_short = EN_MONTHS_SHORT,
		weekdays = EN_WEEKDAYS, weekdays_short = EN_WEEKDAYS_SHORT,
		date_pattern = "{D} {M} {Y}",
		date_medium_pattern = "{D} {Ms} {Y}",
		date_full_pattern = "{Wd}, {D} {M} {Y}",
		date_short_pattern = "{Do}/{Mo}/{Y}",
		month_day_pattern = "{Ms} {D}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "AM", pm = "PM",
		messages = CATALOG_EN,
	},
	{
		tag = "zh-Hans", region = "zh-Hans-CN",
		hour12 = false, hour_leading_zero = true,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = CJK_MONTHS, months_short = CJK_MONTHS,
		weekdays = ZH_HANS_WEEKDAYS, weekdays_short = ZH_HANS_WEEKDAYS_SHORT,
		date_pattern = "{Y}年{M}{D}日",
		date_medium_pattern = "{Y}年{M}{D}日",
		date_full_pattern = "{Y}年{M}{D}日{Wd}",
		date_short_pattern = "{Y}/{Mo}/{Do}",
		month_day_pattern = "{M}{D}日",
		month_year_pattern = "{Y}年{M}",
		datetime_sep = " ",
		am = "上午", pm = "下午",
		messages = CATALOG_ZH_HANS,
	},
	{
		tag = "zh-Hant", region = "zh-Hant-TW",
		hour12 = false, hour_leading_zero = true,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = CJK_MONTHS, months_short = CJK_MONTHS,
		weekdays = ZH_HANT_WEEKDAYS, weekdays_short = ZH_HANT_WEEKDAYS_SHORT,
		date_pattern = "{Y}年{M}{D}日",
		date_medium_pattern = "{Y}年{M}{D}日",
		date_full_pattern = "{Y}年{M}{D}日{Wd}",
		date_short_pattern = "{Y}/{Mo}/{Do}",
		month_day_pattern = "{M}{D}日",
		month_year_pattern = "{Y}年{M}",
		datetime_sep = " ",
		am = "上午", pm = "下午",
		messages = CATALOG_ZH_HANT,
	},
	{
		tag = "de-DE", region = "de-DE",
		hour12 = false, hour_leading_zero = true,
		monday_first = true, week_start = .Monday,
		grouping = .Western, group_sep = ".", decimal_sep = ",", percent_space = true, minus = "-",
		months = DE_MONTHS, months_short = DE_MONTHS_SHORT,
		weekdays = DE_WEEKDAYS, weekdays_short = DE_WEEKDAYS_SHORT,
		date_pattern = "{D}. {M} {Y}",
		date_medium_pattern = "{Do}.{Mo}.{Y}",
		date_full_pattern = "{Wd}, {D}. {M} {Y}",
		date_short_pattern = "{Do}.{Mo}.{YY}",
		month_day_pattern = "{D}. {Ms}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "AM", pm = "PM",
		messages = CATALOG_DE,
	},
	{
		tag = "fr-FR", region = "fr-FR",
		hour12 = false, hour_leading_zero = true,
		monday_first = true, week_start = .Monday,
		grouping = .Western, group_sep = " ", decimal_sep = ",", percent_space = true, minus = "-",
		months = FR_MONTHS, months_short = FR_MONTHS_SHORT,
		weekdays = FR_WEEKDAYS, weekdays_short = FR_WEEKDAYS_SHORT,
		date_pattern = "{D} {M} {Y}",
		date_medium_pattern = "{D} {Ms} {Y}",
		date_full_pattern = "{Wd} {D} {M} {Y}",
		date_short_pattern = "{Do}/{Mo}/{Y}",
		month_day_pattern = "{D} {Ms}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = " ",
		datetime_medium_sep = ", ",
		am = "AM", pm = "PM",
		messages = CATALOG_FR,
	},
	{
		tag = "ja-JP", region = "ja-JP",
		hour12 = false, hour_leading_zero = false,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = CJK_MONTHS, months_short = CJK_MONTHS,
		weekdays = JA_WEEKDAYS, weekdays_short = JA_WEEKDAYS_SHORT,
		date_pattern = "{Y}年{M}{D}日",
		date_medium_pattern = "{Y}/{Mo}/{Do}",
		date_full_pattern = "{Y}年{M}{D}日{Wd}",
		date_short_pattern = "{Y}/{Mo}/{Do}",
		month_day_pattern = "{M}{D}日",
		month_year_pattern = "{Y}年{M}",
		datetime_sep = " ",
		am = "午前", pm = "午後",
		messages = CATALOG_JA,
	},
	{
		tag = "hi-IN", region = "hi-IN",
		hour12 = true, hour_leading_zero = false,
		week_start = .Sunday,
		grouping = .Indian, group_sep = ",", decimal_sep = ".", minus = "-",
		months = HI_MONTHS, months_short = HI_MONTHS_SHORT,
		weekdays = HI_WEEKDAYS, weekdays_short = HI_WEEKDAYS_SHORT,
		date_pattern = "{D} {M} {Y}",
		date_medium_pattern = "{D} {Ms} {Y}",
		date_full_pattern = "{Wd}, {D} {M} {Y}",
		date_short_pattern = "{D}/{Mo}/{YY}",
		month_day_pattern = "{D} {Ms}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "am", pm = "pm",
		// No Hindi catalog yet: the page reports the English fallback.
	},
	{
		tag = "ar-EG", region = "ar-EG",
		rtl = true, hour12 = true, hour_leading_zero = false,
		week_start = .Saturday,
		grouping = .Western, group_sep = "٬", decimal_sep = "٫", percent_sign = "٪؜", digit_zero = 0x0660, minus = "؜-",
		months = AR_MONTHS, months_short = AR_MONTHS,
		weekdays = AR_WEEKDAYS, weekdays_short = AR_WEEKDAYS,
		date_pattern = "{D} {M} {Y}",
		date_medium_pattern = "{Do}‏/{Mo}‏/{Y}",
		date_full_pattern = "{Wd}، {D} {M} {Y}",
		date_short_pattern = "{D}/{Mo}/{Y}",
		month_day_pattern = "{D} {Ms}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = "، ", datetime_medium_sep = "، ",
		am = "ص", pm = "م",
	},
	{
		tag = "fa-IR", region = "fa-IR",
		rtl = true, hour12 = false, hour_leading_zero = false,
		week_start = .Saturday,
		grouping = .Western, group_sep = "٬", decimal_sep = "٫", percent_sign = "٪", digit_zero = 0x06F0, minus = "‎−",
		months = FA_MONTHS, months_short = FA_MONTHS,
		weekdays = FA_WEEKDAYS, weekdays_short = FA_WEEKDAYS,
		date_pattern = "{D} {M} {Y}",
		date_medium_pattern = "{D} {M} {Y}",
		date_full_pattern = "{Wd} {D} {M} {Y}",
		date_short_pattern = "{Y}/{Mo}/{Do}",
		month_day_pattern = "{D} {M}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = "، ", datetime_medium_sep = "، ",
		am = "ق.ظ.", pm = "ب.ظ.",
	},
	{
		tag = "he-IL", region = "he-IL",
		rtl = true, hour12 = false, hour_leading_zero = false,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = EN_MONTHS, months_short = EN_MONTHS_SHORT,
		weekdays = EN_WEEKDAYS, weekdays_short = EN_WEEKDAYS_SHORT,
		date_pattern = "{D} {M} {Y}",
		date_full_pattern = "{Wd}, {D} {M} {Y}",
		date_short_pattern = "{Do}/{Mo}/{Y}",
		month_day_pattern = "{Ms} {D}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "AM", pm = "PM",
	},
	{
		tag = "en-XA", region = "en-US (pseudo)",
		hour12 = true, hour_leading_zero = false,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = EN_MONTHS, months_short = EN_MONTHS_SHORT,
		weekdays = EN_WEEKDAYS, weekdays_short = EN_WEEKDAYS_SHORT,
		date_pattern = "{M} {D}, {Y}",
		date_full_pattern = "{Wd}, {M} {D}, {Y}",
		date_short_pattern = "{Mo}/{Do}/{YY}",
		month_day_pattern = "{Ms} {D}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "AM", pm = "PM",
		pseudo = .Accent_Expand,
		messages = CATALOG_EN,
	},
	{
		tag = "ar-XB", region = "ar-EG (pseudo)",
		rtl = true, hour12 = true, hour_leading_zero = false,
		week_start = .Sunday,
		grouping = .Western, group_sep = ",", decimal_sep = ".", minus = "-",
		months = EN_MONTHS, months_short = EN_MONTHS_SHORT,
		weekdays = EN_WEEKDAYS, weekdays_short = EN_WEEKDAYS_SHORT,
		date_pattern = "{D} {M} {Y}",
		date_full_pattern = "{Wd}, {D} {M} {Y}",
		date_short_pattern = "{Do}/{Mo}/{Y}",
		month_day_pattern = "{Ms} {D}",
		month_year_pattern = "{M} {Y}",
		datetime_sep = ", ",
		am = "AM", pm = "PM",
		pseudo = .Bidi,
		messages = CATALOG_EN,
	},
}

locale_count :: proc() -> int {
	return len(LOCALES)
}

locale_at :: proc(index: int) -> ^Locale {
	if index < 0 || index >= len(LOCALES) {
		return &LOCALES[0]
	}
	return &LOCALES[index]
}

// locale_for resolves an exact tag, then a language-only tag ("de-AT" ->
// de-DE), then the en-US default. "" and "system" both mean the default, as
// the gallery's "System" radio expects. The returned pointer is stable global
// storage.
locale_for :: proc(tag: string) -> ^Locale {
	if tag == "" || strings.equal_fold(tag, "system") {
		return &LOCALES[0]
	}
	for &loc in LOCALES {
		if strings.equal_fold(loc.tag, tag) {
			return &loc
		}
	}
	// "zh-Hans-CN" selects the "zh-Hans" table: a region suffix may follow a
	// script subtag, so compare at the '-' boundary rather than only by the
	// primary language.
	for &loc in LOCALES {
		if strings.has_prefix(tag, loc.tag) && len(tag) > len(loc.tag) && tag[len(loc.tag)] == '-' {
			return &loc
		}
	}
	for &loc in LOCALES {
		language := loc.tag
		if dash := strings.index_byte(language, '-'); dash >= 0 {
			language = language[:dash]
		}
		if strings.equal_fold(language, tag) {
			return &loc
		}
	}
	input_language := tag
	if dash := strings.index_byte(input_language, '-'); dash >= 0 {
		input_language = input_language[:dash]
	}
	for &loc in LOCALES {
		language := loc.tag
		if dash := strings.index_byte(language, '-'); dash >= 0 {
			language = language[:dash]
		}
		if strings.equal_fold(language, input_language) {
			return &loc
		}
	}
	return &LOCALES[0]
}

weekday_name :: proc(loc: ^Locale, weekday: Weekday) -> string {
	w := int(weekday)
	if w < 0 || w > 6 {
		w = 0
	}
	if loc != nil {
		if name := loc.weekdays[w]; name != "" {
			return name
		}
	}
	return en_weekdays_fallback[w]
}

weekday_short_name :: proc(loc: ^Locale, weekday: Weekday) -> string {
	w := int(weekday)
	if w < 0 || w > 6 {
		w = 0
	}
	if loc != nil {
		if name := loc.weekdays_short[w]; name != "" {
			return name
		}
	}
	return en_weekdays_short_fallback[w]
}

// week_start_name is the localized weekday that starts the week for loc; it is
// the week-formatting companion to the Locale.week_start field.
week_start_name :: proc(loc: ^Locale) -> string {
	l := loc
	if l == nil {
		l = &LOCALES[0]
	}
	return weekday_name(l, l.week_start)
}
