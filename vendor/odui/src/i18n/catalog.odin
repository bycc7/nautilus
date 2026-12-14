package odui_i18n

// Application-facing messages. The gallery's Languages page uses this catalog
// for its own labels; odui's widgets still carry English literals, so a host
// that wants those translated has to wrap them at the call site (there is no
// widget-owned string table yet).

import "core:unicode/utf8"

Message :: enum u8 {
	Language,
	Numbers_And_Dates,
	Other_Locales,
	Pseudo_Locales,
	Controls,
	Number,
	Percent,
	Negative,
	Full_Date,
	Short_Date_Time,
	Month_Year,
	Time,
	Months,
	Day,
	Search,
	System,
	Page_Intro,
	Direction_LTR,
	Direction_RTL,
	Week_Start,
	Hours_12,
	Hours_24,
	Expansion_Note,
}

Catalog :: [Message]string

CATALOG_EN :: Catalog{
	.Language         = "Language",
	.Numbers_And_Dates = "Numbers and dates",
	.Other_Locales    = "The same, in other locales",
	.Pseudo_Locales   = "Pseudo-locales",
	.Controls         = "Controls",
	.Number           = "Number",
	.Percent          = "Percent",
	.Negative         = "Negative",
	.Full_Date        = "Full date",
	.Short_Date_Time  = "Short date and time",
	.Month_Year       = "Month and year",
	.Time             = "Time",
	.Months           = "Months",
	.Day              = "Day",
	.Search           = "Search",
	.System           = "System",
	.Page_Intro       = "The language chosen below formats this page's status, numbers, dates, month names and controls. Page labels and built-in widgets use the same translator, and the shell mirrors with the locale.",
	.Direction_LTR    = "left to right",
	.Direction_RTL    = "right to left (shell and pages mirrored)",
	.Week_Start       = "weeks start on",
	.Hours_12         = "12",
	.Hours_24         = "24",
	.Expansion_Note   = "en-XA accents and lengthens text so truncation and wrapping show early; ar-XB wraps text in right-to-left embedding marks. Neither mirrors the shell.",
}

// A catalog literal is a constant, and Odin only allows constant indices into
// constants. The fallback path needs a variable, so keep one copy for lookup.
catalog_en_fallback := CATALOG_EN

CATALOG_DE :: Catalog{
	.Language          = "Sprache",
	.Numbers_And_Dates = "Zahlen und Datumsangaben",
	.Other_Locales     = "Dasselbe in anderen Sprachen",
	.Pseudo_Locales    = "Pseudosprachen",
	.Controls          = "Steuerelemente",
	.Number            = "Zahl",
	.Percent           = "Prozent",
	.Negative          = "Negativ",
	.Full_Date         = "Vollständiges Datum",
	.Short_Date_Time   = "Kurzes Datum und Uhrzeit",
	.Month_Year        = "Monat und Jahr",
	.Time              = "Zeit",
	.Months            = "Monate",
	.Day               = "Tag",
	.Search            = "Suchen",
	.System            = "System",
	.Page_Intro        = "Die unten gewählte Sprache formatiert Status, Zahlen, Datumsangaben, Monatsnamen und Steuerelemente dieser Seite. Seiten und integrierte Widgets nutzen denselben Übersetzer; die Shell spiegelt mit der Locale.",
	.Direction_LTR     = "von links nach rechts",
	.Direction_RTL     = "von rechts nach links (Shell und Seiten gespiegelt)",
	.Week_Start        = "Wochen beginnen am",
	.Hours_12          = "12",
	.Hours_24          = "24",
	.Expansion_Note    = "en-XA akzentuiert und verlängert Text, damit Abschneiden und Umbruch früh sichtbar werden; ar-XB umschließt Text mit Bidi-Marken. Die Shell wird nicht gespiegelt.",
}

CATALOG_FR :: Catalog{
	.Language          = "Langue",
	.Numbers_And_Dates = "Nombres et dates",
	.Other_Locales     = "La même chose dans d'autres langues",
	.Pseudo_Locales    = "Pseudo-langues",
	.Controls          = "Contrôles",
	.Number            = "Nombre",
	.Percent           = "Pourcentage",
	.Negative          = "Négatif",
	.Full_Date         = "Date complète",
	.Short_Date_Time   = "Date et heure courtes",
	.Month_Year        = "Mois et année",
	.Time              = "Heure",
	.Months            = "Mois",
	.Day               = "Jour",
	.Search            = "Rechercher",
	.System            = "Système",
	.Page_Intro        = "La langue choisie ci-dessous formate l'état, les nombres, les dates, les noms de mois et les contrôles de cette page. Les pages et les widgets intégrés partagent le même traducteur ; la coque suit la locale.",
	.Direction_LTR     = "de gauche à droite",
	.Direction_RTL     = "de droite à gauche (coque et pages en miroir)",
	.Week_Start        = "les semaines commencent le",
	.Hours_12          = "12",
	.Hours_24          = "24",
	.Expansion_Note    = "en-XA accentue et allonge le texte pour révéler tôt les troncatures et les retours à la ligne ; ar-XB entoure le texte de marques bidi. La coque n'est pas mise en miroir.",
}

