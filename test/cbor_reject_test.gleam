//// Independent rejection tests: duplicate keys, non-shortest form, indefinite
//// length, plus structural malformed cases. Each rule gets its own test.

import cbor_gleam as cbor
import cbor_vectors

fn must_reject_decode(hex: String) -> cbor.CborError {
  let assert Ok(bytes) = cbor_vectors.hex_decode(hex)
  case cbor.decode_strict(bytes) {
    Ok(_) -> panic as { "expected rejection: " <> hex }
    Error(error) -> error
  }
}

pub fn decode_rejects_duplicate_map_keys_test() {
  // {"a": 1, "a": 2}: both keys encode to 6161.
  assert must_reject_decode("a2616101616102") == cbor.DuplicateKey
}

pub fn decode_rejects_non_shortest_int_test() {
  // 23 with a one-byte argument; 24 with a two-byte argument.
  assert must_reject_decode("1817") == cbor.NonShortestForm
  assert must_reject_decode("190018") == cbor.NonShortestForm
}

pub fn decode_rejects_non_shortest_length_test() {
  // Array of 3 items with a one-byte length argument.
  assert must_reject_decode("9803010203") == cbor.NonShortestForm
}

pub fn decode_rejects_non_shortest_float_test() {
  // 1.5 as a double; the half form f93e00 is shorter and round-trips.
  assert must_reject_decode("fb3ff8000000000000") == cbor.NonShortestForm
  // 1.5 as a single; the half form is shorter still.
  assert must_reject_decode("fa3fc00000") == cbor.NonShortestForm
}

pub fn decode_rejects_indefinite_length_test() {
  assert must_reject_decode("9f0102ff") == cbor.IndefiniteLength
  assert must_reject_decode("5f41014102ff") == cbor.IndefiniteLength
  assert must_reject_decode("7f6161ff") == cbor.IndefiniteLength
  assert must_reject_decode("bf616101ff") == cbor.IndefiniteLength
}

pub fn decode_rejects_bare_break_test() {
  assert must_reject_decode("ff") == cbor.BareBreak
}

pub fn decode_rejects_misordered_map_keys_test() {
  // {"aa": 1, "z": 2} puts a 3-byte key before a 2-byte key.
  assert must_reject_decode("a262616101617a02") == cbor.MapKeysMisordered
}

pub fn decode_rejects_nan_and_infinity_test() {
  // Half-precision Infinity and double-precision NaN have no legal encoding.
  assert must_reject_decode("f97c00") == cbor.NonFiniteFloat
  assert must_reject_decode("fb7ff0000000000000") == cbor.NonFiniteFloat
}

pub fn decode_rejects_reserved_ai_and_simple_test() {
  // ai 28..=30 are reserved; ai 31 on major 0 is not indefinite-length.
  assert must_reject_decode("1c") == cbor.ReservedAdditionalInfo
  assert must_reject_decode("1f") == cbor.ReservedAdditionalInfo
  // Simple value 20 encoded via ai 24 collides with false.
  assert must_reject_decode("f814") == cbor.ReservedSimpleValue
}

pub fn decode_rejects_trailing_bytes_test() {
  assert must_reject_decode("0000") == cbor.TrailingData
}

pub fn decode_rejects_deep_nesting_test() {
  // 129 nested one-element arrays exceed the depth limit of 128.
  let assert Ok(deep) =
    cbor_vectors.hex_decode(string_repeat("81", 129) <> "00")
  assert cbor.decode_strict(deep) == Error(cbor.DepthLimitExceeded)
}

fn string_repeat(unit: String, times: Int) -> String {
  case times <= 0 {
    True -> ""
    False -> unit <> string_repeat(unit, times - 1)
  }
}

pub fn decode_rejects_invalid_utf8_test() {
  // Text string of length 1 holding 0xff is not valid UTF-8.
  assert must_reject_decode("61ff") == cbor.InvalidUtf8
}

pub fn roundtrip_spot_checks_test() {
  let assert Ok(bytes) =
    cbor_vectors.hex_decode("a50a002002186401617a0362616104")
  let assert Ok(value) = cbor.decode(bytes)
  assert cbor.encode(value) == bytes
}

pub fn nint_helper_uses_mathematical_value_test() {
  assert cbor.nint(-1) == cbor.Nint(0)
  assert cbor.nint(-2) == cbor.Nint(1)
  assert cbor.nint(-24) == cbor.Nint(23)
  assert cbor_vectors.hex_encode(cbor.encode(cbor.nint(-1))) == "20"
  assert cbor_vectors.hex_encode(cbor.encode(cbor.nint(-100))) == "3863"
}

pub fn try_encode_reports_encode_errors_test() {
  assert cbor.try_encode(cbor.Uint(-1)) == Error(cbor.ArgumentOutOfRange(-1))
  assert cbor.try_encode(cbor.Nint(-1)) == Error(cbor.ArgumentOutOfRange(-1))
  assert cbor.try_encode(cbor.Tag(-1, cbor.Null))
    == Error(cbor.ArgumentOutOfRange(-1))
  assert cbor.try_encode(cbor.Simple(20)) == Error(cbor.InvalidSimpleValue(20))
  let dup =
    cbor.Map([
      #(cbor.Text("a"), cbor.Uint(1)),
      #(cbor.Text("a"), cbor.Uint(2)),
    ])
  assert cbor.try_encode(dup) == Error(cbor.DuplicateMapKey)
  assert cbor.try_encode(cbor.Map([#(cbor.Text("a"), cbor.Uint(1))]))
    == Ok(<<0xA1, 0x61, 0x61, 0x01>>)
}

pub fn try_encode_matches_encode_test() {
  let value =
    cbor.Array([
      cbor.Uint(0),
      cbor.nint(-25),
      cbor.Bytes(<<1, 2>>),
      cbor.Text("hé"),
      cbor.Float(1.5),
      cbor.Bool(True),
      cbor.Simple(32),
    ])
  assert cbor.try_encode(value) == Ok(cbor.encode(value))
}

pub fn encode_sorts_map_keys_length_first_test() {
  // NOTE: the encoder owns key ordering; callers pass logical order.
  let value =
    cbor.Map([
      #(cbor.Text("aa"), cbor.Uint(4)),
      #(cbor.Uint(100), cbor.Uint(1)),
      #(cbor.Nint(0), cbor.Uint(2)),
      #(cbor.Uint(10), cbor.Uint(0)),
      #(cbor.Text("z"), cbor.Uint(3)),
    ])
  assert cbor_vectors.hex_encode(cbor.encode(value))
    == "a50a002002186401617a0362616104"
}

@target(erlang)
pub fn uint64_max_decodes_on_erlang_test() {
  let assert Ok(bytes) = cbor_vectors.hex_decode("1bffffffffffffffff")
  assert cbor.decode(bytes) == Ok(cbor.Uint(0xFFFF_FFFF_FFFF_FFFF))
}

@target(javascript)
pub fn uint64_max_rejected_above_safe_range_on_javascript_test() {
  let assert Ok(bytes) = cbor_vectors.hex_decode("1bffffffffffffffff")
  assert cbor.decode(bytes) == Error(cbor.IntegerOutOfRange)
}
