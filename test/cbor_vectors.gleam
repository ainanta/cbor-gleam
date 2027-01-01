//// Shared-vector harness support: path constants, JSON loading, hex helpers.
////
//// NOTE: every relative path the tests use lives here and nowhere else;
//// paths are relative to the Gleam project root (gleam test cwd).

import cbor_gleam.{type Value} as cbor
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import simplifile

/// Shared deterministic-CBOR vectors, one JSON file per case.
pub const vector_dir = "vectors/cbor"

/// Random-value fixture: 1000 hex lines produced by the documented
/// fixed-seed generator.
pub const random_hex_file = "vectors/cbor/random-1000.hex"

/// Summary: one loaded vector file.
pub type Vector {
  Vector(
    name: String,
    decoded: Result(JsonData, Nil),
    bytes: BitArray,
    valid: Bool,
    reject_rule: Result(String, Nil),
  )
}

/// Summary: untyped JSON tree, the intermediate between vector files and `Value`.
pub type JsonData {
  JNull
  JBool(Bool)
  JInt(Int)
  JFloat(Float)
  JText(String)
  JArray(List(JsonData))
  JObject(List(#(String, JsonData)))
}

/// Summary: loads every `*.json` vector in `vector_dir`, sorted by file name.
pub fn load_vectors() -> List(Vector) {
  let assert Ok(names) = simplifile.read_directory(vector_dir)
  names
  |> list.filter(string.ends_with(_, ".json"))
  |> list.sort(string.compare)
  |> list.map(load_vector)
}

fn load_vector(name: String) -> Vector {
  let assert Ok(text) = simplifile.read(vector_dir <> "/" <> name)
  let assert Ok(root) =
    json.parse(text, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(Nil)
  let get = fn(key) { dict.get(root, key) |> result.replace_error(Nil) }
  Vector(
    name:,
    decoded: {
      use d <- result.try(get("decoded"))
      use dyn <- result.try(
        decode.run(d, decode.dynamic) |> result.replace_error(Nil),
      )
      json_data_from_dynamic(dyn)
    },
    bytes: {
      let assert Ok(hex_dyn) = get("hex")
      let assert Ok(hex) = decode.run(hex_dyn, decode.string)
      let assert Ok(bytes) = hex_decode(hex)
      bytes
    },
    valid: {
      let assert Ok(valid_dyn) = get("valid")
      let assert Ok(valid) = decode.run(valid_dyn, decode.bool)
      valid
    },
    reject_rule: {
      use rule_dyn <- result.try(get("reject_rule"))
      decode.run(rule_dyn, decode.string) |> result.replace_error(Nil)
    },
  )
}

/// Summary: converts parsed JSON dynamic data into the untyped tree.
///
/// NOTE: JSON parsing only yields the atom `null` outside bool/int/float/
/// string/list/dict, so any other classify outcome is treated as `JNull`.
pub fn json_data_from_dynamic(data: Dynamic) -> Result(JsonData, Nil) {
  case dynamic.classify(data) {
    "Int" -> as_result(decode.run(data, decode.int), JInt)
    "Float" -> as_result(decode.run(data, decode.float), JFloat)
    "String" -> as_result(decode.run(data, decode.string), JText)
    "Bool" -> as_result(decode.run(data, decode.bool), JBool)
    "List" | "Array" -> {
      use items <- result.try(
        decode.run(data, decode.list(decode.dynamic))
        |> result.replace_error(Nil),
      )
      use converted <- result.try(list.try_map(items, json_data_from_dynamic))
      Ok(JArray(converted))
    }
    "Dict" | "Object" -> {
      use entries <- result.try(
        decode.run(data, decode.dict(decode.string, decode.dynamic))
        |> result.replace_error(Nil),
      )
      use converted <- result.try(
        list.try_map(dict.to_list(entries), fn(pair) {
          use value <- result.try(json_data_from_dynamic(pair.1))
          Ok(#(pair.0, value))
        }),
      )
      Ok(JObject(converted))
    }
    _ -> Ok(JNull)
  }
}

fn as_result(
  r: Result(a, List(decode.DecodeError)),
  wrap: fn(a) -> JsonData,
) -> Result(JsonData, Nil) {
  result.map(r, wrap) |> result.replace_error(Nil)
}

/// Summary: converts the vector's JSON representation into the CBOR data model.
///
/// NOTE: `$bytes` holds a hex byte string; `$map` holds key/value pairs in
/// logical order (the encoder re-sorts). Plain objects become text-keyed maps.
pub fn value_from_json(data: JsonData) -> Value {
  case data {
    JNull -> cbor.Null
    JBool(b) -> cbor.Bool(b)
    JInt(i) ->
      case i >= 0 {
        True -> cbor.Uint(i)
        False -> cbor.nint(i)
      }
    JFloat(f) -> cbor.Float(f)
    JText(s) -> cbor.Text(s)
    JArray(items) -> cbor.Array(list.map(items, value_from_json))
    JObject(pairs) ->
      case pairs {
        [#("$bytes", JText(hex))] -> {
          let assert Ok(bytes) = hex_decode(hex)
          cbor.Bytes(bytes)
        }
        [#("$map", JArray(pair_list))] ->
          cbor.Map(
            list.map(pair_list, fn(pair) {
              let assert JArray([k, v]) = pair
              #(value_from_json(k), value_from_json(v))
            }),
          )
        _ ->
          cbor.Map(
            list.map(pairs, fn(pair) {
              #(cbor.Text(pair.0), value_from_json(pair.1))
            }),
          )
      }
  }
}

/// Summary: decodes an even-length lowercase/uppercase hex string into bytes.
pub fn hex_decode(hex: String) -> Result(BitArray, Nil) {
  use bytes <- result.try(
    hex
    |> string.to_graphemes
    |> list.sized_chunk(2)
    |> list.try_map(fn(pair) { int.base_parse(string.concat(pair), 16) }),
  )
  Ok(list.fold(bytes, <<>>, fn(acc, byte) { <<acc:bits, byte>> }))
}

/// Summary: encodes bytes as a lowercase hex string, for diffs and messages.
pub fn hex_encode(bytes: BitArray) -> String {
  hex_encode_loop(bytes, "")
}

fn hex_encode_loop(bytes: BitArray, acc: String) -> String {
  case bytes {
    <<byte, rest:bits>> -> {
      let pair =
        int.to_base16(byte)
        |> string.lowercase
        |> string.pad_start(to: 2, with: "0")
      hex_encode_loop(rest, acc <> pair)
    }
    _ -> acc
  }
}
