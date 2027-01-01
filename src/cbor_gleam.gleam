//// General and deterministic (strict canonical) CBOR codec.
////
//// Pure Gleam: no NIF, no port, no FFI.
////
//// Decoding: `decode`, `decode_one`, and `decode_all` accept well-formed
//// general CBOR (indefinite lengths, non-shortest forms, NaN/Infinity mapped
//// to `NaN`/`PositiveInfinity`/`NegativeInfinity`, unsorted or duplicate map
//// keys). `decode_strict` enforces the deterministic canonical profile
//// (RFC 7049 Section 3.9 length-first ordering). Encoding defaults to canonical
//// bytes via `encode`, with configurable key order and duplicate handling
//// via `encode_with`.
////
//// Target note: on Erlang integer arguments span the full u64 range
//// `0..=0xFFFFFFFFFFFFFFFF`. On JavaScript numbers are IEEE 754 doubles, so
//// integer arguments (`Uint`, `Nint`, `Tag`, and lengths/tags read from input)
//// must fit within JavaScript's safe integer range `0..=9007199254740991`
//// (`2^53 - 1`); values beyond that cannot be represented exactly as `Int`
//// and decode to `Error(IntegerOutOfRange)`.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode as ddecode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

/// NOTE: bounds recursion so hostile length-prefixed input cannot overflow the stack.
const max_depth = 128

@target(erlang)
/// Summary: maximum integer argument supported on the current target.
///
/// On Erlang this is `2^64 - 1`; on JavaScript it is `2^53 - 1`
/// (`Number.MAX_SAFE_INTEGER`) so arithmetic on `Int` stays exact.
fn max_arg() -> Int {
  0xFFFF_FFFF_FFFF_FFFF
}

@target(javascript)
fn max_arg() -> Int {
  0x1F_FFFF_FFFF_FFFF
}

/// Summary: one CBOR data item; the canonical model every protocol boundary serializes from.
///
/// Invariants:
/// - `Uint`/`Nint`/`Tag` arguments fit in u64 on Erlang (`0 <= n <= 0xFFFFFFFFFFFFFFFF`)
///   and in JavaScript's safe integer range on JavaScript
///   (`0 <= n <= 0x1FFFFFFFFFFFFF`); `Nint` stores the encoded argument `n`,
///   representing `-1 - n`.
/// - `Map` entries from general decoding may contain duplicate or unsorted
///   keys; strict decoding rejects those. Canonical encoding rejects duplicate
///   encoded keys unless `EncodeOptions.reject_duplicate_keys` is `False`.
/// - `Float` holds finite values; non-finite floats are represented by the
///   dedicated `NaN`, `PositiveInfinity`, and `NegativeInfinity` variants so
///   both Erlang (whose floats cannot hold NaN/Infinity) and JavaScript behave
///   identically.
/// - `Simple` admits only `0..=19` and `32..=255`; `20..=31` collide with
///   bool/null/undefined or the reserved range.
pub type Value {
  Uint(Int)
  /// Negative integer, major type 1; stores the encoded argument (value is `-1 - n`).
  Nint(Int)
  Bytes(BitArray)
  Text(String)
  Array(List(Value))
  /// Map as an ordered pair list, major type 5; key order and duplicate handling
  /// on encoding are controlled by `EncodeOptions` (length-first by default).
  Map(List(#(Value, Value)))
  Tag(Int, Value)
  /// Floating point, major type 7; finite values are encoded in the shortest
  /// width that round-trips exactly. Non-finite values use the dedicated
  /// `NaN` / `PositiveInfinity` / `NegativeInfinity` variants (on JavaScript
  /// a `Float` holding non-finite values also encodes to canonical half form).
  Float(Float)
  /// Not-a-number value; encodes as canonical half-precision NaN `f97e00`.
  NaN
  /// Positive infinity; encodes as canonical half-precision `f97c00`.
  PositiveInfinity
  /// Negative infinity; encodes as canonical half-precision `f9fc00`.
  NegativeInfinity
  Bool(Bool)
  Null
  Undefined
  /// Unassigned simple value; see the type-level invariant for admissible ranges.
  Simple(Int)
}

/// Summary: rejection categories of the CBOR decoder.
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
  /// A 64-bit integer argument exceeds the exact range representable on the
  /// current target (`2^53 - 1` on JavaScript).
  IntegerOutOfRange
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
    | TrailingData
    | IntegerOutOfRange -> "malformed"
  }
}

/// Summary: rejection categories of the encoder.
///
/// Errors: every variant rejects the value; nothing partial is returned.
pub type EncodeError {
  DuplicateMapKey
  /// An argument is outside the target's argument range (u64 on Erlang,
  /// `0..=2^53 - 1` on JavaScript).
  ArgumentOutOfRange(Int)
  InvalidSimpleValue(Int)
}

