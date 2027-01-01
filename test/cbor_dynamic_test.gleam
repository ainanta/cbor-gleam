//// Tests for `to_dynamic` and `decode_with` across Erlang and JavaScript.

import cbor_gleam as cbor
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode as ddecode
import gleam/list
import gleam/option.{None, Some}

pub type Person {
  Person(name: String, age: Int, tags: List(String))
}

fn person_decoder() -> ddecode.Decoder(Person) {
  {
    use name <- ddecode.field("name", ddecode.string)
    use age <- ddecode.field("age", ddecode.int)
    use tags <- ddecode.field("tags", ddecode.list(ddecode.string))
    ddecode.success(Person(name:, age:, tags:))
  }
}

pub fn decode_with_person_canonical_map_test() {
  let value =
    cbor.Map([
      #(cbor.Text("name"), cbor.Text("Ada")),
      #(cbor.Text("age"), cbor.Uint(36)),
      #(
        cbor.Text("tags"),
        cbor.Array([cbor.Text("math"), cbor.Text("computing")]),
      ),
    ])
  let assert Ok(person) = cbor.decode_with(cbor.encode(value), person_decoder())
  assert person == Person("Ada", 36, ["math", "computing"])
}

pub fn decode_with_person_non_canonical_map_test() {
  // Unsorted keys and non-shortest integer length are accepted by general decode.
  let value =
    cbor.Map([
      #(cbor.Text("tags"), cbor.Array([cbor.Text("x"), cbor.Text("y")])),
      #(cbor.Text("age"), cbor.Uint(7)),
      #(cbor.Text("name"), cbor.Text("Grace")),
    ])
  let bytes = cbor.encode_with(value, cbor.general_encode_options())
  let assert Ok(person) = cbor.decode_with(bytes, person_decoder())
  assert person == Person("Grace", 7, ["x", "y"])

  // Non-shortest 16-bit encoding of 7 (`19 0007`) inside {"name": "Lin", "age": ..., "tags": []}.
  let non_shortest = <<
    0xa3,
    0x64,
    "name",
    0x63,
    "Lin",
    0x63,
    "age",
    0x19,
    0x00,
    0x07,
    0x64,
    "tags",
    0x80,
  >>
  let assert Ok(person2) = cbor.decode_with(non_shortest, person_decoder())
  assert person2 == Person("Lin", 7, [])
}

pub fn nint_and_uint_integer_mapping_test() {
  assert ddecode.run(cbor.to_dynamic(cbor.Nint(0)), ddecode.int) == Ok(-1)
  assert ddecode.run(cbor.to_dynamic(cbor.Nint(99)), ddecode.int) == Ok(-100)
  assert ddecode.run(cbor.to_dynamic(cbor.Uint(24)), ddecode.int) == Ok(24)

  assert cbor.decode_with(<<0x20>>, ddecode.int) == Ok(-1)
  assert cbor.decode_with(<<0x18, 0x18>>, ddecode.int) == Ok(24)
  assert cbor.decode_with(<<0x3b, 0, 0, 0, 0, 0, 0, 0, 0>>, ddecode.int)
    == Ok(-1)

  let encoded_negative = cbor.encode(cbor.from_int(-123_456))
  assert cbor.decode_with(encoded_negative, ddecode.int) == Ok(-123_456)
}

pub fn to_dynamic_all_branches_test() {
  assert ddecode.run(
      cbor.to_dynamic(cbor.Bytes(<<1, 2, 3>>)),
      ddecode.bit_array,
    )
    == Ok(<<1, 2, 3>>)
  assert ddecode.run(cbor.to_dynamic(cbor.Text("hello")), ddecode.string)
    == Ok("hello")
  assert ddecode.run(
      cbor.to_dynamic(cbor.Array([cbor.Uint(1), cbor.Uint(2), cbor.Uint(3)])),
      ddecode.list(ddecode.int),
    )
    == Ok([1, 2, 3])
  assert ddecode.run(cbor.to_dynamic(cbor.Bool(True)), ddecode.bool) == Ok(True)
  assert ddecode.run(cbor.to_dynamic(cbor.Bool(False)), ddecode.bool)
    == Ok(False)
  assert ddecode.run(cbor.to_dynamic(cbor.Null), ddecode.optional(ddecode.int))
    == Ok(None)
  assert ddecode.run(
      cbor.to_dynamic(cbor.Undefined),
      ddecode.optional(ddecode.int),
    )
    == Ok(None)
  assert ddecode.run(cbor.to_dynamic(cbor.Simple(16)), ddecode.int) == Ok(16)
  assert ddecode.run(cbor.to_dynamic(cbor.Simple(255)), ddecode.int) == Ok(255)
  assert ddecode.run(cbor.to_dynamic(cbor.Float(1.25)), ddecode.float)
    == Ok(1.25)
  assert ddecode.run(cbor.to_dynamic(cbor.NaN), ddecode.string) == Ok("NaN")
  assert ddecode.run(cbor.to_dynamic(cbor.PositiveInfinity), ddecode.string)
    == Ok("Infinity")
  assert ddecode.run(cbor.to_dynamic(cbor.NegativeInfinity), ddecode.string)
    == Ok("-Infinity")

  // Tag maps to a two-element list [tag, inner].
  let tagged = cbor.Tag(24, cbor.Text("inner"))
  assert ddecode.run(cbor.to_dynamic(tagged), ddecode.list(ddecode.dynamic))
    == Ok([dynamic.int(24), dynamic.string("inner")])
}

