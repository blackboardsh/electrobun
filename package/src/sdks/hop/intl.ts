// Spark internationalization. Timestamps are Unix milliseconds. Empty locale
// and time zone select the host defaults. Invalid format requests return "".
@external("hop", "intlCompare")
declare function compare(a: string, b: string, locale: string): i32
@external("hop", "intlParseDate")
export declare function parseDate(value: string): f64

// Input strings use the AssemblyScript ABI. Return the required UTF-8 byte
// count, writing only if the complete result fits in the caller's buffer.
@external("hop", "intlFormat")
declare function format(kind: string, value: f64, text: string, zone: string,
  locale: string, dest: usize, capacity: i32): i32

function render(kind: string, value: f64, text: string, zone: string, locale: string): string {
  let buffer = new Uint8Array(128)
  let size = format(kind, value, text, zone, locale, buffer.dataStart, buffer.length)
  if (size > buffer.length) {
    if (size > 0x1000000) return ""
    buffer = new Uint8Array(size)
    size = format(kind, value, text, zone, locale, buffer.dataStart, buffer.length)
  }
  return size > 0 && size <= buffer.length ? String.UTF8.decodeUnsafe(buffer.dataStart, size) : ""
}

// The two-argument signature can be passed directly to Array<string>.sort.
export function compareStrings(a: string, b: string): i32 {
  return compare(a, b, "")
}

export function localeCompare(a: string, b: string, locale: string = ""): i32 {
  return compare(a, b, locale)
}
export function localeLowerCase(value: string, locale: string = ""): string {
  return render("lower", 0, value, "", locale)
}
export function localeUpperCase(value: string, locale: string = ""): string {
  return render("upper", 0, value, "", locale)
}
export function localTimeZone(): string {
  return render("zone", 0, "", "", "")
}

// datetime, date, shortDate (short month + day + year), monthDay, time,
// hm (hours and minutes), hms, hms24, or iso (UTC, locale independent).
export function formatDate(epochMs: f64, style: string = "datetime", timeZone: string = "", locale: string = ""): string {
  if (!isFinite(epochMs)) return ""
  return render("date", epochMs, style, timeZone, locale)
}
export function formatNumber(value: f64, maxFractionDigits: i32 = 3, locale: string = ""): string {
  return render("number", value, maxFractionDigits.toString(), "", locale)
}
export function formatCurrency(value: f64, currency: string, locale: string = ""): string {
  return render("currency", value, currency, "", locale)
}
