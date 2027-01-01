//// Shared-vector harness: every case in `vectors/cbor/*.json` must pass.
//// Positive vectors decode with general `decode` and round-trip through
//// canonical `encode`; negative vectors assert strict rejection via
//// `decode_strict` (general `decode` intentionally accepts non-canonical CBOR).
////
//// NOTE: vectors are the contract; never edit them to fit this implementation.

import cbor_gleam as cbor
import cbor_vectors
import gleam/list

pub fn positive_vectors_encode_and_decode_to_canonical_bytes_test() {
  let vectors = cbor_vectors.load_vectors()
  assert list.any(vectors, fn(v) { v.valid })
  vectors
  |> list.filter(fn(v) { v.valid && vector_supported_on_target(v.name) })
  |> list.each(fn(vector) {
    let assert Ok(decoded_json) = vector.decoded
    let value = cbor_vectors.value_from_json(decoded_json)
    let encoded = cbor_vectors.hex_encode(cbor.encode(value))
    let expected = cbor_vectors.hex_encode(vector.bytes)
    case encoded == expected {
      True -> Nil
      False ->
        panic as {
          "encode mismatch: "
          <> vector.name
          <> " got "
          <> encoded
          <> " want "
          <> expected
        }
    }
    case cbor.decode(vector.bytes) {
      Error(error) ->
        panic as {
          "decode rejected valid input: "
          <> vector.name
          <> " rule "
          <> cbor.reject_rule(error)
        }
      Ok(roundtrip) ->
        case cbor_vectors.hex_encode(cbor.encode(roundtrip)) == expected {
          True -> Nil
          False ->
            panic as { "decode/encode round-trip drifted: " <> vector.name }
        }
    }
  })
}

pub fn negative_vectors_are_rejected_with_their_rule_test() {
  let vectors = cbor_vectors.load_vectors()
  assert list.any(vectors, fn(v) { !v.valid })
  vectors
  |> list.filter(fn(v) { !v.valid })
  |> list.each(fn(vector) {
    let assert Ok(expected_rule) = vector.reject_rule
    case cbor.decode_strict(vector.bytes) {
      Ok(_) -> panic as { "expected rejection, decoded fine: " <> vector.name }
      Error(error) ->
        case cbor.reject_rule(error) == expected_rule {
          True -> Nil
          False ->
            panic as {
              "rejected under the wrong rule: "
              <> vector.name
              <> " got "
              <> cbor.reject_rule(error)
              <> " want "
              <> expected_rule
            }
        }
    }
  })
}

// On JavaScript, JSON numbers are IEEE-754 doubles: `0.0` loses its float
// spelling and parses as integer `0`, and `2^64 - 1` exceeds the exact
// `2^53 - 1` safe-integer range of Gleam `Int` on JavaScript (rejected as
// `IntegerOutOfRange` on decode, tested separately).
@target(erlang)
fn vector_supported_on_target(name: String) -> Bool {
  let _ = name
  True
}

@target(javascript)
fn vector_supported_on_target(name: String) -> Bool {
  name != "float-zero.json" && name != "int-uint64-max.json"
}
