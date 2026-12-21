// Guest-side JSON values. Invalid documents return null. A JSON null is a
// value of kind Null. Missing members and out-of-range indexes are Missing.
// The grammar follows the GLB manifest reader in thumper.ts, with independent
// limits for general-purpose data and last-value-wins object semantics.
export enum JsonKind {
  Missing, Object, Array, String, Number, True, False, Null
}

const MAX_DEPTH = 128
const MAX_VALUES = 1000000

export class JsonValue {
  private static absent: JsonValue | null = null
  private names: string[] | null = null
  private indices: Map<string,i32> | null = null
  private values: JsonValue[] | null = null

  constructor(public readonly kind: JsonKind, public readonly text: string = "", public readonly number: f64 = 0) {
    if (kind == JsonKind.Object) {
      this.names = []
      this.indices = new Map<string,i32>()
    }
    if (kind == JsonKind.Object || kind == JsonKind.Array) this.values = []
  }

  static get missing(): JsonValue {
    if (JsonValue.absent == null) JsonValue.absent = new JsonValue(JsonKind.Missing)
    return JsonValue.absent!
  }
  static object(): JsonValue { return new JsonValue(JsonKind.Object) }
  static array(): JsonValue { return new JsonValue(JsonKind.Array) }
  static fromString(text: string): JsonValue { return new JsonValue(JsonKind.String, text) }
  static fromNumber(value: f64): JsonValue { return new JsonValue(JsonKind.Number, "", value) }
  static fromBool(value: bool): JsonValue { return new JsonValue(value ? JsonKind.True : JsonKind.False) }
  static nullValue(): JsonValue { return new JsonValue(JsonKind.Null) }

  get size(): i32 {
    const values = this.values
    return values ? values.length : 0
  }
  has(key: string): bool {
    const indices = this.indices
    return indices != null && indices.has(key)
  }
  get(key: string): JsonValue {
    const indices = this.indices
    return indices != null && indices.has(key) ? this.values![indices.get(key)] : JsonValue.missing
  }
  child(key: string): JsonValue { return this.get(key) }
  keyAt(index: i32): string {
    const names = this.names
    return names != null && index >= 0 && index < names.length ? names[index] : ""
  }
  // In objects, at(i) is the value paired with keyAt(i) in insertion order.
  at(index: i32): JsonValue {
    const values = this.values
    return values != null && index >= 0 && index < values.length ? values[index] : JsonValue.missing
  }
  set(key: string, value: JsonValue): JsonValue {
    const indices = assert(this.indices, "set requires a JSON object")
    if (indices.has(key)) this.values![indices.get(key)] = value
    else {
      indices.set(key, this.size)
      this.names!.push(key)
      this.values!.push(value)
    }
    return this
  }
  push(value: JsonValue): JsonValue {
    assert(this.kind == JsonKind.Array, "push requires a JSON array")
    this.values!.push(value)
    return this
  }
  asString(fallback: string = ""): string { return this.kind == JsonKind.String ? this.text : fallback }
  asNumber(fallback: f64 = 0): f64 { return this.kind == JsonKind.Number ? this.number : fallback }
  asBool(fallback: bool = false): bool {
    return this.kind == JsonKind.True ? true : this.kind == JsonKind.False ? false : fallback
  }
  integer(fallback: i32 = -1): i32 {
    return this.kind == JsonKind.Number && this.number == f64(i32(this.number)) ? i32(this.number) : fallback
  }
}

class JsonReader {
  private cursor: i32 = 0
  private entries: i32 = 0
  constructor(private source: string) {}
  private peek(): i32 {
    return this.cursor < this.source.length ? this.source.charCodeAt(this.cursor) : -1
  }
  private skipSpace(): void {
    while (true) {
      const c = this.peek()
      if (c != 32 && c != 9 && c != 10 && c != 13) break
      this.cursor++
    }
  }
  private consume(code: i32): bool {
    if (this.peek() != code) return false
    this.cursor++
    return true
  }
  private quoted(): string | null {
    if (!this.consume(34)) return null
    let start = this.cursor
    const parts: string[] = []
    while (this.cursor < this.source.length) {
      const c = this.peek()
      if (c < 32) return null
      if (c == 34 || c == 92) {
        parts.push(this.source.substring(start, this.cursor++))
        if (c == 34) return parts.join("")
        const code = this.peek()
        this.cursor++
        if (code == 117) {
          let value = 0
          for (let i = 0; i < 4; i++) {
            const digit = this.peek()
            this.cursor++
            value <<= 4
            if (digit >= 48 && digit <= 57) value += digit - 48
            else if (digit >= 65 && digit <= 70) value += digit - 55
            else if (digit >= 97 && digit <= 102) value += digit - 87
            else return null
          }
          parts.push(String.fromCharCode(value))
        } else {
          const index = '"\\/bfnrt'.indexOf(String.fromCharCode(code))
          if (index < 0) return null
          parts.push('"\\/\b\f\n\r\t'.charAt(index))
        }
        start = this.cursor
      } else this.cursor++
    }
    return null
  }
  private digits(): bool {
    const start = this.cursor
    while (this.peek() >= 48 && this.peek() <= 57) this.cursor++
    return this.cursor > start
  }
  private parse(depth: i32): JsonValue | null {
    if (depth > MAX_DEPTH || ++this.entries > MAX_VALUES) return null
    this.skipSpace()
    const c = this.peek()
    if (c == 123 || c == 91) {
      const object = c == 123
      const close = object ? 125 : 93
      const result = new JsonValue(object ? JsonKind.Object : JsonKind.Array)
      this.cursor++
      this.skipSpace()
      if (this.consume(close)) return result
      while (true) {
        let key = ""
        if (object) {
          const name = this.quoted()
          if (name == null) return null
          key = name
          this.skipSpace()
          if (!this.consume(58)) return null
        }
        const child = this.parse(depth + 1)
        if (!child) return null
        if (object) result.set(key, child)
        else result.push(child)
        this.skipSpace()
        if (this.consume(close)) return result
        if (!this.consume(44)) return null
        this.skipSpace()
      }
    }
    if (c == 34) {
      const value = this.quoted()
      if (value == null) return null
      return JsonValue.fromString(value)
    }
    if (c == 116 || c == 102 || c == 110) {
      const literal = c == 116 ? "true" : c == 102 ? "false" : "null"
      if (this.source.substring(this.cursor, this.cursor + literal.length) != literal) return null
      this.cursor += literal.length
      return new JsonValue(c == 116 ? JsonKind.True : c == 102 ? JsonKind.False : JsonKind.Null)
    }
    const start = this.cursor
    this.consume(45)
    if (!this.consume(48) && !this.digits()) return null
    if (this.consume(46) && !this.digits()) return null
    if (this.consume(69) || this.consume(101)) {
      if (!this.consume(43)) this.consume(45)
      if (!this.digits()) return null
    }
    const number = parseFloat(this.source.substring(start, this.cursor))
    if (!isFinite(number)) return null
    return JsonValue.fromNumber(number)
  }
  read(): JsonValue | null {
    const value = this.parse(0)
    this.skipSpace()
    return this.cursor == this.source.length ? value : null
  }
}

