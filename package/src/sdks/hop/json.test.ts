import { JsonKind, JsonValue, Json, parseJson, stringifyJson, quoteJson } from "./json"

// Compile this file with asc, then call the exported run() in a Wasm runtime.
export function run(): void {
  const doc = Json.parse(' \t{ "key":[true,false,null,-1.25e+2,{}], "n":1, "n":2 }\n')!
  assert(doc.kind == JsonKind.Object && doc.size == 2)
  assert(doc.child("n").integer() == 2 && doc.keyAt(0) == "key")
  const items = doc.get("key")
  assert(items.size == 5 && items.at(0).asBool() && !items.at(1).asBool(true))
  assert(items.at(2).kind == JsonKind.Null && items.at(3).asNumber() == -125)
  assert(!items.has("key") && !doc.has("absent"))
  assert(items.at(-1).kind == JsonKind.Missing && items.at(5).integer(7) == 7)
  assert(Json.stringify(doc) == '{"key":[true,false,null,-125,{}],"n":2}')
  const invalid = ["", " ", "nul", "null null", "true!", "0x10", "1.", "01", "1e", "1e+", ".5",
    "+1", "--1", "NaN", "Infinity", "1e400", "{a:1}", '{"x":}', '{"k":1,}', "[,]", "[0,]", "[1 2]",
    '"\\u00xz"', '"\\u000"', '"\\q"', '"\n"', '"unterminated', "\u00a0null"]
  for (let i = 0; i < invalid.length; i++) assert(parseJson(invalid[i]) == null)
  assert(parseJson("null")!.kind == JsonKind.Null)
  assert(parseJson('"\\uD83D\\uDE00\\/\\u00E9"')!.text == "😀/é")
  const escapes = '"\\\b\f\n\r\t\x00\x1f😀' + String.fromCharCode(0xd800)
  assert(parseJson(quoteJson(escapes))!.asString() == escapes)
  assert(quoteJson(String.fromCharCode(0xdc01)) == '"\\udc01"')
  const shared = JsonValue.array().push(JsonValue.fromBool(false)).push(JsonValue.nullValue())
  const obj = JsonValue.object().set("a", shared).set("b", shared).set("x", JsonValue.fromString("v"))
  assert(stringifyJson(obj) == '{"a":[false,null],"b":[false,null],"x":"v"}')
  assert(stringifyJson(shared, 2) == "[\n  false,\n  null\n]")
  assert(stringifyJson(JsonValue.fromNumber(NaN)) == "null")
  assert(stringifyJson(JsonValue.fromNumber(-0.0)) == "0")
  assert(stringifyJson(JsonValue.missing) == "")
  shared.push(obj)
  assert(stringifyJson(obj) == "")
  assert(parseJson("[".repeat(129) + "0" + "]".repeat(129)) == null)
  const long = "x".repeat(18000)
  assert(parseJson(quoteJson(long))!.text == long)
}
