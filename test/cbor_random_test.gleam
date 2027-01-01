//// Fixed-seed random test: the documented generator must produce the
//// committed fixture file's hex values and round-trip semantically.

import cbor_gleam.{type Value} as cbor
import cbor_randomgen
import cbor_vectors
import gleam/int
import gleam/list
import gleam/string
import simplifile

pub fn random_values_match_fixture_test() {
  let assert Ok(text) = simplifile.read(cbor_vectors.random_hex_file)
  let lines =
    text
    |> string.split("\n")
    |> list.filter(fn(line) { line != "" })
  assert list.length(lines) == cbor_randomgen.case_count
  list.index_fold(
    lines,
    cbor_randomgen.Rng(cbor_randomgen.seed),
    fn(rng, line, i) {
      let #(value, rng) = cbor_randomgen.gen_value(rng, 0)
      let encoded = cbor.encode(value)
      let got = cbor_vectors.hex_encode(encoded)
      case cbor.decode(encoded) {
        Ok(decoded) -> {
          case value_equal(decoded, value) {
            True -> Nil
            False ->
              panic as {
                "semantic roundtrip mismatch at case "
                <> int.to_string(i)
                <> ": value "
                <> string.inspect(value)
                <> " decoded as "
                <> string.inspect(decoded)
              }
          }
          case cbor.encode(decoded) == encoded {
            True -> Nil
            False ->
              panic as {
                "canonical re-encode mismatch at case "
                <> int.to_string(i)
                <> ": re-encoded "
                <> cbor_vectors.hex_encode(cbor.encode(decoded))
                <> " original "
                <> got
              }
          }
        }
        Error(error) ->
          panic as {
            "generated fixture is not decodable at case "
            <> int.to_string(i)
            <> ": "
            <> cbor.reject_rule(error)
          }
      }
      case got == line {
        True -> rng
        False ->
          panic as {
            "fixture mismatch at case "
            <> int.to_string(i)
            <> ": got "
            <> got
            <> " want "
            <> line
          }
      }
    },
  )
}

/// Structural equality that ignores map entry order (maps re-sort on encode).
fn value_equal(a: Value, b: Value) -> Bool {
  case a, b {
    cbor.Uint(x), cbor.Uint(y) -> x == y
    cbor.Nint(x), cbor.Nint(y) -> x == y
    cbor.Bytes(x), cbor.Bytes(y) -> x == y
    cbor.Text(x), cbor.Text(y) -> x == y
    cbor.Array(xs), cbor.Array(ys) -> list_equal(xs, ys)
    cbor.Map(xs), cbor.Map(ys) -> entries_equal(xs, ys)
    cbor.Tag(t1, x), cbor.Tag(t2, y) -> t1 == t2 && value_equal(x, y)
    cbor.Float(x), cbor.Float(y) -> x == y
    cbor.Bool(x), cbor.Bool(y) -> x == y
    cbor.Null, cbor.Null -> True
    cbor.Undefined, cbor.Undefined -> True
    cbor.Simple(x), cbor.Simple(y) -> x == y
    _, _ -> False
  }
}

fn list_equal(a: List(Value), b: List(Value)) -> Bool {
  list.length(a) == list.length(b)
  && list.all(list.zip(a, b), fn(pair) { value_equal(pair.0, pair.1) })
}

fn entries_equal(a: List(#(Value, Value)), b: List(#(Value, Value))) -> Bool {
  list.length(a) == list.length(b)
  && list.all(a, fn(entry) {
    list.any(b, fn(other) {
      value_equal(entry.0, other.0) && value_equal(entry.1, other.1)
    })
  })
}
