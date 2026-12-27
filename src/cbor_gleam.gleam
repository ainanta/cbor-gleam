//// Deterministic CBOR codec.
////
//// Pure Gleam: no NIF, no port, no FFI.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result

/// NOTE: bounds recursion so hostile length-prefixed input cannot overflow the stack.
const max_depth = 128

const max_u64 = 0xFFFF_FFFF_FFFF_FFFF

const sign64 = 0x8000_0000_0000_0000

/// Summary: one CBOR data item; the canonical model every protocol boundary serializes from.
///
/// Invariants:
/// - `Uint`/`Nint`/`Tag` arguments fit in u64 (`0 <= n <= 0xFFFFFFFFFFFFFFFF`);
///   `Nint` stores the encoded argument `n`, representing `-1 - n`.
/// - `Map` entries hold pairwise distinct keys; the encoder sorts but never dedupes.
/// - `Float` never holds NaN or Infinity (no legal encoding exists).
/// - `Simple` admits only `0..=19` and `32..=255`; `20..=31` collide with
///   bool/null/undefined or the reserved range.
pub type Value {
  Uint(Int)
  /// Negative integer, major type 1; stores the encoded argument (value is `-1 - n`).
  Nint(Int)
  Bytes(BitArray)
  Text(String)
  Array(List(Value))
  /// Map as an ordered pair list, major type 5; the order here is logical,
  /// encoding always re-sorts keys length-first.
  Map(List(#(Value, Value)))
  Tag(Int, Value)
  /// Floating point, major type 7; encoded with the shortest width that round-trips exactly.
  Float(Float)
  Bool(Bool)
  Null
  Undefined
  /// Unassigned simple value; see the type-level invariant for admissible ranges.
  Simple(Int)
}

/// Summary: rejection categories of the deterministic decoder.
///
/// Errors: every variant aborts decoding; nothing is recovered or normalized.
pub type CborError {
  UnexpectedEof
  DuplicateKey
  /// An argument, length, or float used more bytes than the shortest form.
  NonShortestForm
  IndefiniteLength
  /// Additional information 28..=30, or 31 on a major type that does not allow it.
  ReservedAdditionalInfo
  BareBreak
  InvalidUtf8
  ReservedSimpleValue
  NonFiniteFloat
  MapKeysMisordered
  DepthLimitExceeded
  TrailingData
}

/// Summary: maps the error onto the shared-vector `reject_rule` vocabulary.
///
/// Returns: one of `duplicate-key` / `non-shortest-form` / `indefinite-length` / `malformed`.
pub fn reject_rule(error: CborError) -> String {
  case error {
    DuplicateKey -> "duplicate-key"
    NonShortestForm -> "non-shortest-form"
    IndefiniteLength -> "indefinite-length"
    UnexpectedEof
    | ReservedAdditionalInfo
    | BareBreak
    | InvalidUtf8
    | ReservedSimpleValue
    | NonFiniteFloat
    | MapKeysMisordered
    | DepthLimitExceeded
    | TrailingData -> "malformed"
  }
}

/// Summary: rejection categories of the encoder.
///
/// Errors: every variant rejects the value; nothing partial is returned.
pub type EncodeError {
  DuplicateMapKey
  /// An argument is outside the u64 range `0..=0xFFFFFFFFFFFFFFFF`.
  ArgumentOutOfRange(Int)
  FloatNotFinite
  InvalidSimpleValue(Int)
}

/// Summary: builds a negative integer `Value` from its mathematical value.
///
/// Params: `value` must lie in `-2^64 ..= -1`; violating that panics, since the
/// resulting `Nint` argument would fall outside u64.
/// Returns: `Nint(-1 - value)`; e.g. `nint(-1)` is `Nint(0)`.
pub fn nint(value: Int) -> Value {
  case value >= -max_u64 - 1 && value <= -1 {
    True -> Nint(-1 - value)
    False -> panic as "cbor: negative integer out of range -2^64 ..= -1"
  }
}

/// Summary: encodes `value` into deterministic CBOR bytes, panicking on invariant violation.
///
/// Params: `value` upholds the `Value` invariants (unique map keys, u64-range
/// arguments, no NaN/Infinity, admissible `Simple` range); violating them panics.
/// Returns: canonical bytes; decoding them reproduces the value.
/// Invariants: shortest arguments only, definite lengths only, map keys
/// sorted length-first by encoded key bytes, floats in the shortest exact
/// round-trip width.
pub fn encode(value: Value) -> BitArray {
  case try_encode(value) {
    Ok(bytes) -> bytes
    Error(error) -> panic as encode_error_message(error)
  }
}

/// Summary: encodes `value` into deterministic CBOR bytes, reporting invariant
/// violations as `EncodeError` instead of panicking.
///
/// Params: `value` is checked against the `Value` invariants.
/// Returns: canonical bytes, identical to `encode` on valid input; `Error(EncodeError)`
/// otherwise (duplicate map keys, out-of-range arguments, NaN/Infinity, bad `Simple`).
pub fn try_encode(value: Value) -> Result(BitArray, EncodeError) {
  encode_value(value)
}

fn encode_error_message(error: EncodeError) -> String {
  case error {
    DuplicateMapKey -> "cbor: duplicate map key"
    ArgumentOutOfRange(_) -> "cbor: argument out of u64 range"
    FloatNotFinite -> "cbor: NaN or Infinity has no legal encoding"
    InvalidSimpleValue(_) ->
      "cbor: Simple value must be in 0..=19 or 32..=255 (reserved range)"
  }
}

fn encode_value(value: Value) -> Result(BitArray, EncodeError) {
  case value {
    Uint(n) -> head(0, n)
    Nint(n) -> head(1, n)
    Bytes(bytes) -> {
      use h <- result.try(head(2, bit_array.byte_size(bytes)))
      Ok(<<h:bits, bytes:bits>>)
    }
    Text(text) -> {
      let bytes = bit_array.from_string(text)
      use h <- result.try(head(3, bit_array.byte_size(bytes)))
      Ok(<<h:bits, bytes:bits>>)
    }
    Array(items) -> {
      use h <- result.try(head(4, list.length(items)))
      use chunks <- result.try(encode_chunks(items, []))
      Ok(bit_array.concat([h, ..chunks]))
    }
    Map(entries) -> encode_map(entries)
    Tag(tag, inner) -> {
      use h <- result.try(head(6, tag))
      use body <- result.try(encode_value(inner))
      Ok(<<h:bits, body:bits>>)
    }
    Float(f) -> encode_float(f)
    Bool(True) -> Ok(<<0xF5>>)
    Bool(False) -> Ok(<<0xF4>>)
    Null -> Ok(<<0xF6>>)
    Undefined -> Ok(<<0xF7>>)
    Simple(n) -> encode_simple(n)
  }
}

/// Summary: encodes a list of values into chunks, tail-recursively, so no
/// accumulated binary is copied per element.
fn encode_chunks(
  items: List(Value),
  acc: List(BitArray),
) -> Result(List(BitArray), EncodeError) {
  case items {
    [] -> Ok(list.reverse(acc))
    [item, ..rest] -> {
      use chunk <- result.try(encode_value(item))
      encode_chunks(rest, [chunk, ..acc])
    }
  }
}

/// Summary: writes an initial byte plus the shortest-form argument.
fn head(major: Int, arg: Int) -> Result(BitArray, EncodeError) {
  let tag = major * 32
  case arg {
    _ if arg < 0 || arg > max_u64 -> Error(ArgumentOutOfRange(arg))
    _ if arg < 24 -> {
      let byte = tag + arg
      Ok(<<byte>>)
    }
    _ if arg <= 0xFF -> {
      let initial = tag + 24
      Ok(<<initial, arg:8>>)
    }
    _ if arg <= 0xFFFF -> {
      let initial = tag + 25
      Ok(<<initial, arg:16>>)
    }
    _ if arg <= 0xFFFF_FFFF -> {
      let initial = tag + 26
      Ok(<<initial, arg:32>>)
    }
    _ -> {
      let initial = tag + 27
      Ok(<<initial, arg:64>>)
    }
  }
}

/// Summary: encodes a map with keys sorted length-first by their encoded bytes.
///
/// NOTE: each key and value is encoded exactly once; after sorting, duplicate
/// detection and chunk collection happen in a single pass.
fn encode_map(entries: List(#(Value, Value))) -> Result(BitArray, EncodeError) {
  use encoded <- result.try(encode_pairs(entries, []))
  let sorted = list.sort(encoded, fn(a, b) { compare_encoded(a.0, b.0) })
  use chunks <- result.try(map_body_chunks(sorted, None, []))
  use h <- result.try(head(5, list.length(sorted)))
  Ok(bit_array.concat([h, ..chunks]))
}

fn encode_pairs(
  entries: List(#(Value, Value)),
  acc: List(#(BitArray, BitArray)),
) -> Result(List(#(BitArray, BitArray)), EncodeError) {
  case entries {
    [] -> Ok(list.reverse(acc))
    [#(key, value), ..rest] -> {
      use key_bytes <- result.try(encode_value(key))
      use value_bytes <- result.try(encode_value(value))
      encode_pairs(rest, [#(key_bytes, value_bytes), ..acc])
    }
  }
}

fn map_body_chunks(
  sorted: List(#(BitArray, BitArray)),
  prev_key: Option(BitArray),
  acc: List(BitArray),
) -> Result(List(BitArray), EncodeError) {
  case sorted {
    [] -> Ok(list.reverse(acc))
    [#(key, value), ..rest] -> {
      case prev_key {
        Some(prev) if prev == key -> Error(DuplicateMapKey)
        _ -> map_body_chunks(rest, Some(key), [value, key, ..acc])
      }
    }
  }
}

/// Summary: length-first ordering on encoded key bytes: shorter first,
/// ties broken bytewise. NOT plain lexicographic order (RFC 8949 Core).
fn compare_encoded(a: BitArray, b: BitArray) -> order.Order {
  case int.compare(bit_array.byte_size(a), bit_array.byte_size(b)) {
    order.Eq -> bit_array.compare(a, b)
    other -> other
  }
}

/// Summary: encodes an unassigned simple value; see the `Value` contract.
fn encode_simple(n: Int) -> Result(BitArray, EncodeError) {
  case n {
    _ if n >= 0 && n <= 19 -> {
      let byte = 0xE0 + n
      Ok(<<byte>>)
    }
    _ if n >= 32 && n <= 255 -> Ok(<<0xF8, n>>)
    _ -> Error(InvalidSimpleValue(n))
  }
}

// --- Float width narrowing ------------------------------------------------
//
// NOTE: narrowing follows the same two-step route the spec fixes: f64 is first
// rounded to f32 (round-to-nearest-even), then to f16; each step is exact
// integer bit manipulation, so no platform float cast semantics leak in.

/// Summary: encodes a float in the shortest width that round-trips exactly.
///
/// NOTE: 0.0 encodes as half `f90000`; -0.0 as `f98000`; NaN/Infinity are
/// rejected with `FloatNotFinite` because they have no legal encoding.
fn encode_float(f: Float) -> Result(BitArray, EncodeError) {
  let bits = float_to_bits(f)
  case band(shr(bits, 52), 0x7FF) {
    0x7FF -> Error(FloatNotFinite)
    _ -> {
      let half = f32_bits_to_f16_bits(f64_bits_to_f32_bits(bits))
      case f16_bits_to_f64_bits(half) == bits {
        True -> Ok(<<0xF9, half:16>>)
        False -> {
          let single = f64_bits_to_f32_bits(bits)
          case f32_bits_to_f64_bits(single) == bits {
            True -> Ok(<<0xFA, single:32>>)
            False -> Ok(<<0xFB, bits:64>>)
          }
        }
      }
    }
  }
}

fn float_to_bits(f: Float) -> Int {
  let assert <<bits:64>> = <<f:float>>
  bits
}

fn float_from_bits(bits: Int) -> Float {
  let assert <<f:float>> = <<bits:64>>
  f
}

fn shl(value: Int, shift: Int) -> Int {
  int.bitwise_shift_left(value, shift)
}

fn shr(value: Int, shift: Int) -> Int {
  int.bitwise_shift_right(value, shift)
}

fn band(a: Int, b: Int) -> Int {
  int.bitwise_and(a, b)
}

/// Summary: rounds an f64 bit pattern to the f32 bit pattern, IEEE
/// round-to-nearest-even, including subnormal and overflow handling.
fn f64_bits_to_f32_bits(bits: Int) -> Int {
  let sign = shr(bits, 63) * 0x8000_0000
  let exp = band(shr(bits, 52), 0x7FF)
  let mant = band(bits, 0xF_FFFF_FFFF_FFFF)
  case exp {
    0x7FF ->
      case mant {
        0 -> sign + 0x7F80_0000
        _ -> {
          let kept = shr(mant, 29)
          // NOTE: a NaN whose payload sits only in the dropped 29 bits must
          // stay NaN, not collapse to Infinity.
          case kept {
            0 -> sign + 0x7F80_0000 + 1
            _ -> sign + 0x7F80_0000 + kept
          }
        }
      }
    // NOTE: f64 subnormals are far below the f32 subnormal minimum (2^-149),
    // so they flush to signed zero.
    0 -> sign
    _ -> {
      let e32 = exp - 896
      case e32 {
        _ if e32 >= 255 -> sign + 0x7F80_0000
        _ if e32 < -24 -> sign
        _ if e32 <= 0 ->
          sign + round_nearest_even(0x10_0000_0000_0000 + mant, 30 - e32)
        _ -> {
          let base = e32 * 0x80_0000 + shr(mant, 29)
          let rem = band(mant, 0x1FFF_FFFF)
          sign + base + round_up(base, rem, 0x1000_0000)
        }
      }
    }
  }
}

/// Summary: rounds an f32 bit pattern to the f16 bit pattern, IEEE
/// round-to-nearest-even, including subnormal and overflow handling.
fn f32_bits_to_f16_bits(bits: Int) -> Int {
  let sign = band(shr(bits, 16), 0x8000)
  let exp = band(shr(bits, 23), 0xFF)
  let mant = band(bits, 0x7F_FFFF)
  case exp {
    0xFF ->
      case mant {
        0 -> sign + 0x7C00
        _ -> sign + 0x7C00 + 0x200
      }
    _ -> {
      let e = exp - 112
      case e {
        _ if e >= 31 -> sign + 0x7C00
        _ if e < -10 -> sign
        _ if e <= 0 -> sign + round_nearest_even(0x80_0000 + mant, 14 - e)
        _ -> {
          let base = e * 0x400 + shr(mant, 13)
          let rem = band(mant, 0x1FFF)
          sign + base + round_up(base, rem, 0x1000)
        }
      }
    }
  }
}

/// Summary: RNE of `full / 2^shift`, returned as an integer.
fn round_nearest_even(full: Int, shift: Int) -> Int {
  let base = shr(full, shift)
  let rem = band(full, shl(1, shift) - 1)
  let halfway = shl(1, shift - 1)
  base + round_up(base, rem, halfway)
}

fn round_up(base: Int, rem: Int, halfway: Int) -> Int {
  case rem > halfway || { rem == halfway && base % 2 == 1 } {
    True -> 1
    False -> 0
  }
}

/// Summary: widens an f16 bit pattern to the f64 bit pattern, exactly.
fn f16_bits_to_f64_bits(half: Int) -> Int {
  let sign = shr(half, 15) * sign64
  let exp = band(shr(half, 10), 0x1F)
  let mant = band(half, 0x3FF)
  case exp {
    0 ->
      case mant {
        0 -> sign
        // NOTE: subnormal half = mant * 2^-24; scaling an exact small integer
        // by a power of two is exact in f64.
        _ -> float_to_bits(int.to_float(mant) *. pow2_float(-24)) + sign
      }
    0x1F -> sign + 0x7FF0_0000_0000_0000 + shl(mant, 42)
    _ -> sign + shl(exp + 1008, 52) + shl(mant, 42)
  }
}

/// Summary: widens an f32 bit pattern to the f64 bit pattern, exactly.
fn f32_bits_to_f64_bits(single: Int) -> Int {
  let sign = shr(single, 31) * sign64
  let exp = band(shr(single, 23), 0xFF)
  let mant = band(single, 0x7F_FFFF)
  case exp {
    0 ->
      case mant {
        0 -> sign
        _ -> float_to_bits(int.to_float(mant) *. pow2_float(-149)) + sign
      }
    0xFF -> sign + 0x7FF0_0000_0000_0000 + shl(mant, 29)
    _ -> sign + shl(exp + 896, 52) + shl(mant, 29)
  }
}

/// Summary: exact 2^e as a Float, for normal-range e.
fn pow2_float(e: Int) -> Float {
  float_from_bits(shl(e + 1023, 52))
}

/// Summary: decodes exactly one deterministic CBOR item from `input`.
///
/// Params: `input` is the complete byte stream; trailing bytes are an error.
/// Returns: the decoded value; re-encoding it reproduces `input` exactly.
/// Errors: `CborError` for any non-canonical, ill-formed, or non-finite input.
pub fn decode(input: BitArray) -> Result(Value, CborError) {
  case do_value(input, 0) {
    Error(error) -> Error(error)
    Ok(#(value, rest)) ->
      case rest {
        <<>> -> Ok(value)
        _ -> Error(TrailingData)
      }
  }
}

fn do_value(
  input: BitArray,
  depth: Int,
) -> Result(#(Value, BitArray), CborError) {
  case depth >= max_depth {
    True -> Error(DepthLimitExceeded)
    False ->
      case input {
        <<initial, rest:bits>> -> {
          let major = shr(initial, 5)
          let ai = band(initial, 0x1F)
          case major {
            // NOTE: ai=31 means indefinite-length only for major 2..=5;
            // elsewhere it is reserved (major 0/1/6) or a bare break (major 7,
            // handled in simple_or_float), both malformed.
            0 | 1 | 6 if ai == 31 -> Error(ReservedAdditionalInfo)
            0 -> {
              use #(arg, rest) <- result.try(argument(ai, rest))
              Ok(#(Uint(arg), rest))
            }
            1 -> {
              use #(arg, rest) <- result.try(argument(ai, rest))
              Ok(#(Nint(arg), rest))
            }
            2 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              use #(bytes, rest) <- result.try(take_bytes(rest, len))
              Ok(#(Bytes(bytes), rest))
            }
            3 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              use #(bytes, rest) <- result.try(take_bytes(rest, len))
              case bit_array.to_string(bytes) {
                Ok(text) -> Ok(#(Text(text), rest))
                Error(Nil) -> Error(InvalidUtf8)
              }
            }
            4 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              decode_array(rest, depth + 1, len, [])
            }
            5 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              decode_map(rest, depth + 1, len, [], None)
            }
            6 -> {
              use #(tag, rest) <- result.try(argument(ai, rest))
              use #(inner, rest) <- result.try(do_value(rest, depth + 1))
              Ok(#(Tag(tag, inner), rest))
            }
            // NOTE: major is 3 bits, so 0..=6 are exhaustive above; the
            // fall-through is exactly major 7 (simple/float).
            _ -> simple_or_float(ai, rest)
          }
        }
        _ -> Error(UnexpectedEof)
      }
  }
}

/// Summary: reads an argument in shortest form, rejecting non-shortest forms.
fn argument(ai: Int, input: BitArray) -> Result(#(Int, BitArray), CborError) {
  case ai {
    24 -> {
      use #(v, rest) <- result.try(take_uint(input, 1))
      case v < 24 {
        True -> Error(NonShortestForm)
        False -> Ok(#(v, rest))
      }
    }
    25 -> wide_argument(input, 2, 0xFF)
    26 -> wide_argument(input, 4, 0xFFFF)
    27 -> wide_argument(input, 8, 0xFFFF_FFFF)
    28 | 29 | 30 -> Error(ReservedAdditionalInfo)
    31 -> Error(IndefiniteLength)
    _ -> Ok(#(ai, input))
  }
}

fn wide_argument(
  input: BitArray,
  width: Int,
  min: Int,
) -> Result(#(Int, BitArray), CborError) {
  use #(v, rest) <- result.try(take_uint(input, width))
  case v <= min {
    True -> Error(NonShortestForm)
    False -> Ok(#(v, rest))
  }
}

/// Summary: guards that `count` items can still fit in the remaining bytes.
fn guard_count(count: Int, rest: BitArray) -> Result(Nil, CborError) {
  case count > bit_array.byte_size(rest) {
    True -> Error(UnexpectedEof)
    False -> Ok(Nil)
  }
}

fn take_uint(
  input: BitArray,
  width: Int,
) -> Result(#(Int, BitArray), CborError) {
  let bits = width * 8
  case input {
    <<v:size(bits), rest:bits>> -> Ok(#(v, rest))
    _ -> Error(UnexpectedEof)
  }
}

fn take_bytes(
  input: BitArray,
  len: Int,
) -> Result(#(BitArray, BitArray), CborError) {
  case input {
    <<bytes:size(len)-bytes, rest:bits>> -> Ok(#(bytes, rest))
    _ -> Error(UnexpectedEof)
  }
}

fn decode_array(
  input: BitArray,
  depth: Int,
  count: Int,
  acc: List(Value),
) -> Result(#(Value, BitArray), CborError) {
  case count <= 0 {
    True -> Ok(#(Array(list.reverse(acc)), input))
    False -> {
      use #(item, rest) <- result.try(do_value(input, depth))
      decode_array(rest, depth, count - 1, [item, ..acc])
    }
  }
}

fn decode_map(
  input: BitArray,
  depth: Int,
  count: Int,
  acc: List(#(Value, Value)),
  prev_key: Option(BitArray),
) -> Result(#(Value, BitArray), CborError) {
  case count <= 0 {
    True -> Ok(#(Map(list.reverse(acc)), input))
    False -> {
      use #(key, rest) <- result.try(do_value(input, depth))
      // NOTE: strict decoding implies the re-encoded key equals the consumed
      // key bytes, so key order can be checked on the re-encoding.
      // NOTE: decoded keys always satisfy the Value invariants.
      let key_bytes = encode(key)
      use Nil <- result.try(check_key_order(prev_key, key_bytes))
      use #(value, rest) <- result.try(do_value(rest, depth))
      decode_map(
        rest,
        depth,
        count - 1,
        [#(key, value), ..acc],
        Some(key_bytes),
      )
    }
  }
}

fn check_key_order(
  prev_key: Option(BitArray),
  key_bytes: BitArray,
) -> Result(Nil, CborError) {
  case prev_key {
    None -> Ok(Nil)
    Some(prev) ->
      case compare_encoded(prev, key_bytes) {
        order.Lt -> Ok(Nil)
        order.Eq -> Error(DuplicateKey)
        order.Gt -> Error(MapKeysMisordered)
      }
  }
}

fn simple_or_float(
  ai: Int,
  input: BitArray,
) -> Result(#(Value, BitArray), CborError) {
  case ai {
    20 -> Ok(#(Bool(False), input))
    21 -> Ok(#(Bool(True), input))
    22 -> Ok(#(Null, input))
    23 -> Ok(#(Undefined, input))
    24 -> {
      use #(n, rest) <- result.try(take_uint(input, 1))
      case n < 32 {
        True -> Error(ReservedSimpleValue)
        False -> Ok(#(Simple(n), rest))
      }
    }
    25 -> {
      use #(raw, rest) <- result.try(take_uint(input, 2))
      admit_finite(f16_bits_to_f64_bits(raw), rest)
    }
    26 -> {
      use #(raw, rest) <- result.try(take_uint(input, 4))
      let widened = f32_bits_to_f64_bits(raw)
      let finite = band(shr(raw, 23), 0xFF) != 0xFF
      case
        finite && f16_bits_to_f64_bits(f32_bits_to_f16_bits(raw)) == widened
      {
        True -> Error(NonShortestForm)
        False -> admit_finite(widened, rest)
      }
    }
    27 -> {
      use #(bits, rest) <- result.try(take_uint(input, 8))
      let single = f64_bits_to_f32_bits(bits)
      let finite = band(shr(bits, 52), 0x7FF) != 0x7FF
      let fits_half = f16_bits_to_f64_bits(f32_bits_to_f16_bits(single)) == bits
      let fits_single = f32_bits_to_f64_bits(single) == bits
      case finite && { fits_half || fits_single } {
        True -> Error(NonShortestForm)
        False -> admit_finite(bits, rest)
      }
    }
    28 | 29 | 30 -> Error(ReservedAdditionalInfo)
    31 -> Error(BareBreak)
    _ -> Ok(#(Simple(ai), input))
  }
}

/// Summary: admits a finite float bit pattern, rejects NaN/Infinity
/// (no legal encoding).
fn admit_finite(
  bits: Int,
  rest: BitArray,
) -> Result(#(Value, BitArray), CborError) {
  case band(shr(bits, 52), 0x7FF) == 0x7FF {
    True -> Error(NonFiniteFloat)
    False -> Ok(#(Float(float_from_bits(bits)), rest))
  }
}
