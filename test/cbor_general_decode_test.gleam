//// General-mode decode tests: well-formed CBOR that is non-canonical or uses
//// indefinite-length items, plus sequence/stream helpers and cross-target
//// safe-integer boundaries.

import cbor_gleam as cbor
import cbor_vectors
import gleam/list
import gleam/string

fn hex_bytes(hex: String) -> BitArray {
  let assert Ok(bytes) = cbor_vectors.hex_decode(hex)
  bytes
}

fn must_decode_general(hex: String) -> cbor.Value {
  let assert Ok(value) = cbor.decode(hex_bytes(hex))
  value
}

pub fn non_shortest_forms_accepted_by_general_decode_test() {
  assert cbor.decode(hex_bytes("1801")) == Ok(cbor.Uint(1))
  assert cbor.decode_strict(hex_bytes("1801")) == Error(cbor.NonShortestForm)

  assert cbor.decode(hex_bytes("190017")) == Ok(cbor.Uint(23))
  assert cbor.decode_strict(hex_bytes("190017")) == Error(cbor.NonShortestForm)

  let array_hex = "9803010203"
  let array_value = cbor.Array([cbor.Uint(1), cbor.Uint(2), cbor.Uint(3)])
  assert cbor.decode(hex_bytes(array_hex)) == Ok(array_value)
  assert cbor.decode_strict(hex_bytes(array_hex)) == Error(cbor.NonShortestForm)

  assert cbor.decode(hex_bytes("fb3ff8000000000000")) == Ok(cbor.Float(1.5))
  assert cbor.decode_strict(hex_bytes("fb3ff8000000000000"))
    == Error(cbor.NonShortestForm)

  // Half 0x4000 is 2.0 (exact and already shortest in half precision).
  assert cbor.decode(hex_bytes("f94000")) == Ok(cbor.Float(2.0))
  assert cbor.decode_strict(hex_bytes("f94000")) == Ok(cbor.Float(2.0))
  // 3.0 as a 32-bit float is non-shortest; half f94200 is shorter.
  assert cbor.decode(hex_bytes("fa40400000")) == Ok(cbor.Float(3.0))
  assert cbor.decode_strict(hex_bytes("fa40400000"))
    == Error(cbor.NonShortestForm)
}

pub fn unsorted_map_general_preserves_input_order_test() {
  let expected =
    cbor.Map([
      #(cbor.Text("aa"), cbor.Uint(1)),
      #(cbor.Text("z"), cbor.Uint(2)),
    ])
  assert cbor.decode(hex_bytes("a262616101617a02")) == Ok(expected)
  assert cbor.decode_strict(hex_bytes("a262616101617a02"))
    == Error(cbor.MapKeysMisordered)
}

pub fn duplicate_keys_general_preserves_pair_order_test() {
  let expected =
    cbor.Map([
      #(cbor.Text("a"), cbor.Uint(1)),
      #(cbor.Text("a"), cbor.Uint(2)),
    ])
  assert cbor.decode(hex_bytes("a2616101616102")) == Ok(expected)
  assert cbor.decode_strict(hex_bytes("a2616101616102"))
    == Error(cbor.DuplicateKey)
}

pub fn indefinite_items_decode_in_general_mode_test() {
  assert must_decode_general("9f0102ff")
    == cbor.Array([cbor.Uint(1), cbor.Uint(2)])
  assert must_decode_general("5f42010243030405ff")
    == cbor.Bytes(<<1, 2, 3, 4, 5>>)
  assert must_decode_general("7f62c3a964f09f9880ff") == cbor.Text("é😀")
  assert must_decode_general("bf616101616202ff")
    == cbor.Map([
      #(cbor.Text("a"), cbor.Uint(1)),
      #(cbor.Text("b"), cbor.Uint(2)),
    ])
  assert must_decode_general("9fff") == cbor.Array([])
  assert must_decode_general("5fff") == cbor.Bytes(<<>>)
  assert must_decode_general("9f5f41014102ffff")
    == cbor.Array([cbor.Bytes(<<1, 2>>)])
}