pub fn tag_and_dict_decoders_test() {
  let tagged = cbor.Tag(100, cbor.Uint(7))
  assert cbor.decode_with(cbor.encode(tagged), ddecode.list(ddecode.int))
    == Ok([100, 7])
  let dynamic_list_decoder = ddecode.list(ddecode.dynamic)
  let assert Ok(items) =
    ddecode.run(cbor.to_dynamic(tagged), dynamic_list_decoder)
  assert list.length(items) == 2

  let int_map =
    cbor.Map([
      #(cbor.Uint(1), cbor.Uint(10)),
      #(cbor.Uint(2), cbor.Uint(20)),
    ])
  let assert Ok(decoded_dict) =
    cbor.decode_with(
      cbor.encode(int_map),
      ddecode.dict(ddecode.int, ddecode.int),
    )
  assert dict.size(decoded_dict) == 2
  assert dict.get(decoded_dict, 1) == Ok(10)
  assert dict.get(decoded_dict, 2) == Ok(20)

  // Non-finite float CBOR bytes round-trip to their canonical strings.
  assert cbor.decode_with(<<0xf9, 0x7e, 0x00>>, ddecode.string) == Ok("NaN")
  assert cbor.decode_with(<<0xf9, 0x7c, 0x00>>, ddecode.string)
    == Ok("Infinity")
  assert cbor.decode_with(<<0xf9, 0xfc, 0x00>>, ddecode.string)
    == Ok("-Infinity")
}

pub fn decode_with_null_and_undefined_from_cbor_test() {
  assert cbor.decode_with(<<0xf6>>, ddecode.optional(ddecode.int)) == Ok(None)
  assert cbor.decode_with(<<0xf7>>, ddecode.optional(ddecode.int)) == Ok(None)
  assert cbor.decode_with(<<0xf5>>, ddecode.bool) == Ok(True)
}

pub fn decode_with_invalid_cbor_error_test() {
  // Truncated uint8 (`0x18` with no following argument byte) -> UnexpectedEof.
  let assert Error(errors) = cbor.decode_with(<<0x18>>, ddecode.int)
  assert list.length(errors) >= 1
  let assert [first, ..] = errors
  assert first.expected == "valid CBOR data item"
  assert first.found == "UnexpectedEof"
  assert first.path == []

  // Bare break byte -> BareBreak, even when the decoder would otherwise succeed.
  let assert Error(break_errors) =
    cbor.decode_with(<<0xff>>, ddecode.success(1))
  assert list.length(break_errors) >= 1
  let assert [break_first, ..] = break_errors
  assert break_first.found == "BareBreak"
  assert break_first.path == []
}

pub fn decode_with_wrong_type_and_missing_field_errors_test() {
  let wrong_type = cbor.Map([#(cbor.Text("age"), cbor.Text("not an int"))])
  let age_decoder = {
    use age <- ddecode.field("age", ddecode.int)
    ddecode.success(age)
  }
  let assert Error(type_errors) =
    cbor.decode_with(cbor.encode(wrong_type), age_decoder)
  assert list.length(type_errors) >= 1

  let missing_decoder = {
    use missing <- ddecode.field("missing", ddecode.int)
    ddecode.success(missing)
  }
  let assert Error(missing_errors) =
    cbor.decode_with(cbor.encode(wrong_type), missing_decoder)
  assert list.length(missing_errors) >= 1

  assert ddecode.run(
      cbor.to_dynamic(cbor.Uint(5)),
      ddecode.optional(ddecode.int),
    )
    == Ok(Some(5))
}