/// Summary: key sorting rule applied to encoded map keys by the encoder.
pub type KeyOrder {
  /// Keep the caller's list order (no sorting).
  GivenOrder
  /// Sort bytewise lexicographically by encoded key bytes (RFC 8949 Core order).
  Core
  /// Sort by encoded key byte length first, then bytewise (RFC 7049 Section 3.9).
  LengthFirst
}

/// Summary: options controlling map key order and duplicate detection on encoding.
pub type EncodeOptions {
  EncodeOptions(key_order: KeyOrder, reject_duplicate_keys: Bool)
}

/// Summary: options for general (non-canonicalizing) encoding.
///
/// Preserves caller key order and permits duplicate encoded keys.
pub fn general_encode_options() -> EncodeOptions {
  EncodeOptions(key_order: GivenOrder, reject_duplicate_keys: False)
}

/// Summary: options for deterministic canonical encoding (RFC 7049 Section 3.9).
///
/// Sorts keys length-first and rejects duplicate encoded keys.
pub fn canonical_encode_options() -> EncodeOptions {
  EncodeOptions(key_order: LengthFirst, reject_duplicate_keys: True)
}

/// Summary: builds a negative integer `Value` from its mathematical value.
///
/// Params: `value` must lie in `-2^64 ..= -1` on Erlang and in `-2^53 ..= -1`
/// on JavaScript; violating that panics, since the resulting `Nint` argument
/// would exceed the target's argument range.
/// Returns: `Nint(-1 - value)`; e.g. `nint(-1)` is `Nint(0)`.
pub fn nint(value: Int) -> Value {
  case value >= -max_arg() - 1 && value <= -1 {
    True -> Nint(-1 - value)
    False -> panic as "cbor: negative integer out of target argument range"
  }
}

/// Summary: builds a value from a mathematical integer: `n >= 0` becomes
/// `Uint(n)` and `n < 0` becomes `Nint(-1 - n)`.
pub fn from_int(n: Int) -> Value {
  case n >= 0 {
    True -> Uint(n)
    False -> nint(n)
  }
}

/// Summary: extracts the mathematical integer from `Uint` or `Nint`,
/// or `Error(Nil)` for any other value.
pub fn to_int(value: Value) -> Result(Int, Nil) {
  case value {
    Uint(n) -> Ok(n)
    Nint(n) -> Ok(-1 - n)
    _ -> Error(Nil)
  }
}

/// Summary: encodes `value` with `options`, panicking on `EncodeError`.
///
/// Params: `value` upholds argument range and `Simple` range invariants;
/// violating them panics.
pub fn encode_with(value: Value, options: EncodeOptions) -> BitArray {
  case try_encode_with(value, options) {
    Ok(bytes) -> bytes
    Error(error) -> panic as encode_error_message(error)
  }
}

/// Summary: encodes `value` with `options`, reporting invariant violations
/// as `EncodeError` instead of panicking.
pub fn try_encode_with(
  value: Value,
  options: EncodeOptions,
) -> Result(BitArray, EncodeError) {
  encode_value(value, options)
}

/// Summary: encodes `value` into canonical CBOR bytes, panicking on invariant violation.
///
/// Uses `canonical_encode_options()` (length-first key order, duplicate map keys
/// rejected). Non-finite variants encode as canonical half-precision floats.
pub fn encode(value: Value) -> BitArray {
  encode_with(value, canonical_encode_options())
}

/// Summary: encodes `value` into canonical CBOR bytes, reporting invariant
/// violations as `EncodeError` instead of panicking.
pub fn try_encode(value: Value) -> Result(BitArray, EncodeError) {
  try_encode_with(value, canonical_encode_options())
}

fn encode_error_message(error: EncodeError) -> String {
  case error {
    DuplicateMapKey -> "cbor: duplicate map key"
    ArgumentOutOfRange(_) -> "cbor: argument out of range for target"
    InvalidSimpleValue(_) ->
      "cbor: Simple value must be in 0..=19 or 32..=255 (reserved range)"
  }
}

fn encode_value(
  value: Value,
  options: EncodeOptions,
) -> Result(BitArray, EncodeError) {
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
      use chunks <- result.try(encode_chunks(items, options, []))
      Ok(bit_array.concat([h, ..chunks]))
    }
    Map(entries) -> encode_map(entries, options)
    Tag(tag, inner) -> {
      use h <- result.try(head(6, tag))
      use body <- result.try(encode_value(inner, options))
      Ok(<<h:bits, body:bits>>)
    }
    Float(f) -> Ok(encode_float(f))
    NaN -> Ok(<<0xF9, 0x7E00:16>>)
    PositiveInfinity -> Ok(<<0xF9, 0x7C00:16>>)
    NegativeInfinity -> Ok(<<0xF9, 0xFC00:16>>)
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
  options: EncodeOptions,
  acc: List(BitArray),
) -> Result(List(BitArray), EncodeError) {
  case items {
    [] -> Ok(list.reverse(acc))
    [item, ..rest] -> {
      use chunk <- result.try(encode_value(item, options))
      encode_chunks(rest, options, [chunk, ..acc])
    }
  }
}

