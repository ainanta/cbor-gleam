# cbor_gleam

## About

This library is a strict, deterministic CBOR codec for Gleam. It accepts only RFC 7049
canonical encoding — shortest forms, definite lengths, and length-first map keys — and
rejects everything else. Built on [RFC 8949](https://www.rfc-editor.org/rfc/rfc8949.html),
it uses the original RFC 7049 §3.9 length-first map ordering rather than the RFC 8949
Core lexicographic order.

## Features

* Simple API: `cbor.encode` / `cbor.try_encode` and `cbor.decode`
* Deterministic encoding only:

  * Definite-length items only; indefinite lengths and bare break bytes are rejected
  * Shortest-form arguments and lengths
  * Map keys sorted length-first by their encoded bytes (RFC 7049 §3.9)
  * Shortest floating-point width that round-trips exactly
  * Strict UTF-8 validation for text strings

* Strict rejection of malformed input: duplicate map keys, non-shortest forms,
  indefinite-length items, misordered map keys, trailing bytes, and nesting deeper
  than 128 levels
* Pure Gleam implementation: no NIF, no port, no FFI
* Test suite with shared vectors in `vectors/cbor/` and a fixed-seed random fixture
  (`vectors/cbor/random-1000.hex`)

## Installation

Add the package to your Gleam project with
[`gleam add`](https://gleam.run/command-line-reference/#add):

```sh
gleam add cbor_gleam
```

If this fails, see the next section.

### Build requirements

To build or test this repository from source you need the following pre-requisites:

* [Gleam](https://gleam.run/getting-started/installing/) >= 1.0
* An [Erlang/OTP](https://www.erlang.org/) installation (the test suite runs on the
  Erlang target)

## Usage

Import the module as `cbor`:

```gleam
import cbor_gleam as cbor
```

### Value

`cbor.Value` models one CBOR data item:

* `Uint(Int)` — unsigned integer (major type 0)
* `Nint(Int)` — negative integer storing the encoded argument `n` for `-1 - n`
  (major type 1); prefer the `cbor.nint(value)` helper, which takes the
  mathematical value (e.g. `cbor.nint(-1)` is `Nint(0)`) and validates the range
* `Bytes(BitArray)` — byte string (major type 2)
* `Text(String)` — UTF-8 text string (major type 3)
* `Array(List(Value))` — array (major type 4)
* `Map(List(#(Value, Value)))` — map as an ordered pair list (major type 5); entries
  may be given in any logical order, and the encoder re-sorts them length-first
* `Tag(Int, Value)` — tag (major type 6)
* `Float(Float)` — finite floating-point number (major type 7)
* `Bool(Bool)`, `Null`, `Undefined`, `Simple(Int)` — simple values (major type 7)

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

Two encoder entry points are provided:

* `cbor.encode(value) -> BitArray` — fast path; panics if the value violates the
  `Value` invariants (duplicate map keys, out-of-range arguments, NaN/Infinity, or
  inadmissible `Simple` values).
* `cbor.try_encode(value) -> Result(BitArray, cbor.EncodeError)` — same output,
  but reports invariant violations as data: `DuplicateMapKey`,
  `ArgumentOutOfRange(Int)`, `FloatNotFinite`, `InvalidSimpleValue(Int)`. Prefer
  this when values may come from external input.

`cbor.decode` returns `Error(CborError)` for rejected input; every error aborts
decoding without recovering or normalizing. `CborError` variants are structured for
programmatic branching: `UnexpectedEof`, `DuplicateKey`, `NonShortestForm`,
`IndefiniteLength`, `ReservedAdditionalInfo`, `BareBreak`, `InvalidUtf8`,
`ReservedSimpleValue`, `NonFiniteFloat`, `MapKeysMisordered`, `DepthLimitExceeded`,
and `TrailingData`. `cbor.reject_rule` maps any of them onto the shared-vector
vocabulary (`duplicate-key`, `non-shortest-form`, `indefinite-length`, `malformed`).

## Testing

Run the full check from the repository root:

```sh
gleam format --check src test && gleam check && gleam test
```

The test suite covers:

* every positive and negative vector in `vectors/cbor/*.json`
* rejection rules for duplicate keys, non-shortest forms, indefinite lengths,
  misordered map keys, invalid UTF-8, NaN/Infinity, and excessive nesting
* the fixed-seed SplitMix64 generator, checked against `vectors/cbor/random-1000.hex`

## Security

This library has not been tested against malicious input. In theory it should be as
safe as JSON, since the decoder does not execute any code. The decoder additionally
rejects indefinite-length items, non-shortest forms, duplicate map keys, and trailing
data, and limits nesting depth to 128 to prevent stack exhaustion.

## License

This project is licensed under the BSD 3-Clause License. See [LICENSE](LICENSE).
