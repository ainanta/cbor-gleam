# cbor_gleam

## About

This library is a CBOR codec for Gleam supporting general RFC 8949 decoding and
strict deterministic encoding. Decoding by default accepts well-formed CBOR
(indefinite lengths, non-shortest forms, unsorted or duplicate map keys, and
non-finite floats), while `cbor.decode_strict` and the default encoder enforce the
RFC 7049 canonical profile: shortest forms, definite lengths, and length-first
map keys (RFC 7049 §3.9) rather than the RFC 8949 Core lexicographic order.

## Features

* Simple API: `cbor.encode` / `cbor.try_encode` and `cbor.decode` / `cbor.decode_strict`
* General decoding of well-formed CBOR, with an opt-in strict canonical mode:

  * Strict mode rejects indefinite lengths, bare break bytes, and non-shortest forms
  * Strict mode sorts and checks map keys by their encoded bytes length-first (RFC 7049 §3.9)
  * Shortest floating-point width that round-trips exactly on encoding
  * Strict UTF-8 validation for text strings

* Configurable canonical encoding via `cbor.encode_with`: length-first (RFC 7049
  §3.9), Core lexicographic (RFC 8949), or caller-given key order, with optional
  duplicate-key checks
* `cbor.decode_one` and `cbor.decode_all` for decoding streams and CBOR Sequences
  (RFC 8742)
* `cbor.to_dynamic` and `cbor.decode_with` for decoding into custom types with
  `gleam/dynamic/decode` decoders
* Rejection of malformed input: invalid UTF-8, reserved additional information,
  bare break bytes, trailing bytes (except in `cbor.decode_one` and
  `cbor.decode_all`), and nesting deeper than 128 levels
* Pure Gleam implementation: no NIF, no port, no FFI; runs on both Erlang and
  JavaScript targets
* Test suite with shared vectors in `vectors/cbor/` and a fixed-seed random fixture
  (`vectors/cbor/random-1000.hex`)

## Installation

