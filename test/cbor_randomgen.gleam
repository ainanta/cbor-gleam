//// Random Value generator: fixed-seed 32-bit linear congruential generator.

import cbor_gleam.{type Value} as cbor
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub const seed = 0xC0B0_5EED

pub const case_count = 1000

pub const max_depth = 4

const mask32 = 0xFFFF_FFFF

/// Summary: 32-bit LCG generator state; `state` is in `0..=2^32 - 1`.
pub type Rng {
  Rng(state: Int)
}

/// Summary: advances the generator, returning one 32-bit output and the next state.
///
/// Invariants: state' = (state * 1664525 + 1013904223) mod 2^32. The product
/// is at most ~7.15e15, below the JS safe-integer limit (2^53 - 1 ~ 9.007e15),
/// so the arithmetic is exact on both Erlang and JavaScript. Output is `state'`.
pub fn next(rng: Rng) -> #(Int, Rng) {
  let state = int.bitwise_and(rng.state * 1_664_525 + 1_013_904_223, mask32)
  #(state, Rng(state))
}

/// Summary: generates one random Value; `depth` starts at 0.
///
/// Invariants: kind = next() % 12 while depth < max_depth, next() % 9 at the
/// depth cap (leaf kinds 0..=8 only); children are generated at depth + 1,
/// map keys before their values, tag numbers before tagged content.
pub fn gen_value(rng: Rng, depth: Int) -> #(Value, Rng) {
  let #(roll, rng) = next(rng)
  let kinds = case depth < max_depth {
    True -> 12
    False -> 9
  }
  case roll % kinds {
    0 -> {
      let #(n, rng) = next(rng)
      #(cbor.Uint(n), rng)
    }
    1 -> {
      let #(n, rng) = next(rng)
      #(cbor.Nint(n), rng)
    }
    2 -> gen_bytes(rng)
    3 -> gen_text(rng)
    4 -> gen_float(rng)
    5 -> {
      let #(n, rng) = next(rng)
      #(cbor.Bool(n % 2 == 0), rng)
    }
    6 -> #(cbor.Null, rng)
    7 -> #(cbor.Undefined, rng)
    8 -> {
      let #(roll, rng) = next(rng)
      case roll % 256 {
        // NOTE: 20..=31 is reserved in the data model; remap to 0.
        n if n >= 20 && n <= 31 -> #(cbor.Simple(0), rng)
        n -> #(cbor.Simple(n), rng)
      }
    }
    9 -> gen_array(rng, depth)
    10 -> gen_map(rng, depth)
    _ -> {
      let #(tag, rng) = next(rng)
      let #(inner, rng) = gen_value(rng, depth + 1)
      #(cbor.Tag(tag, inner), rng)
    }
  }
}

/// length = next() % 17; each byte = next() % 256.
fn gen_bytes(rng: Rng) -> #(Value, Rng) {
  let #(roll, rng) = next(rng)
  let #(bytes, rng) =
    gen_loop(rng, roll % 17, <<>>, fn(rng, acc) {
      let #(b, rng) = next(rng)
      let byte = b % 256
      #(rng, <<acc:bits, byte>>)
    })
  #(cbor.Bytes(bytes), rng)
}

/// length = next() % 13; each char = alphabet[next() % 12] with
/// alphabet = [0x61, 0x7A, 0x41, 0x5A, 0x30, 0x39, 0x20, 0x4E2D, 0x6587,
/// 0x1F600, 0xE9, 0x0A].
fn gen_text(rng: Rng) -> #(Value, Rng) {
  let #(roll, rng) = next(rng)
  let #(codepoints, rng) =
    gen_loop(rng, roll % 13, [], fn(rng, acc) {
      let #(c, rng) = next(rng)
      #(rng, [alphabet(c % 12), ..acc])
    })
  let assert Ok(text) =
    codepoints
    |> list.reverse
    |> list.try_map(string.utf_codepoint)
    |> result.map(string.from_utf_codepoints)
  #(cbor.Text(text), rng)
}

fn alphabet(index: Int) -> Int {
  case index {
    0 -> 0x61
    1 -> 0x7A
    2 -> 0x41
    3 -> 0x5A
    4 -> 0x30
    5 -> 0x39
    6 -> 0x20
    7 -> 0x4E2D
    8 -> 0x6587
    9 -> 0x1F600
    10 -> 0xE9
    _ -> 0x0A
  }
}

/// Consumes exactly two draws per float. Builds a 32-bit IEEE 754 float bit
/// pattern: sign from draw 1 bit 31, exponent `draw 2 % 254 + 1` (in 1..=254,
/// never 0 subnormal or 255 Inf/NaN), mantissa from draw 1 bits 9..=31. Every
/// normal f32 value is exact in f64, so it narrows and round-trips cleanly.
fn gen_float(rng: Rng) -> #(Value, Rng) {
  let #(r1, rng) = next(rng)
  let #(r2, rng) = next(rng)
  let sign = int.bitwise_and(r1, 0x8000_0000)
  let exponent = int.bitwise_shift_left(r2 % 254 + 1, 23)
  let mantissa = int.bitwise_and(int.bitwise_shift_right(r1, 9), 0x7F_FFFF)
  let bits = int.bitwise_or(int.bitwise_or(sign, exponent), mantissa)
  let assert <<f:32-float>> = <<bits:32>>
  #(cbor.Float(f), rng)
}

/// length = next() % 9; children generated left to right at depth + 1.
fn gen_array(rng: Rng, depth: Int) -> #(Value, Rng) {
  let #(roll, rng) = next(rng)
  let #(items, rng) =
    gen_loop(rng, roll % 9, [], fn(rng, acc) {
      let #(item, rng) = gen_value(rng, depth + 1)
      #(rng, [item, ..acc])
    })
  #(cbor.Array(list.reverse(items)), rng)
}

/// length = next() % 9; each entry draws its key before its value, both at depth + 1.
/// Entries whose deterministically encoded key already appeared are discarded.
fn gen_map(rng: Rng, depth: Int) -> #(Value, Rng) {
  let #(roll, rng) = next(rng)
  let #(entries, rng) =
    gen_loop(rng, roll % 9, [], fn(rng, acc) {
      let #(key, rng) = gen_value(rng, depth + 1)
      let #(value, rng) = gen_value(rng, depth + 1)
      let is_duplicate =
        list.any(acc, fn(entry: #(Value, Value)) {
          cbor.encode(entry.0) == cbor.encode(key)
        })
      case is_duplicate {
        True -> #(rng, acc)
        False -> #(rng, [#(key, value), ..acc])
      }
    })
  #(cbor.Map(list.reverse(entries)), rng)
}

fn gen_loop(
  rng: Rng,
  count: Int,
  acc: acc,
  step: fn(Rng, acc) -> #(Rng, acc),
) -> #(acc, Rng) {
  case count <= 0 {
    True -> #(acc, rng)
    False -> {
      let #(rng, acc) = step(rng, acc)
      gen_loop(rng, count - 1, acc, step)
    }
  }
}
