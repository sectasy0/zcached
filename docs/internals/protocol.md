# Wire protocol specification

This document defines zcached's own 1.0 request and response wire protocol.
Its value encodings resemble RESP, but its framing and command behavior are
zcached-specific; standard Redis clients cannot be used without an adapter.

## Terminology

A **value** is one typed protocol unit such as a bulk string, integer, array, or
map. A **frame** is exactly one top-level value followed by the zcached frame
delimiter byte `0x03` (ETX).

CRLF means the two bytes `0x0d 0x0a`.

## Transport and framing

- TCP carries a byte stream in either plaintext or TLS, according to server
  configuration. TLS begins at connection establishment; there is no STARTTLS.
- Each request is encoded as a frame ending in ETX:

  ```text
  <encoded-value>\x03
  ```

- Each response is encoded as a value followed by the same ETX delimiter.
  The delimiter is not part of the encoded value and must not be interpreted as
  application data.
- The end of a frame follows from the declared lengths and counts, not from a
  search for ETX. A receiver decodes one complete value and then expects ETX. Bulk
  strings may contain arbitrary bytes, including CRLF, `0x00`, `0x03`, and non-UTF-8.
- Requests may be fragmented across reads or pipelined by concatenating frames.
  A response is produced in request order.
- A request that violates the encoding rules ends at the next `0x03` byte, at
  which the server replies with an error and resumes reading. Bytes of a malformed
  request can therefore be taken for further requests; clients should close the
  connection after an unexpected `UNPROCESSABLE`.
- Incomplete frames remain buffered until more data arrives or a configured
  timeout closes the connection. Empty frames are invalid.

## Value encoding

Lengths and counts are non-negative decimal ASCII integers. Counts cannot
exceed addressable limits. Integers are signed 64-bit decimal values.

### Simple string

```text
+<non-empty text>\r\n
```

The payload must not contain CR or LF; it may contain `0x03`. Simple strings are primarily status
replies such as `OK` and `PONG`.

### Bulk string

```text
$<byte-length>\r\n<payload>\r\n
```

`<byte-length>` is measured in bytes. The declared number of bytes is consumed
before the final CRLF, so payloads may contain arbitrary binary bytes. An empty
payload is valid:
`$0\r\n\r\n`.

### Error

```text
-<CODE>\r\n
```

Error payloads sent by the server are stable uppercase code names, listed in
[commands.md](commands.md). Only responses may contain errors: a request that
contains one, at any depth, is rejected with `UNPROCESSABLE`.

### Integer

```text
:<decimal integer>\r\n
```

Values must fit in a signed 64-bit integer.

### Float

```text
,<decimal floating-point value>\r\n
```

Floats are IEEE 754 double-precision values and may use fractional and exponent
notation accepted by the zcached decimal parser.

### Boolean

```text
#t\r\n
#f\r\n
```

The request parser accepts lower- or upper-case `t` and `f`; the encoder emits
lower-case values.

### Null

```text
_\r\n
```

### Array

```text
*<count>\r\n<value-1>...<value-count>
```

Elements are recursively encoded values. Empty arrays are valid.

### Map

```text
%<pair-count>\r\n<key-1><value-1>...<key-n><value-n>
```

Each key must be a bulk string or simple string. Values may use any supported
type. Duplicate keys are resolved by the last parsed value. Clients must not
rely on the entry order. Empty maps are encodable, but rejected as request
values by the 1.0 parser.

### Ordered set

```text
/<count>\r\n<value-1>...<value-count>
```

Values are unique and returned in insertion order.

### Unordered set

```text
~<count>\r\n<value-1>...<value-count>
```

Values are unique, with no iteration-order guarantee.

### Equality of set elements

Values of different types are never equal. Arrays are equal if they hold equal
values in the same order. Maps and sets are equal if they hold equal entries,
in any order. Zero equals negative zero, and NaN equals itself.

## Commands

A client request must be an array. Its first element must be a bulk string
containing the command name; command matching is case-insensitive. Remaining
elements are command arguments:

```text
*3\r\n
$3\r\nSET\r\n
$3\r\nkey\r\n
$5\r\nvalue\r\n
\x03
```

Non-array top-level values produce `UNKNOWN_COMMAND`. Arity and argument
validation rules are command-specific and documented in
[commands.md](commands.md). `PEXPIREAT` is an internal persistence record and
is not part of the public command protocol.

## Responses

A successful command writes the type encoded by that command, followed by ETX.
Examples:

```text
+OK\r\n\x03
:42\r\n\x03
$5\r\nhello\r\n\x03
_\r\n\x03
```

Errors use:

```text
-<CODE>\r\n\x03
```

Protocol errors in a complete frame do not close the connection. A client may
continue sending additional frames after receiving one. The exception is input
whose first byte is not a type marker, a line break, or the delimiter: it belongs
to another protocol such as HTTP, so the server replies `UNPROCESSABLE` once,
without waiting for a delimiter, and closes the connection. Exceeding the
request-size limit, timeouts, and transport failures also close the connection.

## Limits and malformed input

- `.max_request_size` limits the unread request bytes of a connection, complete or
  not. The server closes the connection without a reply when it is exceeded,
  because the boundary of the oversized request is unknown.
- `.max_request_elements` limits the elements of all arrays, maps (two per entry), and
  sets in one request, nested ones included. Larger requests return
  `PAYLOAD_EXCEEDED` and the connection stays open.
- There is no separate limit for bulk strings.
- Missing or incorrect CRLF, invalid numeric syntax, truncated payloads,
  unsupported type markers, and malformed values return the documented stable
  error code for that parser failure.
- An encoder error rolls back any partial response for the current command and
  emits an error response instead.

## 1.x compatibility

Type markers, value layouts, CRLF rules, the outer ETX frame delimiter,
response order, and documented command response types are stable through the
1.x major line.
