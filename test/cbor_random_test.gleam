//// Fixed-seed random test: the documented generator must produce the
//// committed fixture file's hex values.

import cbor_gleam as cbor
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
        Ok(_) -> Nil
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