pub fn indefinite_definite_re_encodes_canonically_test() {
  assert cbor_vectors.hex_encode(
      cbor.encode(must_decode_general("5f42010243030405ff")),
    )
    == "450102030405"
  assert cbor_vectors.hex_encode(
      cbor.encode(must_decode_general("7f62c3a964f09f9880ff")),
    )
    == "66c3a9f09f9880"
  assert cbor_vectors.hex_encode(cbor.encode(must_decode_general("9f0102ff")))
    == "820102"
}

pub fn indefinite_items_rejected_by_strict_decode_test() {
  assert cbor.decode_strict(hex_bytes("9f0102ff"))
    == Error(cbor.IndefiniteLength)
  assert cbor.decode_strict(hex_bytes("5f42010243030405ff"))
    == Error(cbor.IndefiniteLength)
  assert cbor.decode_strict(hex_bytes("7f62c3a964f09f9880ff"))
    == Error(cbor.IndefiniteLength)
  assert cbor.decode_strict(hex_bytes("bf616101616202ff"))
    == Error(cbor.IndefiniteLength)
}

pub fn nested_indefinite_chunk_is_malformed_test() {
  case cbor.decode(hex_bytes("5f5f4101ffff")) {
    Error(_) -> Nil
    Ok(_) -> panic as "nested indefinite byte-string chunk must be rejected"
  }
}

pub fn split_utf8_across_indefinite_text_chunks_rejected_test() {
  assert cbor.decode(hex_bytes("7f61c361a9ff")) == Error(cbor.InvalidUtf8)
}

pub fn truncated_indefinite_items_return_eof_test() {
  assert cbor.decode(hex_bytes("9f01")) == Error(cbor.UnexpectedEof)
  assert cbor.decode(hex_bytes("5f4101")) == Error(cbor.UnexpectedEof)
}

pub fn bare_break_rejected_in_both_modes_test() {
  assert cbor.decode(hex_bytes("ff")) == Error(cbor.BareBreak)
  assert cbor.decode_strict(hex_bytes("ff")) == Error(cbor.BareBreak)
}

pub fn indefinite_nesting_depth_limit_enforced_test() {
  let deep_indefinite =
    string.join(list.repeat("9f", 129), "")
    <> "00"
    <> string.join(list.repeat("ff", 129), "")
  assert cbor.decode(hex_bytes(deep_indefinite))
    == Error(cbor.DepthLimitExceeded)
}

pub fn non_finite_floats_general_decode_and_canonical_reencode_test() {
  assert cbor.decode(hex_bytes("f97e00")) == Ok(cbor.NaN)
  assert hex_of_encoded("f97e00") == "f97e00"
  assert cbor.decode_strict(hex_bytes("f97e00")) == Error(cbor.NonFiniteFloat)

  assert cbor.decode(hex_bytes("f97c00")) == Ok(cbor.PositiveInfinity)
  assert cbor.decode_strict(hex_bytes("f97c00")) == Error(cbor.NonFiniteFloat)

  assert cbor.decode(hex_bytes("f9fc00")) == Ok(cbor.NegativeInfinity)
  assert cbor.decode_strict(hex_bytes("f9fc00")) == Error(cbor.NonFiniteFloat)

  assert cbor.decode(hex_bytes("fb7ff0000000000000"))
    == Ok(cbor.PositiveInfinity)
  assert hex_of_encoded("fb7ff0000000000000") == "f97c00"

  assert cbor.decode(hex_bytes("f97e01")) == Ok(cbor.NaN)
  assert hex_of_encoded("f97e01") == "f97e00"
  assert cbor.decode(hex_bytes("fb7ff8000000000001")) == Ok(cbor.NaN)
  assert hex_of_encoded("fb7ff8000000000001") == "f97e00"
}

fn hex_of_encoded(input_hex: String) -> String {
  let assert Ok(value) = cbor.decode(hex_bytes(input_hex))
  cbor_vectors.hex_encode(cbor.encode(value))
}

