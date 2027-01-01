//// Tests for `encode_with` / `try_encode_with` key ordering and duplicate
//// key options, canonical defaults, non-finite float encoding, and the
//// integer conversion helpers.

import cbor_gleam as cbor
import cbor_vectors
import gleam/list

fn hex_bytes(hex: String) -> BitArray {
  let assert Ok(bytes) = cbor_vectors.hex_decode(hex)
  bytes
}

fn hex_of(value: cbor.Value) -> String {
  cbor_vectors.hex_encode(cbor.encode(value))
}

pub fn key_order_modes_produce_expected_orders_test() {
  // Encoded keys: Uint(24) -> "1818" (2 bytes), Text("") -> "60" (1 byte).
  // GivenOrder and Core both place Uint(24) before Text("") here, whereas
  // LengthFirst puts the 1-byte key Text("") first.
  let value =
    cbor.Map([
      #(cbor.Uint(24), cbor.Uint(1)),
      #(cbor.Text(""), cbor.Uint(2)),
    ])
  assert cbor_vectors.hex_encode(cbor.encode_with(
      value,
      cbor.EncodeOptions(cbor.GivenOrder, True),
    ))
    == "a21818016002"
  assert cbor_vectors.hex_encode(cbor.encode_with(
      value,
      cbor.EncodeOptions(cbor.Core, True),
    ))
    == "a21818016002"
  assert cbor_vectors.hex_encode(cbor.encode_with(
      value,
      cbor.canonical_encode_options(),
    ))
    == "a26002181801"
}

pub fn given_order_and_core_differ_when_input_order_is_not_core_test() {
  // {"bb": 1, "a": 2}: "a" (6161) sorts before "bb" (626262) bytewise, and is
  // shorter, so both Core and LengthFirst reorder while GivenOrder does not.
  let value =
    cbor.Map([
      #(cbor.Text("bb"), cbor.Uint(1)),
      #(cbor.Text("a"), cbor.Uint(2)),
    ])
  assert cbor_vectors.hex_encode(cbor.encode_with(
      value,
      cbor.EncodeOptions(cbor.GivenOrder, True),
    ))
    == "a262626201616102"
  assert cbor_vectors.hex_encode(cbor.encode_with(
      value,
      cbor.EncodeOptions(cbor.Core, True),
    ))
    == "a261610262626201"
  assert cbor.decode(hex_bytes("a262626201616102")) == Ok(value)
}

pub fn canonical_options_match_default_encode_and_try_encode_test() {
  let values = [
    cbor.Map([
      #(cbor.Text("aa"), cbor.Uint(4)),
      #(cbor.Uint(100), cbor.Uint(1)),
      #(cbor.Text("z"), cbor.Uint(3)),
    ]),
    cbor.Array([
      cbor.Uint(1),
      cbor.nint(-10),
      cbor.Text("hello"),
      cbor.Float(1.5),
    ]),
    cbor.Map([]),
    cbor.Simple(19),
  ]
  assert cbor.general_encode_options()
    == cbor.EncodeOptions(cbor.GivenOrder, False)
  assert cbor.canonical_encode_options()
    == cbor.EncodeOptions(cbor.LengthFirst, True)
  list.each(values, fn(value) {
    assert cbor.encode(value)
      == cbor.encode_with(value, cbor.canonical_encode_options())
    assert cbor.try_encode(value)
      == cbor.try_encode_with(value, cbor.canonical_encode_options())
  })
}

pub fn duplicate_keys_allowed_or_rejected_by_options_test() {
  let dup =
    cbor.Map([
      #(cbor.Text("a"), cbor.Uint(1)),
      #(cbor.Text("a"), cbor.Uint(2)),
    ])
  assert cbor.try_encode(dup) == Error(cbor.DuplicateMapKey)
  assert cbor.try_encode_with(dup, cbor.canonical_encode_options())
    == Error(cbor.DuplicateMapKey)

  let general = cbor.general_encode_options()
  assert cbor_vectors.hex_encode(cbor.encode_with(dup, general))
    == "a2616101616102"
  assert cbor.decode(cbor.encode_with(dup, general)) == Ok(dup)

  assert cbor.try_encode_with(dup, cbor.EncodeOptions(cbor.Core, False))
    == Ok(hex_bytes("a2616101616102"))
  assert cbor.try_encode_with(dup, general) == Ok(hex_bytes("a2616101616102"))
}

pub fn non_finite_floats_encode_as_canonical_half_precision_test() {
  assert hex_of(cbor.NaN) == "f97e00"
  assert hex_of(cbor.PositiveInfinity) == "f97c00"
  assert hex_of(cbor.NegativeInfinity) == "f9fc00"
  assert hex_of(cbor.Array([cbor.NaN])) == "81f97e00"
  assert hex_of(
      cbor.Array([cbor.NaN, cbor.PositiveInfinity, cbor.NegativeInfinity]),
    )
    == "83f97e00f97c00f9fc00"

  assert cbor.try_encode(cbor.NaN) == Ok(hex_bytes("f97e00"))
  assert cbor.try_encode(cbor.PositiveInfinity) == Ok(hex_bytes("f97c00"))
  assert cbor.try_encode(cbor.NegativeInfinity) == Ok(hex_bytes("f9fc00"))

  let general = cbor.general_encode_options()
  assert cbor.try_encode_with(cbor.NaN, general) == Ok(hex_bytes("f97e00"))
  assert cbor.try_encode_with(cbor.PositiveInfinity, general)
    == Ok(hex_bytes("f97c00"))
  assert cbor.try_encode_with(cbor.NegativeInfinity, general)
    == Ok(hex_bytes("f9fc00"))
  assert cbor_vectors.hex_encode(cbor.encode_with(cbor.NaN, general))
    == "f97e00"
}

pub fn from_int_and_to_int_helpers_test() {
  assert cbor.from_int(-1) == cbor.Nint(0)
  assert cbor.from_int(-100) == cbor.Nint(99)
  assert cbor.from_int(0) == cbor.Uint(0)
  assert cbor.from_int(1_000_000) == cbor.Uint(1_000_000)

  assert cbor.to_int(cbor.Nint(23)) == Ok(-24)
  assert cbor.to_int(cbor.Uint(42)) == Ok(42)
  assert cbor.to_int(cbor.Text("x")) == Error(Nil)
  assert cbor.to_int(cbor.Float(1.0)) == Error(Nil)

  let boundaries = [0, 23, -24, 255, -256, 65_535, -65_536, 1_000_000]
  assert list.map(boundaries, fn(n) { cbor.to_int(cbor.from_int(n)) })
    == list.map(boundaries, Ok)
}

@target(erlang)
pub fn from_int_min_u64_magnitude_boundary_on_erlang_test() {
  assert cbor.from_int(-0xFFFF_FFFF_FFFF_FFFF)
    == cbor.Nint(0xFFFF_FFFF_FFFF_FFFE)
  assert cbor.from_int(-0x1_0000_0000_0000_0000)
    == cbor.Nint(0xFFFF_FFFF_FFFF_FFFF)
}

pub fn try_encode_with_rejects_out_of_range_arguments_test() {
  assert cbor.try_encode_with(cbor.Uint(-1), cbor.general_encode_options())
    == Error(cbor.ArgumentOutOfRange(-1))
  assert cbor.try_encode_with(cbor.Nint(-1), cbor.general_encode_options())
    == Error(cbor.ArgumentOutOfRange(-1))
}