/// Summary: writes an initial byte plus the shortest-form argument.
fn head(major: Int, arg: Int) -> Result(BitArray, EncodeError) {
  let tag = major * 32
  let limit = max_arg()
  case arg {
    _ if arg < 0 || arg > limit -> Error(ArgumentOutOfRange(arg))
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
      // NOTE: emit 8-byte arguments as two 32-bit halves; a 64-bit int segment
      // would be truncated to 52 bits on JavaScript.
      let initial = tag + 27
      Ok(<<initial, shr(arg, 32):32, band(arg, 0xFFFF_FFFF):32>>)
    }
  }
}

/// Summary: encodes a map with keys ordered and deduplicated per `options`.
///
/// NOTE: each key and value is encoded exactly once; after optional sorting,
/// optional duplicate detection and chunk collection happen in one pass.
fn encode_map(
  entries: List(#(Value, Value)),
  options: EncodeOptions,
) -> Result(BitArray, EncodeError) {
  use encoded <- result.try(encode_pairs(entries, options, []))
  let ordered = case options.key_order {
    GivenOrder -> encoded
    Core -> list.sort(encoded, fn(a, b) { bit_array.compare(a.0, b.0) })
    LengthFirst -> list.sort(encoded, fn(a, b) { compare_encoded(a.0, b.0) })
  }
  use chunks <- result.try(
    map_body_chunks(ordered, options.reject_duplicate_keys, [], []),
  )
  use h <- result.try(head(5, list.length(ordered)))
  Ok(bit_array.concat([h, ..chunks]))
}

fn encode_pairs(
  entries: List(#(Value, Value)),
  options: EncodeOptions,
  acc: List(#(BitArray, BitArray)),
) -> Result(List(#(BitArray, BitArray)), EncodeError) {
  case entries {
    [] -> Ok(list.reverse(acc))
    [#(key, value), ..rest] -> {
      use key_bytes <- result.try(encode_value(key, options))
      use value_bytes <- result.try(encode_value(value, options))
      encode_pairs(rest, options, [#(key_bytes, value_bytes), ..acc])
    }
  }
}

fn map_body_chunks(
  sorted: List(#(BitArray, BitArray)),
  reject_duplicates: Bool,
  seen_keys: List(BitArray),
  acc: List(BitArray),
) -> Result(List(BitArray), EncodeError) {
  case sorted {
    [] -> Ok(list.reverse(acc))
    [#(key, value), ..rest] -> {
      case reject_duplicates && list.contains(seen_keys, key) {
        True -> Error(DuplicateMapKey)
        False ->
          map_body_chunks(rest, reject_duplicates, [key, ..seen_keys], [
            value,
            key,
            ..acc
          ])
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
/// NOTE: 0.0 encodes as half `f90000`; -0.0 as `f98000`; NaN always encodes as
/// canonical half `f97e00`; +Infinity as `f97c00`; -Infinity as `f9fc00`.
fn encode_float(f: Float) -> BitArray {
  let bits = float_to_bits(f)
  let #(hi, lo) = bits
  case band(shr(hi, 20), 0x7FF) {
    0x7FF ->
      case #(band(hi, 0xF_FFFF), lo) != #(0, 0) {
        True -> <<0xF9, 0x7E00:16>>
        False ->
          case band(hi, 0x8000_0000) != 0 {
            True -> <<0xF9, 0xFC00:16>>
            False -> <<0xF9, 0x7C00:16>>
          }
      }
    _ -> {
      let single = f64_bits_to_f32_bits(bits)
      let half = f32_bits_to_f16_bits(single)
      case f16_bits_to_f64_bits(half) == bits {
        True -> <<0xF9, half:16>>
        False ->
          case f32_bits_to_f64_bits(single) == bits {
            True -> <<0xFA, single:32>>
            False -> <<0xFB, hi:32, lo:32>>
          }
      }
    }
  }
}

// NOTE: f64 bit patterns are carried as `#(hi, lo)` unsigned 32-bit halves so
// no 64-bit integer segment or integer literal is needed (both lose precision
// beyond 52 bits on JavaScript).
fn float_to_bits(f: Float) -> #(Int, Int) {
  let assert <<hi:32, lo:32>> = <<f:64-float>>
  #(hi, lo)
}

fn float_from_bits(bits: #(Int, Int)) -> Float {
  let #(hi, lo) = bits
  let assert <<f:64-float>> = <<hi:32, lo:32>>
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
fn f64_bits_to_f32_bits(bits: #(Int, Int)) -> Int {
  let #(hi, lo) = bits
  let sign = band(hi, 0x8000_0000)
  let exp = band(shr(hi, 20), 0x7FF)
  let mant_top = band(hi, 0xF_FFFF)
  // `shr(mant, 29)` in halves: top 20 bits from hi shifted by 3, top 3 of lo.
  let mant_shr29 = shl(mant_top, 3) + shr(lo, 29)
  case exp {
    0x7FF ->
      // NOTE: mantissa is zero only when both the hi and lo parts are zero.
      case mant_top + lo {
        0 -> sign + 0x7F80_0000
        _ -> {
          let kept = mant_shr29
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
        _ if e32 <= 0 -> {
          // Implicit 2^52 plus the 52 mantissa bits; fits in `2^53 - 1`.
          let full = 4_503_599_627_370_496 + mant_top * 4_294_967_296 + lo
          sign + round_nearest_even(full, 30 - e32)
        }
        _ -> {
          let base = e32 * 0x80_0000 + mant_shr29
          let rem = band(lo, 0x1FFF_FFFF)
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
/// `full` is a non-negative integer <= `2^53 - 1`.
fn round_nearest_even(full: Int, shift: Int) -> Int {
  let base = shr(full, shift)
  // Subtraction keeps `rem` exact on JavaScript even when shift is 54, where
  // `2^shift - 1` would exceed the safe integer range of a float mask.
  let rem = full - base * shl(1, shift)
  let halfway = shl(1, shift - 1)
  base + round_up(base, rem, halfway)
}

fn round_up(base: Int, rem: Int, halfway: Int) -> Int {
  case rem > halfway || { rem == halfway && base % 2 == 1 } {
    True -> 1
    False -> 0
  }
}

/// Summary: widens an f16 bit pattern to the f64 bit pattern, exactly,
/// as `#(hi, lo)` 32-bit halves.
fn f16_bits_to_f64_bits(half: Int) -> #(Int, Int) {
  let sign_hi = shr(half, 15) * 0x8000_0000
  let exp = band(shr(half, 10), 0x1F)
  let mant = band(half, 0x3FF)
  case exp {
    0 ->
      case mant {
        0 -> #(sign_hi, 0)
        // NOTE: subnormal half = mant * 2^-24; scaling an exact small integer
        // by a power of two is exact in f64.
        _ -> {
          let #(hi, lo) = float_to_bits(int.to_float(mant) *. pow2_float(-24))
          #(hi + sign_hi, lo)
        }
      }
    0x1F -> #(sign_hi + 0x7FF0_0000 + shl(mant, 10), 0)
    _ -> #(sign_hi + shl(exp + 1008, 20) + shl(mant, 10), 0)
  }
}

/// Summary: widens an f32 bit pattern to the f64 bit pattern, exactly,
/// as `#(hi, lo)` 32-bit halves.
fn f32_bits_to_f64_bits(single: Int) -> #(Int, Int) {
  let sign_hi = band(single, 0x8000_0000)
  let exp = band(shr(single, 23), 0xFF)
  let mant = band(single, 0x7F_FFFF)
  case exp {
    0 ->
      case mant {
        0 -> #(sign_hi, 0)
        _ -> {
          let #(hi, lo) = float_to_bits(int.to_float(mant) *. pow2_float(-149))
          #(hi + sign_hi, lo)
        }
      }
    0xFF -> #(sign_hi + 0x7FF0_0000 + shr(mant, 3), shl(band(mant, 7), 29))
    _ -> #(sign_hi + shl(exp + 896, 20) + shr(mant, 3), shl(band(mant, 7), 29))
  }
}

/// Summary: exact 2^e as a Float, for normal-range e.
fn pow2_float(e: Int) -> Float {
  float_from_bits(#(shl(e + 1023, 20), 0))
}

type DecodeConfig {
  DecodeConfig(
    shortest_only: Bool,
    length_first_keys: Bool,
    reject_duplicates: Bool,
    indefinite: Bool,
    non_finite_float: Bool,
    max_depth: Int,
  )
}

fn strict_config() -> DecodeConfig {
  DecodeConfig(
    shortest_only: True,
    length_first_keys: True,
    reject_duplicates: True,
    indefinite: False,
    non_finite_float: False,
    max_depth: max_depth,
  )
}

fn general_config() -> DecodeConfig {
  DecodeConfig(
    shortest_only: False,
    length_first_keys: False,
    reject_duplicates: False,
    indefinite: True,
    non_finite_float: True,
    max_depth: max_depth,
  )
}

/// Summary: decodes exactly one general well-formed CBOR item from `input`.
///
/// Accepts indefinite-length items, non-shortest arguments/float widths,
/// unsorted or duplicate map keys, and NaN/Infinity (as NaN, PositiveInfinity,
/// and NegativeInfinity). Trailing
/// bytes after the item are an error (`TrailingData`).
/// Errors: `CborError` for ill-formed input or target-range overflows.
pub fn decode(input: BitArray) -> Result(Value, CborError) {
  decode_top(input, general_config())
}

/// Summary: decodes exactly one canonical deterministic CBOR item (RFC 7049
/// Section 3.9 profile).
///
/// Enforces shortest arguments and float widths, definite lengths,
/// length-first sorted unique map keys, and finite floats. Trailing bytes
/// after the item are an error (`TrailingData`).
pub fn decode_strict(input: BitArray) -> Result(Value, CborError) {
  decode_top(input, strict_config())
}

/// Summary: decodes one general CBOR item from the start of `input` and
/// returns it together with the unconsumed remaining bytes.
pub fn decode_one(input: BitArray) -> Result(#(Value, BitArray), CborError) {
  do_value(input, 0, general_config())
}

/// Summary: decodes all items of a CBOR Sequence (RFC 8742) in general mode.
///
/// Empty input returns `Ok([])`. Any malformed item aborts with `CborError`.
pub fn decode_all(input: BitArray) -> Result(List(Value), CborError) {
  decode_all_loop(input, general_config(), [])
}

fn decode_all_loop(
  input: BitArray,
  config: DecodeConfig,
  acc: List(Value),
) -> Result(List(Value), CborError) {
  case input {
    <<>> -> Ok(list.reverse(acc))
    _ -> {
      use #(value, rest) <- result.try(do_value(input, 0, config))
      decode_all_loop(rest, config, [value, ..acc])
    }
  }
}

/// Summary: converts a decoded CBOR [`Value`](#Value) into a `Dynamic` value
/// suitable for `gleam/dynamic/decode` decoders.
///
/// Mapping table:
///
/// | CBOR `Value`          | `Dynamic` representation                                      |
/// | --------------------- | ------------------------------------------------------------- |
/// | `Uint(n)`             | `dynamic.int(n)`                                              |
/// | `Nint(n)`             | `dynamic.int(-1 - n)` (mathematical integer)                  |
/// | `Bytes(b)`            | `dynamic.bit_array(b)`                                        |
/// | `Text(s)`             | `dynamic.string(s)`                                           |
/// | `Array(items)`        | `dynamic.list(...)` of mapped items                           |
/// | `Map(entries)`        | `dynamic.properties(...)` of mapped keys and values           |
/// | `Tag(tag, inner)`     | two-element Gleam list `[dynamic.int(tag), to_dynamic(inner)]` |
/// | `Float(f)`            | `dynamic.float(f)`                                            |
/// | `Bool(b)`             | `dynamic.bool(b)`                                             |
/// | `Null`                | `dynamic.nil()`                                               |
/// | `Undefined`           | `dynamic.nil()`                                               |
/// | `Simple(n)`           | `dynamic.int(n)`                                              |
/// | `NaN`                 | `dynamic.string("NaN")`                                       |
/// | `PositiveInfinity`    | `dynamic.string("Infinity")`                                  |
/// | `NegativeInfinity`    | `dynamic.string("-Infinity")`                                 |
///
/// Both `Null` and `Undefined` map to `dynamic.nil()`, which decodes with
/// `decode.optional`. Non-finite floats map to the canonical strings `"NaN"`,
/// `"Infinity"`, and `"-Infinity"` so `to_dynamic` is identical on Erlang and
/// JavaScript and never constructs non-finite float values. Text-keyed maps
/// work with `decode.field`, and arbitrary-keyed maps work with `decode.dict`.
pub fn to_dynamic(value: Value) -> Dynamic {
  case value {
    Uint(n) -> dynamic.int(n)
    Nint(n) -> dynamic.int(-1 - n)
    Bytes(b) -> dynamic.bit_array(b)
    Text(s) -> dynamic.string(s)
    Array(items) -> dynamic.list(list.map(items, to_dynamic))
    Map(entries) ->
      dynamic.properties(
        list.map(entries, fn(entry) {
          #(to_dynamic(entry.0), to_dynamic(entry.1))
        }),
      )
    Tag(tag, inner) -> dynamic.list([dynamic.int(tag), to_dynamic(inner)])
    Float(f) -> dynamic.float(f)
    Bool(b) -> dynamic.bool(b)
    Null -> dynamic.nil()
    Undefined -> dynamic.nil()
    Simple(n) -> dynamic.int(n)
    NaN -> dynamic.string("NaN")
    PositiveInfinity -> dynamic.string("Infinity")
    NegativeInfinity -> dynamic.string("-Infinity")
  }
}

/// Summary: decodes CBOR bytes in general mode and then runs a
/// `gleam/dynamic/decode` `Decoder` on the result.
///
/// General CBOR is accepted (indefinite lengths, non-shortest forms, unsorted
/// map keys, and non-finite floats). If the CBOR itself is invalid, returns a
/// single `DecodeError` with `expected: "valid CBOR data item"`, `found` set to
/// the CBOR error variant name, and an empty `path`. If the CBOR decodes, runs
/// `decoder` on `to_dynamic(value)`. See [`to_dynamic`](#to_dynamic) for the
/// exact value mapping, including tag and non-finite float representations.
///
/// ```gleam
/// import cbor_gleam as cbor
/// import gleam/dynamic/decode
///
/// pub fn example() {
///   // {"name": "Ada"} in CBOR
///   let bytes = <<0xa1, 0x64, "name", 0x63, "Ada">>
///   let decoder = {
///     use name <- decode.field("name", decode.string)
///     decode.success(name)
///   }
///   cbor.decode_with(bytes, decoder)
/// }
/// ```
pub fn decode_with(
  input: BitArray,
  decoder: ddecode.Decoder(a),
) -> Result(a, List(ddecode.DecodeError)) {
  case decode(input) {
    Ok(value) -> ddecode.run(to_dynamic(value), decoder)
    Error(error) ->
      Error([
        ddecode.DecodeError(
          expected: "valid CBOR data item",
          found: cbor_error_name(error),
          path: [],
        ),
      ])
  }
}

fn cbor_error_name(error: CborError) -> String {
  case error {
    UnexpectedEof -> "UnexpectedEof"
    DuplicateKey -> "DuplicateKey"
    NonShortestForm -> "NonShortestForm"
    IndefiniteLength -> "IndefiniteLength"
    ReservedAdditionalInfo -> "ReservedAdditionalInfo"
    BareBreak -> "BareBreak"
    InvalidUtf8 -> "InvalidUtf8"
    ReservedSimpleValue -> "ReservedSimpleValue"
    NonFiniteFloat -> "NonFiniteFloat"
    MapKeysMisordered -> "MapKeysMisordered"
    DepthLimitExceeded -> "DepthLimitExceeded"
    TrailingData -> "TrailingData"
    IntegerOutOfRange -> "IntegerOutOfRange"
  }
}

fn decode_top(
  input: BitArray,
  config: DecodeConfig,
) -> Result(Value, CborError) {
  case do_value(input, 0, config) {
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
  config: DecodeConfig,
) -> Result(#(Value, BitArray), CborError) {
  case depth >= config.max_depth {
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
              use #(arg, rest) <- result.try(argument(ai, rest, config))
              Ok(#(Uint(arg), rest))
            }
            1 -> {
              use #(arg, rest) <- result.try(argument(ai, rest, config))
              Ok(#(Nint(arg), rest))
            }
            2 ->
              case ai == 31 && config.indefinite {
                True -> decode_indefinite_bytes(rest, config, [])
                False -> {
                  use #(len, rest) <- result.try(argument(ai, rest, config))
                  use Nil <- result.try(guard_count(len, rest))
                  use #(bytes, rest) <- result.try(take_bytes(rest, len))
                  Ok(#(Bytes(bytes), rest))
                }
              }
            3 ->
              case ai == 31 && config.indefinite {
                True -> decode_indefinite_text(rest, config, [])
                False -> {
                  use #(len, rest) <- result.try(argument(ai, rest, config))
                  use Nil <- result.try(guard_count(len, rest))
                  use #(bytes, rest) <- result.try(take_bytes(rest, len))
                  case bit_array.to_string(bytes) {
                    Ok(text) -> Ok(#(Text(text), rest))
                    Error(Nil) -> Error(InvalidUtf8)
                  }
                }
              }
            4 ->
              case ai == 31 && config.indefinite {
                True -> decode_indefinite_array(rest, depth + 1, config, [])
                False -> {
                  use #(len, rest) <- result.try(argument(ai, rest, config))
                  use Nil <- result.try(guard_count(len, rest))
                  decode_array(rest, depth + 1, len, [], config)
                }
              }
            5 ->
              case ai == 31 && config.indefinite {
                True -> decode_indefinite_map(rest, depth + 1, config, [])
                False -> {
                  use #(len, rest) <- result.try(argument(ai, rest, config))
                  use Nil <- result.try(guard_count(len, rest))
                  decode_map(rest, depth + 1, len, [], None, config)
                }
              }
            6 -> {
              use #(tag, rest) <- result.try(argument(ai, rest, config))
              use #(inner, rest) <- result.try(do_value(rest, depth + 1, config))
              Ok(#(Tag(tag, inner), rest))
            }
            // NOTE: major is 3 bits, so 0..=6 are exhaustive above; the
            // fall-through is exactly major 7 (simple/float).
            _ -> simple_or_float(ai, rest, config)
          }
        }
        _ -> Error(UnexpectedEof)
      }
  }
}

/// Summary: reads an argument, rejecting non-shortest forms only when
/// `config.shortest_only` is set; range and reserved checks always apply.
fn argument(
  ai: Int,
  input: BitArray,
  config: DecodeConfig,
) -> Result(#(Int, BitArray), CborError) {
  case ai {
    24 -> {
      use #(v, rest) <- result.try(take_uint(input, 1))
      case config.shortest_only && v < 24 {
        True -> Error(NonShortestForm)
        False -> Ok(#(v, rest))
      }
    }
    25 -> wide_argument(input, 2, 0xFF, config)
    26 -> wide_argument(input, 4, 0xFFFF, config)
    27 -> {
      use #(v, rest) <- result.try(take_uint(input, 8))
      case v > max_arg() {
        True -> Error(IntegerOutOfRange)
        False ->
          case config.shortest_only && v <= 0xFFFF_FFFF {
            True -> Error(NonShortestForm)
            False -> Ok(#(v, rest))
          }
      }
    }
    28 | 29 | 30 -> Error(ReservedAdditionalInfo)
    31 -> Error(IndefiniteLength)
    _ -> Ok(#(ai, input))
  }
}

fn wide_argument(
  input: BitArray,
  width: Int,
  min: Int,
  config: DecodeConfig,
) -> Result(#(Int, BitArray), CborError) {
  use #(v, rest) <- result.try(take_uint(input, width))
  case config.shortest_only && v <= min {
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
  case width, input {
    // NOTE: 8-byte arguments are read as two 32-bit halves; on JavaScript the
    // combined integer is exact up to `2^53 - 1` (see the module doc).
    8, <<hi:32, lo:32, rest:bits>> -> Ok(#(hi * 4_294_967_296 + lo, rest))
    _, <<v:size(width * 8), rest:bits>> -> Ok(#(v, rest))
    _, _ -> Error(UnexpectedEof)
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
  config: DecodeConfig,
) -> Result(#(Value, BitArray), CborError) {
  case count <= 0 {
    True -> Ok(#(Array(list.reverse(acc)), input))
    False -> {
      use #(item, rest) <- result.try(do_value(input, depth, config))
      decode_array(rest, depth, count - 1, [item, ..acc], config)
    }
  }
}

fn decode_map(
  input: BitArray,
  depth: Int,
  count: Int,
  acc: List(#(Value, Value)),
  prev_key: Option(BitArray),
  config: DecodeConfig,
) -> Result(#(Value, BitArray), CborError) {
  case count <= 0 {
    True -> Ok(#(Map(list.reverse(acc)), input))
    False -> {
      use #(key, rest) <- result.try(do_value(input, depth, config))
      use #(next_prev, rest) <- result.try(
        case config.length_first_keys || config.reject_duplicates {
          False -> Ok(#(prev_key, rest))
          True -> {
            // NOTE: with length-first checking enabled, strict decoding implies
            // the re-encoded key equals the consumed key bytes. Only encode keys
            // when an order/duplicate check is active so general keys never panic.
            let key_bytes = encode(key)
            use Nil <- result.try(case config.length_first_keys {
              True -> check_key_order(prev_key, key_bytes)
              False ->
                case prev_key == Some(key_bytes) {
                  True -> Error(DuplicateKey)
                  False -> Ok(Nil)
                }
            })
            Ok(#(Some(key_bytes), rest))
          }
        },
      )
      use #(value, rest) <- result.try(do_value(rest, depth, config))
      decode_map(
        rest,
        depth,
        count - 1,
        [#(key, value), ..acc],
        next_prev,
        config,
      )
    }
  }
}

/// Summary: decodes an indefinite-length byte string; every chunk must be a
/// definite-length byte string. Stops at the break byte `0xff`.
fn decode_indefinite_bytes(
  input: BitArray,
  config: DecodeConfig,
  acc: List(BitArray),
) -> Result(#(Value, BitArray), CborError) {
  case input {
    <<0xff, rest:bits>> ->
      Ok(#(Bytes(bit_array.concat(list.reverse(acc))), rest))
    <<initial, tail:bits>> -> {
      let major = shr(initial, 5)
      let ai = band(initial, 0x1F)
      case major == 2, ai {
        False, _ -> Error(ReservedAdditionalInfo)
        True, 31 -> Error(IndefiniteLength)
        True, _ -> {
          use #(len, after_head) <- result.try(argument(ai, tail, config))
          use #(bytes, rest) <- result.try(take_bytes(after_head, len))
          decode_indefinite_bytes(rest, config, [bytes, ..acc])
        }
      }
    }
    _ -> Error(UnexpectedEof)
  }
}

/// Summary: decodes an indefinite-length text string; every chunk must be a
/// definite-length text string of valid UTF-8 on its own. Stops at `0xff`.
fn decode_indefinite_text(
  input: BitArray,
  config: DecodeConfig,
  acc: List(String),
) -> Result(#(Value, BitArray), CborError) {
  case input {
    <<0xff, rest:bits>> -> Ok(#(Text(string.concat(list.reverse(acc))), rest))
    <<initial, tail:bits>> -> {
      let major = shr(initial, 5)
      let ai = band(initial, 0x1F)
      case major == 3, ai {
        False, _ -> Error(ReservedAdditionalInfo)
        True, 31 -> Error(IndefiniteLength)
        True, _ -> {
          use #(len, after_head) <- result.try(argument(ai, tail, config))
          use #(bytes, rest) <- result.try(take_bytes(after_head, len))
          case bit_array.to_string(bytes) {
            Ok(text) -> decode_indefinite_text(rest, config, [text, ..acc])
            Error(Nil) -> Error(InvalidUtf8)
          }
        }
      }
    }
    _ -> Error(UnexpectedEof)
  }
}

/// Summary: decodes an indefinite-length array until `0xff` in input order.
fn decode_indefinite_array(
  input: BitArray,
  depth: Int,
  config: DecodeConfig,
  acc: List(Value),
) -> Result(#(Value, BitArray), CborError) {
  case input {
    <<0xff, rest:bits>> -> Ok(#(Array(list.reverse(acc)), rest))
    _ -> {
      use #(item, rest) <- result.try(do_value(input, depth, config))
      decode_indefinite_array(rest, depth, config, [item, ..acc])
    }
  }
}

/// Summary: decodes an indefinite-length map until `0xff`, preserving pair
/// order and duplicates unless `config` enables key checks.
fn decode_indefinite_map(
  input: BitArray,
  depth: Int,
  config: DecodeConfig,
  acc: List(#(Value, Value)),
) -> Result(#(Value, BitArray), CborError) {
  case input {
    <<0xff, rest:bits>> -> Ok(#(Map(list.reverse(acc)), rest))
    _ -> {
      use #(key, rest) <- result.try(do_value(input, depth, config))
      use #(value, rest) <- result.try(do_value(rest, depth, config))
      decode_indefinite_map(rest, depth, config, [#(key, value), ..acc])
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
  config: DecodeConfig,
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
      admit_float(f16_bits_to_f64_bits(raw), rest, config)
    }
    26 -> {
      use #(raw, rest) <- result.try(take_uint(input, 4))
      let widened = f32_bits_to_f64_bits(raw)
      let finite = band(shr(raw, 23), 0xFF) != 0xFF
      case
        config.shortest_only
        && finite
        && f16_bits_to_f64_bits(f32_bits_to_f16_bits(raw)) == widened
      {
        True -> Error(NonShortestForm)
        False -> admit_float(widened, rest, config)
      }
    }
    27 -> {
      case input {
        <<hi:32, lo:32, rest:bits>> -> {
          let bits = #(hi, lo)
          let single = f64_bits_to_f32_bits(bits)
          let finite = band(shr(hi, 20), 0x7FF) != 0x7FF
          let fits_half =
            f16_bits_to_f64_bits(f32_bits_to_f16_bits(single)) == bits
          let fits_single = f32_bits_to_f64_bits(single) == bits
          case config.shortest_only && finite && { fits_half || fits_single } {
            True -> Error(NonShortestForm)
            False -> admit_float(bits, rest, config)
          }
        }
        _ -> Error(UnexpectedEof)
      }
    }
    28 | 29 | 30 -> Error(ReservedAdditionalInfo)
    31 -> Error(BareBreak)
    _ -> Ok(#(Simple(ai), input))
  }
}

/// Summary: admits a float bit pattern (`#(hi, lo)` 32-bit halves) as finite
/// `Float` or the dedicated non-finite variants when allowed by `config`.
fn admit_float(
  bits: #(Int, Int),
  rest: BitArray,
  config: DecodeConfig,
) -> Result(#(Value, BitArray), CborError) {
  case band(shr(bits.0, 20), 0x7FF) == 0x7FF {
    False -> Ok(#(Float(float_from_bits(bits)), rest))
    True ->
      case config.non_finite_float {
        False -> Error(NonFiniteFloat)
        True ->
          case #(band(bits.0, 0xF_FFFF), bits.1) != #(0, 0) {
            True -> Ok(#(NaN, rest))
            False ->
              case band(bits.0, 0x8000_0000) != 0 {
                True -> Ok(#(NegativeInfinity, rest))
                False -> Ok(#(PositiveInfinity, rest))
              }
          }
      }
  }
}