pub fn rfc8949_appendix_a_and_real_encoder_nested_indefinite_test() {
  // RFC 8949 Appendix A indefinite-length byte string `_bytes 0102030405`.
  assert must_decode_general("5f42010243030405ff")
    == cbor.Bytes(<<1, 2, 3, 4, 5>>)
  // Nested indefinite map with indefinite bytes and array values; verified
  // with Python cbor2.loads -> {'a': b'\x01\x02', 'b': [1, [2, 3]]}.
  let expected =
    cbor.Map([
      #(cbor.Text("a"), cbor.Bytes(<<1, 2>>)),
      #(
        cbor.Text("b"),
        cbor.Array([cbor.Uint(1), cbor.Array([cbor.Uint(2), cbor.Uint(3)])]),
      ),
    ])
  let hex = "bf61615f41014102ff61629f01820203ffff"
  assert must_decode_general(hex) == expected
  // Canonical re-encoding matches the definite form accepted by cbor2.
  assert cbor_vectors.hex_encode(cbor.encode(expected))
    == cbor_vectors.hex_encode(cbor.encode(must_decode_general(hex)))
  // Real encoder definite output for [1, [2, 3], "ab", h'0102'].
  assert must_decode_general("8401820203626162420102")
    == cbor.Array([
      cbor.Uint(1),
      cbor.Array([cbor.Uint(2), cbor.Uint(3)]),
      cbor.Text("ab"),
      cbor.Bytes(<<1, 2>>),
    ])
}

pub fn decode_one_returns_value_and_remaining_bytes_test() {
  let assert Ok(#(value, rest)) = cbor.decode_one(hex_bytes("0102"))
  assert value == cbor.Uint(1)
  let assert <<0x02>> = rest
  assert cbor.decode_one(hex_bytes("")) == Error(cbor.UnexpectedEof)
}

pub fn decode_all_decodes_cbor_sequences_test() {
  assert cbor.decode_all(hex_bytes("")) == Ok([])
  assert cbor.decode_all(hex_bytes("010203"))
    == Ok([cbor.Uint(1), cbor.Uint(2), cbor.Uint(3)])
  assert cbor.decode_all(hex_bytes("01f6")) == Ok([cbor.Uint(1), cbor.Null])
  assert cbor.decode_all(hex_bytes("9f0102ff05"))
    == Ok([cbor.Array([cbor.Uint(1), cbor.Uint(2)]), cbor.Uint(5)])
}

pub fn decode_rejects_trailing_data_in_general_mode_test() {
  assert cbor.decode(hex_bytes("0102")) == Error(cbor.TrailingData)
}

pub fn reserved_simple_value_ai24_below_32_rejected_in_both_modes_test() {
  assert cbor.decode(hex_bytes("f800")) == Error(cbor.ReservedSimpleValue)
  assert cbor.decode_strict(hex_bytes("f800"))
    == Error(cbor.ReservedSimpleValue)
  assert cbor.decode(hex_bytes("f814")) == Error(cbor.ReservedSimpleValue)
  assert cbor.decode_strict(hex_bytes("f814"))
    == Error(cbor.ReservedSimpleValue)
}

pub fn max_safe_integer_decodes_and_roundtrips_test() {
  let hex = "1b001fffffffffffff"
  assert cbor.decode(hex_bytes(hex)) == Ok(cbor.Uint(9_007_199_254_740_991))
  let value = must_decode_general(hex)
  assert cbor_vectors.hex_encode(cbor.encode(value)) == hex
  assert cbor_vectors.hex_encode(cbor.encode_with(
      value,
      cbor.canonical_encode_options(),
    ))
    == hex
}

@target(erlang)
pub fn uint_above_safe_range_decodes_on_erlang_test() {
  assert cbor.decode(hex_bytes("1b0020000000000000"))
    == Ok(cbor.Uint(0x0020_0000_0000_0000))
}

@target(javascript)
pub fn uint_above_safe_range_rejected_on_javascript_test() {
  assert cbor.decode(hex_bytes("1b0020000000000000"))
    == Error(cbor.IntegerOutOfRange)
}