// Encode unpaired UTF-16 surrogates as escapes so a UTF-8 transport cannot
// silently replace them. Keep valid supplementary characters intact.
export function quoteJson(text: string): string {
  const parts: string[] = ['"']
  let start = 0
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const low = text.charCodeAt(i + 1)
      if (low >= 0xdc00 && low <= 0xdfff) {
        i++
        continue
      }
    }
    if (code >= 32 && code != 34 && code != 92 && (code < 0xd800 || code > 0xdfff)) continue
    if (start < i) parts.push(text.substring(start, i))
    const escape = '"\\\b\f\n\r\t'.indexOf(text.charAt(i))
    if (escape >= 0) parts.push("\\" + '"\\bfnrt'.charAt(escape))
    else parts.push("\\u" + code.toString(16).padStart(4, "0"))
    start = i + 1
  }
  if (start < text.length) parts.push(text.substring(start))
  parts.push('"')
  return parts.join("")
}

class JsonWriter {
  parts: string[] = []
  private path: JsonValue[] = []
  private count: i32 = 0
  constructor(private indent: i32) {}
  private line(depth: i32): void {
    if (this.indent) this.parts.push("\n" + " ".repeat(depth * this.indent))
  }
  write(value: JsonValue, depth: i32): bool {
    if (depth > MAX_DEPTH || ++this.count > MAX_VALUES) return false
    switch (value.kind) {
      case JsonKind.Null: this.parts.push("null"); break
      case JsonKind.True: this.parts.push("true"); break
      case JsonKind.False: this.parts.push("false"); break
      case JsonKind.String: this.parts.push(quoteJson(value.text)); break
      case JsonKind.Number: {
        const n = value.number
        if (!isFinite(n)) this.parts.push("null")
        else if (n == 0) this.parts.push("0")
        else {
          const repr = n.toString()
          this.parts.push(repr.endsWith(".0") ? repr.substring(0, repr.length - 2) : repr)
        }
        break
      }
      case JsonKind.Object:
      case JsonKind.Array: {
        if (this.path.indexOf(value) >= 0) return false
        this.path.push(value)
        const object = value.kind == JsonKind.Object
        this.parts.push(object ? "{" : "[")
        for (let i = 0; i < value.size; i++) {
          if (i) this.parts.push(",")
          this.line(depth + 1)
          if (object) {
            this.parts.push(quoteJson(value.keyAt(i)))
            this.parts.push(this.indent ? ": " : ":")
          }
          if (!this.write(value.at(i), depth + 1)) return false
        }
        if (value.size) this.line(depth)
        this.parts.push(object ? "}" : "]")
        this.path.pop()
        break
      }
      default: return false
    }
    return true
  }
}

// Numeric values use finite f64 precision. Invalid syntax, overflow, and
// documents exceeding the depth or node limits return null.
export function parseJson(text: string): JsonValue | null {
  return new JsonReader(text).read()
}

// An empty result signals a cycle, Missing value, or traversal limit.
// Nonfinite numbers supplied by callers serialize as JSON null.
export function stringifyJson(value: JsonValue, indent: i32 = 0): string {
  const writer = new JsonWriter(min<i32>(10, max<i32>(indent, 0)))
  return writer.write(value, 0) ? writer.parts.join("") : ""
}

export class Json {
  static parse(text: string): JsonValue | null { return parseJson(text) }
  static stringify(value: JsonValue, indent: i32 = 0): string { return stringifyJson(value, indent) }
}