CATALOG_JA :: Catalog{
	.Language          = "言語",
	.Numbers_And_Dates = "数値と日付",
	.Other_Locales     = "他の言語では",
	.Pseudo_Locales    = "疑似ロケール",
	.Controls          = "コントロール",
	.Number            = "数値",
	.Percent           = "パーセント",
	.Negative          = "負の数",
	.Full_Date         = "完全な日付",
	.Short_Date_Time   = "短い日付と時刻",
	.Month_Year        = "年月",
	.Time              = "時刻",
	.Months            = "月",
	.Day               = "日",
	.Search            = "検索",
	.System            = "システム",
	.Page_Intro        = "以下で選んだ言語が、このページの状態、数値、日付、月名、コントロールを整形します。ページと組み込みウィジェットは同じ翻訳器を使い、シェルもロケールに合わせて反転します。",
	.Direction_LTR     = "左から右",
	.Direction_RTL     = "右から左（シェルとページを反転）",
	.Week_Start        = "週の開始は",
	.Hours_12          = "12",
	.Hours_24          = "24",
	.Expansion_Note    = "en-XA は文字にアクセントを付け、テキストを伸ばして切り詰めや折り返しを早く確認できるようにします。ar-XB はテキストを双方向マークで囲みます。シェルは反転しません。",
}

CATALOG_ZH_HANS :: Catalog{
	.Language          = "语言",
	.Numbers_And_Dates = "数字和日期",
	.Other_Locales     = "在其他语言中",
	.Pseudo_Locales    = "伪区域设置",
	.Controls          = "控件",
	.Number            = "数字",
	.Percent           = "百分比",
	.Negative          = "负数",
	.Full_Date         = "完整日期",
	.Short_Date_Time   = "短日期和时间",
	.Month_Year        = "年和月",
	.Time              = "时间",
	.Months            = "月份",
	.Day               = "日",
	.Search            = "搜索",
	.System            = "系统",
	.Page_Intro        = "下面选择的语言会格式化本页的状态、数字、日期、月份名称和控件。页面和内置控件使用同一翻译器，外壳也随区域镜像。",
	.Direction_LTR     = "从左到右",
	.Direction_RTL     = "从右到左（外壳和页面已镜像）",
	.Week_Start        = "每周开始于",
	.Hours_12          = "12",
	.Hours_24          = "24",
	.Expansion_Note    = "en-XA 会为重音并拉长文本，便于尽早发现截断和换行；ar-XB 用双向标记包裹文本。两者都不会镜像外壳。",
}

CATALOG_ZH_HANT :: Catalog{
	.Language          = "語言",
	.Numbers_And_Dates = "數字和日期",
	.Other_Locales     = "在其他語言中",
	.Pseudo_Locales    = "偽地區設定",
	.Controls          = "控制項",
	.Number            = "數字",
	.Percent           = "百分比",
	.Negative          = "負數",
	.Full_Date         = "完整日期",
	.Short_Date_Time   = "短日期和時間",
	.Month_Year        = "年和月",
	.Time              = "時間",
	.Months            = "月份",
	.Day               = "日",
	.Search            = "搜尋",
	.System            = "系統",
	.Page_Intro        = "下面選擇的語言會格式化本頁的狀態、數字、日期、月份名稱和控制項。頁面和內建控制項使用同一翻譯器，外殼也隨區域鏡像。",
	.Direction_LTR     = "從左到右",
	.Direction_RTL     = "從右到左（外殼和頁面已鏡像）",
	.Week_Start        = "每週開始於",
	.Hours_12          = "12",
	.Hours_24          = "24",
	.Expansion_Note    = "en-XA 會加上重音並拉長文字，便於儘早發現截斷和換行；ar-XB 以雙向標記包裹文字。兩者都不會鏡像外殼。",
}

// message returns the catalog text for id. Untranslated entries fall back to
// English, so a partially translated locale is always usable.
message :: proc(loc: ^Locale, id: Message) -> string {
	if loc != nil {
		if s := loc.messages[id]; s != "" {
			return s
		}
	}
	return catalog_en_fallback[id]
}

// translate_text applies the locale's pseudo transformation to arbitrary text.
// Non-pseudo locales return src unchanged. The result lives in buf when the
// locale is a pseudo locale; for normal locales buf is untouched.
translate_text :: proc(loc: ^Locale, src: string, buf: []u8) -> string {
	if loc == nil {
		return src
	}
	switch loc.pseudo {
	case .Accent_Expand:
		return pseudo_expand(src, buf)
	case .Bidi:
		return pseudo_bidi(src, buf)
	case .None:
	}
	return src
}

// translate returns a catalog message, running it through translate_text so
// pseudo locales exercise the same expansion path as application strings.
translate :: proc(loc: ^Locale, id: Message, buf: []u8) -> string {
	return translate_text(loc, message(loc, id), buf)
}

// translated_rune_count reports how many runes translate_text would emit; it
// is useful for tests and layout sanity checks without rendering.
translated_rune_count :: proc(loc: ^Locale, src: string) -> int {
	if loc == nil {
		return utf8.rune_count_in_string(src)
	}
	switch loc.pseudo {
	case .Accent_Expand:
		return 2 + utf8.rune_count_in_string(src) + utf8.rune_count_in_string(src) / 3
	case .Bidi:
		return 2 + utf8.rune_count_in_string(src)
	case .None:
	}
	return utf8.rune_count_in_string(src)
}