Add the package to your Gleam project with
[`gleam add`](https://gleam.run/command-line-reference/#add):

```sh
gleam add cbor_gleam@1
```

If this fails, see the next section.

### Build requirements

To build or test this repository from source you need the following pre-requisites:

* [Gleam](https://gleam.run/getting-started/installing/) >= 1.0
* An [Erlang/OTP](https://www.erlang.org/) installation (for the Erlang target)
* [Node.js](https://nodejs.org/) (for running tests on the JavaScript target)

## Usage

Import the module as `cbor`:

```gleam
import cbor_gleam as cbor
```

### Value

`cbor.Value` models one CBOR data item:

* `Uint(Int)` — unsigned integer (major type 0)
* `Nint(Int)` — negative integer storing the encoded argument `n` for `-1 - n`
  (major type 1); prefer the `cbor.nint(value)` or `cbor.from_int(value)` helper,
  which takes the mathematical value (e.g. `cbor.nint(-1)` is `Nint(0)`) and
  validates the range, and `cbor.to_int(value)` to extract it
* `Bytes(BitArray)` — byte string (major type 2)
* `Text(String)` — UTF-8 text string (major type 3)
* `Array(List(Value))` — array (major type 4)
* `Map(List(#(Value, Value)))` — map as an ordered pair list (major type 5); entries
  may be given in any logical order; `cbor.encode` re-sorts them length-first, and
  `cbor.encode_with` controls key order and duplicate handling
* `Tag(Int, Value)` — tag (major type 6)
* `Float(Float)` — finite floating-point number (major type 7)
* `NaN`, `PositiveInfinity`, `NegativeInfinity` — non-finite floating-point values
  (major type 7), encoded as canonical half precision (`f97e00`, `f97c00`,
  `f9fc00`) on both targets; general `cbor.decode` maps all NaN payloads to `NaN`
* `Bool(Bool)`, `Null`, `Undefined`, `Simple(Int)` — simple values (major type 7;
  `Simple` admits `0..=19` and `32..=255`)

### Basic Usage

```gleam
import cbor_gleam as cbor

pub fn main() -> Nil {
  let value =
    cbor.Map([
      #(cbor.Text("delta"), cbor.nint(-1)),
      #(cbor.Text("hello"), cbor.Text("world")),
    ])
  let bytes = cbor.encode(value)
  let assert Ok(decoded) = cbor.decode(bytes)
  decoded == value
}
```

Two default encoder entry points are provided:

* `cbor.encode(value) -> BitArray` — fast path; panics if the value violates the
  `Value` invariants (duplicate map keys, out-of-range arguments, or inadmissible
  `Simple` values).
* `cbor.try_encode(value) -> Result(BitArray, cbor.EncodeError)` — same output,
  but reports invariant violations as data: `DuplicateMapKey`,
  `ArgumentOutOfRange(Int)`, `InvalidSimpleValue(Int)`. Prefer this when values
  may come from external input.

`cbor.encode_with(value, options)` and `cbor.try_encode_with(value, options)` take
an `cbor.EncodeOptions(key_order, reject_duplicate_keys)`. `cbor.KeyOrder` is
`GivenOrder` (caller order), `Core` (bytewise order of encoded key bytes, RFC 8949),
or `LengthFirst` (RFC 7049 §3.9); `cbor.general_encode_options()` and
`cbor.canonical_encode_options()` are presets for the two modes.

`cbor.decode` decodes general well-formed CBOR and returns `Error(CborError)` for
malformed input; `cbor.decode_strict` applies strict canonical rules instead
(rejecting duplicate keys, non-shortest forms, indefinite lengths, misordered map
keys, and non-finite floats). Both reject trailing bytes after the item;
`cbor.decode_one` returns `#(value, rest_bytes)` without a trailing-byte check,
and `cbor.decode_all` decodes a sequence of items. `CborError` variants are
structured for programmatic branching: `UnexpectedEof`, `DuplicateKey`,
`NonShortestForm`, `IndefiniteLength`, `ReservedAdditionalInfo`, `BareBreak`,
`InvalidUtf8`, `ReservedSimpleValue`, `NonFiniteFloat`, `MapKeysMisordered`,
`DepthLimitExceeded`, `TrailingData`, and `IntegerOutOfRange`. `cbor.reject_rule`
maps any of them onto the shared-vector vocabulary (`duplicate-key`,
`non-shortest-form`, `indefinite-length`, `malformed`).

To decode into custom types, pass `gleam/dynamic/decode` decoders to
`cbor.decode_with(bytes, decoder)`, which decodes in general mode and converts the
result with `cbor.to_dynamic` before running the decoder. Integer arguments in
`Uint`/`Nint`/`Tag` span the u64 range on Erlang and `0..=2^53 - 1` on JavaScript
(negative values down to `-2^53`); 8-byte arguments above JavaScript's safe integer
range decode to `Error(IntegerOutOfRange)`.

## Testing

Run the full check from the repository root:

```sh
gleam format --check src test && gleam check
gleam test --target erlang && gleam test --target javascript
```

The test suite covers:

* every positive and negative vector in `vectors/cbor/*.json` (negative vectors
  against `cbor.decode_strict`)
* general-mode decoding of indefinite lengths, non-shortest forms, unsorted and
  duplicate keys, and non-finite floats, plus strict rejection of them and of
  invalid UTF-8 and excessive nesting
* encoding options, `gleam/dynamic/decode` integration, and the fixed-seed 32-bit
  LCG generator checked against `vectors/cbor/random-1000.hex` on both targets

## Security

This library has not been tested against malicious input. In theory it should be as
safe as JSON, since the decoder does not execute any code. `cbor.decode_strict`
rejects indefinite-length items, non-shortest forms, duplicate map keys, and
trailing data, while `cbor.decode` accepts well-formed non-canonical encodings.
Both limit nesting depth to 128 to prevent stack exhaustion and reject declared
counts or lengths that cannot fit in the remaining bytes.

## License

This project is licensed under the BSD 3-Clause License. See [LICENSE](LICENSE).
