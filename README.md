# PPNet

[![Hex.pm](https://img.shields.io/hexpm/v/pp_net.svg)](https://hex.pm/packages/pp_net)
[![Hex Docs](https://img.shields.io/badge/docs-hexdocs-blue.svg)](https://hexdocs.pm/pp_net)
[![License](https://img.shields.io/hexpm/l/pp_net.svg)](https://github.com/monoflow-ayvu/pp_net/blob/main/LICENCE)
[![Changelog](https://img.shields.io/badge/changelog-md-blue.svg)](https://github.com/monoflow-ayvu/pp_net/blob/main/CHANGELOG.md)

Message protocol with error correction (Reed-Solomon) and framing (COBS).

## Installation

If [available on Hex](https://hex.pm/docs/publish), add the dependency to your list in `mix.exs`:

```elixir
def deps do
  [
    {:pp_net, "~> 0.6.0"}
  ]
end
```

## Transport layer: COBS and Reed-Solomon

Each message is encoded in two stages before being sent on the wire:

1. **Frame**  
   Build the frame: `type` (1 byte) + `body` (variable). There is no separate checksum field; Reed-Solomon provides integrity.

2. **Reed-Solomon**  
   The frame is encoded with **Reed-Solomon** over GF(2⁸), polynomial `0x11D`, **first root 0**, and
   8 parity bytes, allowing up to 4 corrupted bytes in the block to be corrected. Maximum block size
   is 255 bytes (typical RS limit in GF(2⁸)). A first-root-1/CCSDS variant is not compatible.

3. **COBS**  
   The result is encoded with **COBS** (_Consistent Overhead Byte Stuffing_): the byte `0x00` is reserved as the frame delimiter, and the payload is escaped so it never contains `0x00`. Frames can thus be delimited reliably in a stream.

4. **Separator**  
   A single `0x00` byte is appended after each encoded message, marking the end of the frame.

**Decoding:** the receiver splits the stream on `0x00`, decodes each block with COBS, applies Reed-Solomon to correct errors, then parses the frame (type + body).

| Step   | Encode           | Decode          |
| ------ | ---------------- | --------------- |
| Frame  | type + body      | —               |
| RS     | + 8 parity bytes | correction      |
| COBS   | byte stuffing    | unstuff         |
| Stream | …payload…`0x00`  | split by `0x00` |

## Frame structure (after Reed-Solomon)

All messages share the same logical layout before COBS:

| Field | Type   | Bytes    |
| ----- | ------ | -------- |
| type  | uint8  | 1        |
| body  | binary | variable |

The full block (type + body) is protected by 8 Reed-Solomon parity bytes. Fixed-width integers in
binary bodies are **big-endian**. With the default 254-byte encoded frame limit, the largest body is
243 bytes: type (1) + body + parity (8) + COBS overhead (1) + delimiter (1).

---

## Message formats (body)

### Types 1–4: MessagePack body

Hello (1), SingleCounter (2), Ping (3), and Event (4) use **MessagePack** for the body.

---

### Type 1 — Hello

Body: MessagePack array (fields in order).

| Field            | Type                          |
| ---------------- | ----------------------------- |
| unique_id        | string                        |
| board_identifier | string                        |
| version          | integer                       |
| board_version    | integer                       |
| boot_id          | integer                       |
| ppnet_version    | integer                       |
| datetime         | integer (Unix ts)             |
| capabilities     | integer bitfield (optional)   |
| extra            | map (optional)                |

`Hello.capabilities` is a list of atoms in the Elixir API. `pack/1` serializes it as an integer
bitfield; receivers ignore unassigned higher bits:

| Capability | Bit | Meaning |
| --- | --- | --- |
| `:brotli` | `0x01` | Accepts Brotli-compressed ConfigData |
| `:gzip` | `0x02` | Accepts gzip-compressed ConfigData |
| `:heatshrink` | `0x04` | Accepts raw Heatshrink ConfigData and MQTT OTA streams |
| `:mqtt_ota` | `0x08` | Accepts `MQTTOTARequest` and server-streamed firmware |
| `:http_ota` | `0x10` | Accepts URL-based `OTARequest` |
| `:config_json` | `0x20` | Accepts JSON ConfigData |
| `:config_msgpack` | `0x40` | Accepts MessagePack ConfigData |

An empty list is omitted from the wire, preserving the legacy seven-element body; missing
capabilities decode as `[]`. Legacy peers with neither ConfigData format bit must be treated as
JSON-only. Plain ConfigData remains available without a compression capability.

`Hello.extra` is an open map for arbitrary key/value data. Unknown keys and nested MessagePack values
are preserved. These cellular identifiers are well-known keys; their values are digit strings:

| Key | Conventional shape |
| --- | --- |
| `imei` | 15 digits |
| `imsi` | 14–15 digits |
| `iccid` | 19–20 digits |
| `eid` | 32 digits |

These shapes are conventions, not extra validation imposed by `Hello.pack/1`. A non-empty map is
encoded at index 8; the capabilities bitfield is then always present at index 7, using `0` when there
are no capabilities. An empty map is omitted. Decoded `datetime` values must be positive Unix
timestamps; devices with an unset clock may send `1` rather than the invalid `0`. The conventional
packed firmware `version` is `major*10000 + minor*100 + patch` when the peer uses numeric semantic
versions.

**Backward compatibility:** A 6-element list without `datetime` is still accepted; `datetime` will be `nil` and `capabilities` will be `[]`. Seven- and eight-element lists without `extra` are also accepted with `extra: %{}`. Missing capabilities decode as `[]`.

---

### Type 2 — SingleCounter

Body: MessagePack array.

| Field       | Type              |
| ----------- | ----------------- |
| kind        | string            |
| value       | any               |
| pulses      | integer           |
| duration_ms | integer           |
| datetime    | integer (Unix ts) |
| hop         | integer (0–255)   |

`hop` is the address of the device that generated the counter on the board's internal bus; `0` is the board itself.

**Backward compatibility:** A 5-element list without `hop` is still accepted; `hop` will be `0`. A 4-element list without `datetime` is still accepted; `datetime` will be `nil` and `hop` will be `0`.

---

### Type 3 — Ping

Body: MessagePack array with 11 elements in order:

| Field              | Type    | Validation                        | Wire format / notes                                                                                       |
| ------------------ | ------- | --------------------------------- | --------------------------------------------------------------------------------------------------------- |
| session_id         | string  | UUID format                       | List of 16 integers (bytes); decoded to UUID string                                                       |
| temperature        | float   | —                                 | —                                                                                                         |
| uptime_ms          | integer | —                                 | —                                                                                                         |
| location           | list    | lat/lon: float, accuracy: integer | `[lat, lon, accuracy]`                                                                                    |
| cpu                | float   | 0.0 <= cpu <= 1.0                 | —                                                                                                         |
| tpu_memory_percent | integer | 0 <= value <= 100                 | % of TPU memory                                                                                           |
| tpu_ping_ms        | integer | —                                 | TPU ping time (ms)                                                                                        |
| wifi               | list    | max 10 entries                    | List of **7-byte binaries**: 6 bytes MAC (raw) + 1 byte RSSI (signed int8, dBm)                          |
| storage            | list    | total/used: integer               | `[total, used]` (2 integers, kilobytes — clients must convert before sending; receivers always assume KB) |
| datetime           | integer | —                                 | Unix timestamp (seconds)                                                                                  |
| extra              | map     | —                                 | Optional key/value data                                                                                   |

**Backward compatibility:** A 9-element list without `session_id` is still accepted; `session_id` will be `nil`. A 10-element list without `datetime` is still accepted; `datetime` will be `nil`.

`location` values `[0.0, 0.0, accuracy]` conventionally mean “no position” and must not be stored as
a real fix. `accuracy` is meters; `1000` is eio's default when no estimate is available. A Ping
`datetime` of `0` means the device clock is unset.

`Ping.extra` remains open, but these keys are well-known. Values are integers and unavailable values
are omitted:

| Key | Meaning |
| --- | --- |
| `bat` | Battery percentage |
| `mv` | Battery pack millivolts |
| `ma` | Battery milliamps |
| `ext` | External power: `1` present, `0` absent |
| `di` | Digital inputs bitfield: bit 0 = DI1, bit 1 = DI2 |
| `do` | Digital outputs bitfield: bit 0 = OUT1 driven |
| `ai1` | Analog input 1 in hundredths of a volt (`1234` = 12.34 V) |
| `rat` | Mobile technology: `2` GSM, `3` WCDMA, `4` LTE |
| `mcc` | Mobile country code |
| `mnc` | Mobile network code |
| `tac` | Tracking area (LTE) or location area (GSM/WCDMA) |
| `cid` | Serving cell ID |

eio currently limits itself to 12 `int32` entries with short names; those are implementation limits,
not additional wire restrictions on the open map.

**WiFi encoding:** Each entry is 7 bytes: MAC address as 6 raw bytes (no colon-separated string), then RSSI as one signed byte. This keeps the payload small so the ping stays within a single frame.

---

### Type 4 — Event

Body: MessagePack array `[kind, data, datetime, hop]`.

| Field    | Type            | Notes                                                                                                         |
| -------- | --------------- | ------------------------------------------------------------------------------------------------------------- |
| kind     | integer         | 1 = detection, 2 = ble_scan, 3 = hop_network_structure                                                        |
| data     | map             | Example payload: `{"image_id" => <16-byte UUID binary>, "d" => [...]}`                                       |
| datetime | integer         | Unix timestamp (seconds)                                                                                      |
| hop      | integer (0–255) | Address of the device that generated the event on the board's internal bus; `0` is the board itself          |

**Event kinds:** This table is the source of truth for `kind` codes. A new kind only exists once it has been added here (and to `@event_kind_to_code` in `lib/pp_net/message/event.ex`).

| Code | Name (Elixir atom)       | Description         | `data`                                                  |
| ---- | ------------------------ | ------------------- | ------------------------------------------------------- |
| 1    | `detection`              | Object detection    | `{"image_id" => <16-byte UUID binary>, "d" => [...]}`   |
| 2    | `ble_scan`               | BLE Scan            | Versioned scan map, below                               |
| 3    | `hop_network_structure`  | HOPNetworkStructure | Versioned network-snapshot map, below                   |

For `:ble_scan`, `data` has this versioned shape:

```elixir
%{
  "v" => 1,
  "w" => window_ms,
  "n" => devices_observed,
  "h" => reports_heard_including_repeats,
  "d" => [
    [mac_6_byte_binary, address_type, [
      [kind, rssi_dbm, reads, age_100ms, raw_advertising_binary],
      [kind, rssi_dbm, reads, age_100ms, company, raw_advertising_binary]
    ]]
  ]
}
```

`d` contains the device groups included in this Event and can have fewer than `n` entries when the
sender truncates a scan to fit a frame. `company` is present only when manufacturer data supplies it,
and always immediately precedes the raw payload. `age_100ms` is age in units of 100 ms. MAC addresses
and advertising payloads are binary values and need not be UTF-8; Event packing and parsing preserve
arbitrary nested binaries.

#### HOPNetworkStructure

For `:hop_network_structure`, `data` is a versioned, complete network snapshot with this exact Elixir
representation:

```elixir
%{
  "v" => 1,
  "d" => [
    [entry_hop, device_id, metadata_map],
    ...
  ]
}
```

Its MessagePack wire equivalent inside the existing Event envelope is:

```text
[3, {"v": 1, "d": [[entry_hop, device_id, {metadata}], ...]}, datetime, 0]
```

For example, this canonical snapshot contains two peers:

```text
[3,
 {"v":1, "d":[
   [1, "aabbccddeeff", {"fw":10203}],
   [2, "112233445566", {}]
 ]},
 1796380800,
 0]
```

The fields and snapshot semantics are normative:

- The outer `hop` is `0`: the gateway originated the snapshot.
- `entry_hop` is the peer's PPNet HOP, derived from its one-based transport peer ID by subtracting
  one. Transport ID `2` therefore becomes HOP `1`, and transport ID `253` becomes HOP `252`. Only
  the HOP is transmitted. Valid entry HOPs are integers in `1..252`.
- `device_id` is the exact remote Hello/server `unique_id` string, with the protocol's maximum of 32
  characters. Do not hex-decode it, substitute a transport address, or place an enrollment RID in
  this field. Producers must obtain the identity asynchronously without changing fixed-size
  enrollment packets, cache it with the peer's current address and enrollment RID, and invalidate
  that cached identity whenever the RID changes.
- Every entry is exactly three elements, and its third element is always a map, `%{}` when unused.
  Top-level `data` is also a map so later fields do not alter the entry tuple. `"v" => 1` versions
  this Event-kind schema.
- Each snapshot lists every active peer. `"d" => []` is a valid snapshot meaning no peers remain. A
  consumer keyed by `(gateway device ID, entry_hop)` replaces its complete previous snapshot for that
  gateway; producers do not send separate removal entries.
- Consumers ignore unknown metadata keys. They reject the entire snapshot, without partially applying
  it, for duplicate entry HOPs, invalid device IDs, or entry HOPs outside `1..252`.

These producer and consumer obligations do not add nested-data validation to `Event.pack/1` or
`Event.parse/1`. As with the versioned scan Event, the codec continues to accept an opaque map for
every known kind.

The packed-Event-body size model below excludes the PPNet type byte, Reed-Solomon, COBS, delimiter,
and chunk overhead. Let `I` be the encoded device-ID size and assume a five-byte uint32 timestamp,
one-byte entry HOPs (`1..127`), empty metadata maps, and no additional top-level fields:

- For `0 <= N <= 15`, `B(N) = 15 + (3 + I) * N`. Each peer contributes a one-byte tuple header, a
  one-byte HOP, `I` ID bytes, and a one-byte empty map.
- At `N = 16`, the device array changes from fixarray to array16 and adds two bytes:
  `B(16) = 17 + 16 * (3 + I)` under the same assumptions.
- For an ASCII string of byte length `L <= 31`, `I = 1 + L`; a 32-byte string has `I = 34`. Entry
  HOPs `128..252` occupy two bytes and therefore require adjusting the per-peer total.

**Backward compatibility:** A 3-element list without `hop` is still accepted; `hop` will be `0`. A 2-element list without `datetime` is still accepted; `datetime` will be `nil` and `hop` will be `0`.

---

### Type 5 — Image

Body: fixed header + raw image data.

| Field     | Type          | Bytes                     |
| --------- | ------------- | ------------------------- |
| id        | binary        | 16 (UUIDv4)               |
| format    | uint8         | 1 (1=jpeg, 2=webp, 3=png, 4=h264) |
| hop       | uint8         | 1 (address of the device that captured the image on the board's internal bus; 0 = the board itself) |
| datetime  | uint32 (Unix) | 4                         |
| data_size | uint32        | 4                         |
| data      | binary        | data_size                 |

**H.264 (`4`):** `data` must be an Annex-B byte stream — NAL units prefixed with a `00 00 01` or `00 00 00 01` start code. `pack/1` rejects other framings (e.g. AVCC/length-prefixed) with `%PPNet.PackError{reason: :not_annex_b}`.

**Backward compatibility:** The parser tries these formats in order: (1) v0.1.6 without `hop`,
(2) the current hop-bearing layout, and (3) the oldest `id + format + data` layout. The first two match
only when total body length is exactly their fixed prefix (25 or 26 bytes) plus `data_size`; this
length check disambiguates the layouts. Legacy parses default to `hop: 0`, and the oldest also gets
`datetime: nil`.

When the encoded image (or any message) exceeds the channel limit, it is sent as chunked messages (types 6 and 7).

---

### Type 6 — ChunkedMessageHeader (chunked message header)

Used when the payload is too large for a single frame (e.g. image). The body is fixed binary.

| Field          | Type          | Bytes |
| -------------- | ------------- | ----- |
| message_module | uint8         | 1     |
| transaction_id | uint32        | 4     |
| datetime       | uint32 (Unix) | 4     |
| total_chunks   | uint16        | 2     |

Total header body: 11 bytes.

`message_module` is the type code of the original message. Only these types can be chunked:

| Code | Message       |
| ---- | ------------- |
| 1    | Hello         |
| 2    | SingleCounter |
| 3    | Ping          |
| 4    | Event         |
| 5    | Image         |
| 9    | ConfigData    |
| 11   | Document      |
| 12   | OTARequest    |

---

### Type 7 — ChunkedMessageBody (fragment)

| Field          | Type          | Bytes      |
| -------------- | ------------- | ---------- |
| transaction_id | uint32        | 4          |
| datetime       | uint32 (Unix) | 4          |
| chunk_index    | uint16        | 2          |
| chunk_size     | uint8         | 1          |
| chunk_data     | binary        | chunk_size |

`chunk_size` is the length in bytes of `chunk_data`. Fragments are reassembled by `transaction_id` and ordered by `chunk_index`.

**Backward compatibility:** The old format without `datetime` is still accepted; `datetime` will be `nil`.

---

### Type 8 — ChunkedMessageAck

Transport-level ACK/NACK for a chunked transfer. It is distinct from ConfigAck: receiving every byte
does not prove that the application accepted the reassembled message.

| Field | Type | Bytes |
| --- | --- | --- |
| transaction_id | uint32 | 4 |
| status | uint8 | 1 |
| missing_chunks_size | uint8 | 1 |
| missing_chunks | binary | missing_chunks_size |
| datetime | uint32 (Unix) | 4 |

| Status | Code | Meaning |
| --- | --- | --- |
| `ok` | 0 | All chunks arrived and reassembled; `missing_chunks` is empty |
| `incomplete` | 1 | Retransmit the listed chunk indexes |
| `missing_header` | 2 | Retransmit the ChunkedMessageHeader; `missing_chunks` is empty |

Missing indexes are sorted, deduplicated, encoded as the first index followed by the gaps between
neighbors, and each value is a little-endian base-128 varint: the high bit marks continuation and the
low seven bits carry the next least-significant group. The encoded list must fit in the current frame
limit. Chunk indexes are zero-based.

---

### Type 9 — ConfigData

Bidirectional configuration envelope. The fixed header is 15 bytes, followed by `data_size` bytes.
All integers are big-endian.

| Field | Type | Bytes | Notes |
| --- | --- | --- | --- |
| kind | uint8 | 1 | See kind table |
| hop | uint8 | 1 | Origin for reports, destination for requests; 0 = board |
| request_id | uint32 | 4 | Echoed by ConfigAck |
| format | uint8 | 1 | `0` = JSON, `1` = MessagePack |
| compression | uint8 | 1 | `0` = none, `1` = Brotli, `2` = gzip, `3` = Heatshrink |
| datetime | uint32 (Unix) | 4 | Transmission time |
| data_size | uint24 | 3 | Compressed payload length |
| data | binary | data_size | Serialized, then compressed payload |

| Kind | Code | Direction | Payload |
| --- | --- | --- | --- |
| `schema` | 0 | device → server | JSON Schema map |
| `full_report` | 1 | device → server | Full configuration map |
| `partial_report` | 2 | device → server | Partial configuration map |
| `request_schema` | 3 | server → device | `nil` |
| `request_full_config` | 4 | server → device | `nil` |
| `request_partial_config` | 5 | server → device | List of JSON Pointers |
| `set_config` | 6 | server → device | Versioned JSON Patch envelope |

Heatshrink uses a raw stream with `window_sz2=8` and `lookahead_sz2=4`. See
[CONTRACT.md](contract.html) for the exact schema/report/patch shapes and status behavior. Use the
Hello `:config_json` and `:config_msgpack` capabilities to select a format, and the compression
capabilities to select a codec. A legacy peer advertising neither format bit is JSON-only; JSON with
no compression is the interoperable baseline.

---

### Type 10 — ConfigAck

Application-level result for ConfigData. The body is nine bytes:

| Field | Type | Bytes |
| --- | --- | --- |
| request_id | uint32 | 4 |
| status | uint8 | 1 |
| datetime | uint32 (Unix) | 4 |

`request_id` echoes the ConfigData being acknowledged. Status codes are `0` = `ok`, `1` =
`invalid_patch`, `2` = `conflict`, `3` = `decode_error`, and `4` = `unknown`.

---

### Type 11 — Document

A file of any format. The content type is a [MIME type](https://developer.mozilla.org/en-US/docs/Web/HTTP/Guides/MIME_types) (for example `text/plain` or `application/pdf`), not a fixed enum. Body: binary fields in this order.

| Field         | Type          | Bytes         | Notes                                                                                     |
| ------------- | ------------- | ------------- | ----------------------------------------------------------------------------------------- |
| id            | binary        | 16 (UUIDv4)   |                                                                                           |
| mime_size     | uint8         | 1             | Length of `mime`, 1–255                                                                   |
| mime          | string        | mime_size     | MIME type of `data`, UTF-8                                                                |
| hop           | uint8         | 1             | Address of the device that created the document on the board's internal bus; 0 = the board itself |
| datetime      | uint32 (Unix) | 4             | Creation date                                                                             |
| data_size     | uint32        | 4             |                                                                                           |
| data          | binary        | data_size     | File content                                                                              |
| metadata_size | uint16        | 2             | Length of `metadata`; `0` when the map is empty                                          |
| metadata      | binary        | metadata_size | MessagePack map with free key/value data (strings, numbers, booleans, nil, lists, maps)   |

`pack/1` returns `%PPNet.PackError{reason: :invalid_mime}` for an empty, non-UTF-8 or longer than 255 bytes `mime`, `reason: :invalid_hop` for an invalid `hop`, and `reason: :invalid_metadata` when `metadata` is not a map, cannot be serialized to MessagePack, or exceeds 65 535 bytes once serialized. Atom keys and values in `metadata` are sent as strings.

**Forward compatibility:** `parse/1` ignores bytes after `metadata`, so new fields can be appended to the end of the body.

A document larger than the frame limit is sent as chunked messages (types 6 and 7).

---

### Type 12 — OTARequest (HTTP and MQTT)

Type 12 has two alternative request layouts. Both start with `id(16) | hop(1) | datetime(4) |
sumtype(1)` and both use OTAProgress/OTAFinish with the same `id`. Select the layout from the peer's
Hello capabilities: `:http_ota` (`0x10`) for a device that downloads a URL, or `:mqtt_ota` (`0x08`)
for a device that receives a server-sent stream. Do not send OTA to a peer advertising neither.

#### HTTP OTA — `PPNet.Message.OTARequest`

The device downloads firmware from `url` and checks it against `sum`.

| Field | Type | Bytes | Notes |
| --- | --- | --- | --- |
| id | binary | 16 (UUIDv4) | Identifies the OTA operation |
| hop | uint8 | 1 | Destination on the internal bus; 0 = board |
| datetime | uint32 (Unix) | 4 | Request date |
| sumtype | uint8 | 1 | `0` = `md5`, `1` = `sha256`, `2` = `sha512` |
| sum | binary | 16/32/64 | Raw checksum bytes; size selected by `sumtype` |
| url_size | uint16 | 2 | Length of `url`, 1–65 535 |
| url | string | url_size | Firmware download address, UTF-8 |

`pack/1` returns `%PPNet.PackError{reason: :invalid_sumtype}` for an unknown algorithm,
`:invalid_sum` for a checksum of the wrong size, `:invalid_url` for an invalid URL, and
`:invalid_hop` for an invalid hop. `parse/1` ignores bytes after `url` for forward compatibility. A
long URL, such as a presigned S3 URL, is sent through chunk types 6 and 7.

#### MQTT OTA — `PPNet.Message.MQTTOTARequest`

The server sends the firmware stream separately. This request describes the final image and its
wire representation:

| Field | Type | Bytes | Notes |
| --- | --- | --- | --- |
| id | binary | 16 (UUIDv4) | Identifies the OTA operation |
| hop | uint8 | 1 | Destination on the internal bus; 0 = board |
| datetime | uint32 (Unix) | 4 | Request date |
| sumtype | uint8 | 1 | `3` = `crc32`, `4` = `sha256`, `0xFF` = `cancel` |
| codec | uint8 | 1 | `0` = `raw`, `1` = `heatshrink` |
| version | uint32 | 4 | Target firmware version, in Hello's packed numeric form |
| image_size | uint32 | 4 | Final signed image size, positive |
| wire_size | uint32 | 4 | Server-sent stream size, positive |
| sum | binary | 4/32 | CRC-32/IEEE (uint32 big-endian) or raw SHA-256 over the final image |

For `:raw`, `wire_size` must equal `image_size`; `:heatshrink` permits different sizes and uses the
raw 8/4 stream parameters. Normal bodies are 39 bytes for CRC-32 and 67 for SHA-256. Bytes after
`sum` are ignored on parse for forward compatibility.

A cancel request is exactly the 22-byte prefix through `sumtype=0xFF`, with no codec, sizes, or sum.
Its struct has `sumtype: :cancel` and `nil` for those variant-only fields.

`pack/1` reports `:invalid_sumtype`, `:invalid_sum`, `:invalid_codec`, `:invalid_version`,
`:invalid_size`, or `:invalid_hop` for the corresponding validation failure. The normal parse path
rejects unknown codecs/algorithms, zero sizes, raw size mismatches, and truncated sums with
`:unknown_format`.

MQTT `sumtype` codes `3/4` are deliberately disjoint from HTTP codes `0/1/2`; they are the layout
discriminator. `OTARequest.parse/1` tries HTTP first and then MQTT, so even extended MQTT descriptors
cannot be accepted as HTTP. `PPNet.parse/1` and chunk reassembly use that dual parser; callers that
already know the MQTT variant may call `MQTTOTARequest.parse/1` directly. Peers using the earlier
MQTT `1/2` proposal must update to `3/4`.

#### MQTT stream envelopes

These payloads travel on the OTA transport topics, not inside additional PPNet frames. Offsets refer
to the **wire** stream before Heatshrink decoding.

A server `ota` slice is:

| Field | Type | Notes |
| --- | --- | --- |
| offset | uint32 | Wire-stream offset; strictly increasing |
| len | uint16 | Data length, 1–4096 |
| crc | uint32 | CRC-32/IEEE over `data` |
| data | binary | `len` bytes |

A device `otaack` is `id(16) | next_offset(uint32) | status(uint8)`. `next_offset` is the first wire
offset not accepted durably; status `0` is OK (including duplicates) and `1` requests retransmission
from that offset. Raw streams resume at `next_offset`. Heatshrink streams cannot resume mid-decode:
the device acknowledges offset 0 and the server restarts the complete stream.

---

### Type 13 — OTAProgress

Sent by the GPS to the server to report how far a firmware update (OTA) has gone. Body: binary fields in this order, 22 bytes in total.

| Field    | Type          | Bytes       | Notes                                                                                   |
| -------- | ------------- | ----------- | --------------------------------------------------------------------------------------- |
| id       | binary        | 16 (UUIDv4) | `id` of the matching `OTARequest`                                                       |
| hop      | uint8         | 1           | Address of the device that reports the progress on the board's internal bus; 0 = the board itself |
| progress | uint8         | 1           | Percentage done, 0–100                                                                  |
| datetime | uint32 (Unix) | 4           | Report date                                                                             |

`pack/1` returns `%PPNet.PackError{reason: :invalid_progress}` when `progress` is not an integer from 0 to 100, and `reason: :invalid_hop` for an invalid `hop`. `parse/1` returns `%PPNet.ParseError{reason: :unknown_format}` for a `progress` above 100.

**Forward compatibility:** `parse/1` ignores bytes after `datetime`, so new fields can be appended to the end of the body.

An OTAProgress always fits in a single frame and is never chunked.

---

### Type 14 — OTAFinish

Sent by the GPS to the server when a firmware update (OTA) ends, with its result. Body: binary fields in this order.

| Field              | Type          | Bytes              | Notes                                                                                 |
| ------------------ | ------------- | ------------------ | ------------------------------------------------------------------------------------- |
| id                 | binary        | 16 (UUIDv4)        | `id` of the matching `OTARequest`                                                     |
| hop                | uint8         | 1                  | Address of the device that reports the result on the board's internal bus; 0 = the board itself |
| success            | uint8         | 1                  | `1` = successful terminal stage, `0` = failed or reverted                       |
| datetime           | uint32 (Unix) | 4                  | End date of the update                                                                |
| error_message_size | uint8         | 1                  | Length of `error_message`; `0` when there is no message                               |
| error_message      | string        | error_message_size | Optional status or failure detail, UTF-8                                             |

An OTAFinish always fits in a single frame and is never chunked. The fixed fields take 23 bytes, so `error_message` may use what the frame has left: `limit - 11 (frame overhead) - 23`, which is **220 bytes** with the default limit of 254. `PPNet.encode_message(message, limit: n)` lowers the maximum to match a smaller frame.

A `nil` or empty `error_message` is sent as `error_message_size` 0 and parsed back as `nil`. Despite
the historical field name, it can also carry successful status detail. Well-known values are `busy`,
`size`, `digest`, `codec`, `battery`, and `canceled` for refusals/failures, `rebooting` after an MQTT
image is verified and staged, and `reverted` after a failed swap returns to the old image.

For MQTT OTA, `success=true` with `"rebooting"` does **not** prove the new firmware was applied.
Deployment requires a later Hello reporting the requested target `version`; a Hello still reporting
the old version after a revert indicates a failed update. For HTTP OTA, `success=true` means the
device reports the update applied.

`pack/1` and `pack/2` return `%PPNet.PackError{reason: :invalid_error_message}` when `error_message` is not `nil` or a UTF-8 string, or does not fit in the frame, `reason: :invalid_success` when `success` is not a boolean, and `reason: :invalid_hop` for an invalid `hop`. `parse/1` returns `%PPNet.ParseError{reason: :unknown_format}` for a `success` byte other than 0 or 1.

**Forward compatibility:** `parse/1` ignores bytes after `error_message`, so new fields can be appended to the end of the body.

---

## Versioned interoperability and conformance

The eio C implementation originally pinned its byte-for-byte vectors to pp_net 0.3.0. This repository
now keeps a current-protocol compatibility suite in `test/eio_compatibility_test.exs` while
retaining the existing backward-compatibility tests for older bodies. The MQTT suite covers exact raw
CRC-32 and Heatshrink/SHA-256 descriptors, extended-body collision regressions, cancel, dual type-12
parsing and chunk reassembly. The eio suite also covers the `0x0C` Heatshrink + MQTT-OTA Hello
bitfield and nested non-UTF-8 BLE Event payloads. MQTT peers must implement the disjoint `3/4`
sumtype codes.

When changing a wire format, add a vector for the new version and keep the old-version vector unless
support is intentionally removed. Compare `ppnet_version` as a semantic version, never as a
lexicographic string; lexicographic ordering misorders releases such as `0.10.0` and `0.3.0`.
Capabilities, not the version string alone, determine which OTA and ConfigData variants a peer can
receive.

---

## Usage

- **Encode** a message: `PPNet.encode_message(message)` returns `{:ok, binary}`, or `{:ok, [header_binary | chunk_binaries]}` when the message is chunked (e.g. large image). A message that cannot be packed returns `{:error, %PPNet.PackError{}}`. You can pass `limit: n` to force chunking when the encoded size would exceed `n` bytes (default 254).

- **Encode as a stream**: `PPNet.encode_message_stream(message)` returns `{:ok, frames}` with the same frames as a lazy `Enumerable`, so large chunked messages can be sent frame-by-frame (e.g. into a chunked HTTP body) with O(chunk size) peak memory instead of materializing the full frame list. Useful on memory-constrained targets.

- **Parse** a stream: `PPNet.parse(binary)` returns `%{messages: [...], errors: [...]}`. Each element of `messages` is either a decoded message struct (Hello, Ping, etc.) or a `ChunkedMessageHeader` / `ChunkedMessageBody`. Join all frames (e.g. from a stream) and call `parse` on the concatenated binary.

- **Reassemble** chunked payloads: when you have `[%ChunkedMessageHeader{} | chunks]` from `parse`, call `PPNet.chunked_to_message([header | chunks])` to get `{:ok, message}` (or `{:error, reason}`). The result is the original message type (e.g. `%Image{}`, `%Ping{}`).

Example (chunked image):

```elixir
image = %PPNet.Message.Image{data: raw_binary, format: :webp, datetime: DateTime.utc_now()}
{:ok, [header_bin | chunk_bins]} = PPNet.encode_message(image, limit: 200)
payload = [header_bin | chunk_bins] |> Enum.join()
%{messages: [header | body_messages], errors: []} = PPNet.parse(payload)
{:ok, ^image} = PPNet.chunked_to_message([header | body_messages])
```
