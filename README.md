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
    {:pp_net, "~> 0.7.0"}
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
| kind     | integer         | 1 = detection, 2 = ble_scan, 3 = hop_network_structure, 4 = microflow_payload                            |
| data     | map             | Example payload: `{"image_id" => <16-byte UUID binary>, "d" => [...]}`                                       |
| datetime | integer         | Unix timestamp (seconds)                                                                                      |
| hop      | integer (0–255) | Address of the device that generated the event on the board's internal bus; `0` is the board itself          |

**Event kinds:** This table is the source of truth for `kind` codes. A new kind only exists once it has been added here (and to `@event_kind_to_code` in `lib/pp_net/message/event.ex`).

| Code | Name (Elixir atom)       | Description          | `data`                                                  |
| ---- | ------------------------ | -------------------- | ------------------------------------------------------- |
| 1    | `detection`              | Object detection     | `{"image_id" => <16-byte UUID binary>, "d" => [...]}`   |
| 2    | `ble_scan`               | BLE Scan             | Versioned scan map, below                               |
| 3    | `hop_network_structure`  | HOPNetworkStructure  | Versioned network-snapshot map, below                   |
| 4    | `microflow_payload`    | MicroflowPayload   | Versioned MicroflowPayload map, below                   |

**JSON encoding:** Event `data` map keys may be strings, atoms, or integers. JSON stringifies atom
and integer keys. Event JSON encoding rejects distinct keys that collide after stringification—for
example, `1000` and `"1000"`—including collisions in nested maps, rather than emitting duplicate JSON
object keys. This check does not change MessagePack encoding.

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

#### MicroflowPayload

For `:microflow_payload`, `data` is a self-contained, versioned map covering operator sessions,
form submissions and answers, and BLE advertisement windows with raw and decoded beacon data. It is
distinct from detection, raw-scan, and network-snapshot Events and does not replace them.

##### Conventions

The key words **MUST**, **MUST NOT**, **REQUIRED**, **SHALL**, **SHOULD**, **SHOULD NOT**,
**RECOMMENDED**, **MAY**, and **OPTIONAL** are interpreted as described in RFC 2119 and RFC 8174.

Presence column:

- **R**: REQUIRED; the key MUST be present.
- **O**: OPTIONAL; omission produces the documented default or absence.
- **C**: conditionally REQUIRED as stated in the field description.

Type column:

- `uintN` / `sintN`: unsigned / signed integer with the stated logical width. MessagePack uses the
  smallest suitable integer representation on the wire.
- `float64`: IEEE 754 binary64. Values MUST be finite.
- `str`: valid UTF-8 text.
- `bin`: binary data.
- `bool`: MessagePack boolean.
- `array[T]`: ordered MessagePack array of `T`.
- `map`: MessagePack map following the referenced structure.

All numeric field identifiers in the tables are decimal MessagePack integer map keys. Field
identifiers are scoped to their containing message. The string keys `"v"`, `"m"`, `"c"`, `"a"`,
and `"q"` are reserved as described below.

A semantic decoder MUST reject duplicate keys in the same map and MUST NOT depend on map iteration
order. Generic `Event.pack/1` and `Event.parse/1` remain map-opaque: the validation requirements
below apply when a receiver interprets MicroflowPayload, not as new nested-data validation in the
PPNet codec.

##### Event envelope

A MicroflowPayload message is the body of a PPNet type-4 Event:

```text
[
  4,                       // Event kind
  { ... },                 // MicroflowPayload data map
  datetime,                // standard PPNet Event datetime
  hop                      // standard PPNet Event hop
]
```

| Array index | Field | Type | Presence | Metadata |
| ---: | --- | --- | :---: | --- |
| 0 | `kind` | `uint8` | R | Constant `4`. |
| 1 | `data` | `map` | R | Common metadata and one variant payload, defined below. |
| 2 | `datetime` | `uint32` | R | Standard PPNet Event timestamp semantics: Unix time in seconds when a valid clock is available; otherwise the PPNet sentinel/fallback rules apply. |
| 3 | `hop` | `uint8` | R | Standard PPNet hop semantics. An originating node uses `0`. |

The Event body MUST contain exactly these four array entries for MicroflowPayload schema version
1. Generic Event backward compatibility for shorter arrays remains unchanged for other kinds and for
retaining raw Events.

###### Common data-map fields

| Key | Field | Type | Presence | Metadata |
| --- | --- | --- | :---: | --- |
| `"v"` | `schema_version` | `uint` | R | Constant `1` for this specification. This versions the MicroflowPayload schema, not the payload configuration. |
| `"m"` | `message_type` | `uint` | R | One of `1..6`, as defined below. |
| `"c"` | `configuration_version` | `float64` | R | Version of the configuration associated with the event. It is metadata only and MUST NOT be used as the schema version. |

The remaining keys are determined by `message_type`.

##### Message types

| `m` | Name | Purpose |
| ---: | --- | --- |
| `1` | `Login` | Starts or resumes an operator session. |
| `2` | `Logout` | Ends an operator session and reports its duration. |
| `3` | `Submit` | Reports submission metadata and either aggregated answers or the count used to correlate standalone answers. |
| `4` | `SubmitAnswer` | Reports one dynamic answer correlated to a submission. |
| `5` | `SubmitDataStatic` | Reports packed static answers correlated to a submission and form revision. |
| `6` | `BleScan` | Reports one page of a BLE observation window. |

A complete submission MAY be represented by one `Submit` (`m = 3`) or by a `Submit` header plus
standalone `SubmitAnswer` (`m = 4`) and `SubmitDataStatic` (`m = 5`) messages. Receivers supporting
the standalone representation MUST correlate it using `submit_id` and MUST NOT require a particular
arrival order.

###### `Login` (`m = 1`)

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1000` | `login_id` | `sint32` | R | — | Identifier of the operator or credential associated with the session. |
| `1100` | `is_return` | `bool` | O | `false` | `true` when this login resumes a previous operator context rather than starting an unrelated session. |

The legacy restoration flag `is_restored` is not part of this schema. Session restoration, if any, is
represented only by `is_return`.

###### `Logout` (`m = 2`)

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1000` | `login_id` | `sint32` | R | — | Identifier of the operator leaving the session. |
| `1100` | `session_duration` | `sint32` | O | `0` | Total operator-session duration in seconds. |
| `1200` | `type` | `AuthMethod` | O | `AUTH_METHOD_UNSPECIFIED (0)` | Reason or mechanism that ended the session. |
| `1300` | `uptime` | `sint32` | O | `0` | Originating node uptime in seconds when the logout occurred. |

###### `Submit` (`m = 3`)

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1100` | `type` | `SubmitType` | R | — | Context in which the form was submitted. |
| `1150` | `login_id` | `sint32` | R | — | Operator associated with the submission. |
| `1201` | `form_id` | `bin` | R | Exactly 16 bytes | Binary identifier of the form definition. |
| `1202` | `form_ver` | `uint32` | R | — | Revision of the form definition used to interpret indices. `0` means no revision was supplied. |
| `1210` | `submit_id` | `uint64` | R | — | Identifier correlating all parts of one logical submission. It MUST remain stable when that submission is retransmitted. |
| `1220` | `answers_count` | `sint32` | C | Required in header-only form; greater than `0` | Total number of answers in the logical submission. MAY be omitted from an aggregated submit because it is derivable. |
| `1250` | `took_ms` | `uint32` | O | `0` | Sum of time spent answering the form, in milliseconds. |
| `1260` | `has_error` | `bool` | O | `false` | `true` when at least one selected answer is marked as an error by the applicable form definition. |
| `"a"` | `static_answers` | `bin` | C | Required in aggregated form; even byte length | Packed zero-based `(question_index, answer_index)` pairs, two bytes per answer. Each index is one unsigned byte (`0..255`). |
| `"q"` | `dynamic_answers` | `array[EmbeddedSubmitAnswer]` | C | Required in aggregated form; MAY be empty | Dynamic answers in answer order. Structure defined below. |

A `Submit` has exactly one of two forms:

- **Aggregated:** `"a"` and `"q"` are both present, and at least one answer exists across them.
  `answers_count` MAY be omitted and is then derived as
  `(length(static_answers) / 2) + length(dynamic_answers)`.
- **Header-only:** `answers_count` is present and both `"a"` and `"q"` are absent. Answers are
  supplied by standalone `SubmitAnswer` and/or `SubmitDataStatic` messages with the same `submit_id`.

A `Submit` containing only one of `"a"` or `"q"` is invalid. The schema version in `"v"` replaces the
separate submit-format version. Version 1 uses the 16-byte `form_id`; the legacy textual `old_form_id`
is not part of this schema.

###### `EmbeddedSubmitAnswer`

Each element of `dynamic_answers` is a map with these fields:

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `120` | `answer_id` | `sint32` | R | — | Identifier of this specific dynamic answer. |
| `1000` | `took` | `sint32` | O | `0` | Time spent answering this question, in seconds. |
| `1001` | `question` | `str` | R | May be empty | Question text presented to the operator. |
| `1002` | `answer` | `str` | R | May be empty | Answer value as entered or selected. |
| `1003` | `error` | `bool` | O | `false` | `true` when this answer is marked as an error. |

`submit_id` and `login_id` are inherited from the containing `Submit` and MUST NOT be repeated in an
embedded answer.

###### `SubmitAnswer` (`m = 4`)

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `100` | `submit_id` | `uint64` | R | — | Identifier of the containing submission. |
| `110` | `login_id` | `sint32` | R | — | Operator associated with the answer. |
| `120` | `answer_id` | `sint32` | R | — | Identifier of this specific answer. |
| `1000` | `took` | `sint32` | O | `0` | Time spent answering the question, in seconds. |
| `1001` | `question` | `str` | R | May be empty | Question text presented to the operator. |
| `1002` | `answer` | `str` | R | May be empty | Answer value as entered or selected. |
| `1003` | `error` | `bool` | O | `false` | `true` when this answer is marked as an error. |

###### `SubmitDataStatic` (`m = 5`)

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1200` | `form_id` | `bin` | R | Exactly 16 bytes | Identifier of the form definition. |
| `1201` | `form_ver` | `uint32` | R | — | Form revision used to resolve indices. `0` means no revision was supplied. |
| `1210` | `submit_id` | `uint64` | R | — | Identifier of the containing submission. |
| `1230` | `static_answers` | `bin` | R | Even byte length; MAY be empty | Packed zero-based `(question_index, answer_index)` pairs, two bytes per answer. Each index is `0..255`. |

Static answer values and their error flags are resolved against the identified form definition and
revision. They are not duplicated in this message.

###### `BleScan` (`m = 6`)

A scan window can span multiple `BleScan` messages. Every page repeats `seq`, `total`, and `window_ms`.

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1` | `seq` | `uint32` | R | — | Window sequence number since originator startup. All pages of one window share this value. |
| `2` | `total` | `uint32` | R | — | Total number of beacon records across all pages of this window, not the number of pages. |
| `3` | `window_ms` | `uint32` | R | — | Duration covered by the report, in milliseconds. |
| `4` | `beacons` | `array[BleBeacon]` | R | `0..5` entries | Beacon records on this page, strongest first. |

Pages of one window arrive in report order. A complete window contains exactly `total` beacon records
across its pages.

###### `BleBeacon`

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1` | `address` | `bin` | R | Exactly 6 bytes | Bluetooth device address, most-significant byte first (`AA:BB:CC:DD:EE:FF`). |
| `2` | `address_type` | `uint32` | O | `0` | HCI address type: `0` public, `1` random. |
| `3` | `rssi` | `sint32` | O | `0`; valid range `-127..127` | Signal strength of the latest observation in dBm. `127` means unavailable. |
| `4` | `reads` | `uint32` | O | `0` | Number of advertisements of this payload kind observed during the window. |
| `5` | `last_seen_ms` | `uint32` | O | `0` | Milliseconds between the latest observation and the end of the window. |
| `6` | `payload` | `bin` | O | Empty; maximum 31 bytes | Raw advertising-data structures from the latest observation. Present when decoding failed or when the identified format remains opaque/encrypted. |
| `7` | `company_id` | `uint32` | O | Absent | Bluetooth SIG company identifier from manufacturer-specific data. |
| `8` | `decoded` | `BleDecoded` | O | Absent | Decoded manufacturer or service data. Present when the payload format is known. |

Different payload kinds from the same physical advertiser remain separate beacon records.

###### `BleDecoded`

Only present properties are encoded. Except for `kind`, every field is OPTIONAL and has no implicit
value beyond absence.

| Key | Field | Type | Presence | Units / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1` | `kind` | `BlePayloadKind` | R | — | Format used to interpret the decoded fields. `UNSPECIFIED (0)` SHOULD NOT be sent in a decoded record. |
| `2` | `device_id` | `bin` | O | Maximum 20 bytes | Identifier carried by the advertisement; interpretation is given by `device_id_type`. |
| `3` | `device_id_type` | `BleDeviceIdType` | O | `UNSPECIFIED (0)` | Namespace and encoding of `device_id`. |
| `4` | `tx_power` | `sint32` | O | dBm | Advertised transmission power. |
| `5` | `tx_count` | `uint32` | O | transmissions | Transmission counter. |
| `6` | `tx_cycle` | `uint32` | O | cycles | Cyclic transmission counter. |
| `7` | `temperature` | `float64` | O | °C | Temperature. |
| `8` | `relative_humidity` | `float64` | O | % | Relative humidity. |
| `9` | `pressure` | `float64` | O | Pa | Atmospheric pressure. |
| `10` | `illuminance` | `float64` | O | lx | Illuminance. |
| `11` | `battery_voltage` | `float64` | O | V | Battery voltage. |
| `12` | `battery_percentage` | `float64` | O | % | Battery charge percentage. |
| `13` | `acceleration` | `array[float64]` | O | `0..3` values; g | Acceleration in x, y, z order. |
| `14` | `distance` | `float64` | O | m | Distance or ranging result. |
| `15` | `level_percentage` | `float64` | O | % | Generic level percentage. |
| `16` | `voltage` | `float64` | O | V | Generic measured voltage. |
| `17` | `amperage` | `float64` | O | A | Generic measured current. |
| `18` | `energy` | `float64` | O | kWh | Accumulated energy. |
| `19` | `sound_pressure` | `float64` | O | dB | Sound-pressure level. |
| `20` | `differential_pressure` | `float64` | O | Pa | Differential pressure. |
| `21` | `carbon_monoxide_concentration` | `float64` | O | ppm | Carbon-monoxide concentration. |
| `22` | `carbon_dioxide_concentration` | `float64` | O | ppm | Carbon-dioxide concentration. |
| `23` | `nitrogen_dioxide_concentration` | `float64` | O | ppm | Nitrogen-dioxide concentration. |
| `24` | `volatile_organic_compounds_concentration` | `float64` | O | ppm | Volatile-organic-compound concentration. |
| `25` | `ammonia_concentration` | `float64` | O | ppm | Ammonia concentration. |
| `26` | `methane_concentration` | `float64` | O | ppm | Methane concentration. |
| `27` | `nitrogen_oxides_index` | `float64` | O | index | Nitrogen-oxides index; not a concentration. |
| `28` | `pm1` | `float64` | O | µg/m³ | Particulate matter PM1.0. |
| `29` | `pm2p5` | `float64` | O | µg/m³ | Particulate matter PM2.5. |
| `30` | `pm10` | `float64` | O | µg/m³ | Particulate matter PM10. |
| `31` | `is_button_pressed` | `array[bool]` | O | `0..4` entries | One state per button, in button order. |
| `32` | `is_contact_detected` | `bool` | O | — | Contact state. |
| `33` | `is_motion_detected` | `bool` | O | — | Motion state. |
| `34` | `is_tamper_detected` | `bool` | O | — | Tamper state. |
| `35` | `is_liquid_detected` | `bool` | O | — | Liquid state. |
| `36` | `is_occupancy_detected` | `bool` | O | — | Occupancy state. |
| `37` | `is_input_detected` | `bool` | O | — | Generic input state. |
| `38` | `is_marked` | `bool` | O | — | Source-defined marked state. |
| `39` | `is_battery_low` | `bool` | O | — | Low-battery state. |
| `40` | `is_motion_detected_cycle` | `uint32` | O | events | Cyclic count of motion events. |
| `41` | `is_contact_detected_cycle` | `uint32` | O | events | Cyclic count of contact events. |
| `42` | `is_tamper_detected_cycle` | `uint32` | O | events | Cyclic count of tamper events. |
| `43` | `is_occupancy_detected_cycle` | `uint32` | O | events | Cyclic count of occupancy events. |
| `44` | `is_input_detected_cycle` | `uint32` | O | events | Cyclic count of input events. |
| `45` | `is_button_pressed_cycle` | `uint32` | O | events | Cyclic count of button events. |
| `46` | `distance_cycle` | `uint32` | O | events | Cyclic count associated with distance measurements. |
| `47` | `passage_counts_cycle` | `uint32` | O | events | Cyclic count associated with passage measurements. |
| `48` | `number_of_occupants_cycle` | `uint32` | O | events | Cyclic count associated with occupancy estimates. |
| `49` | `passage_counts` | `array[uint32]` | O | `0..2` entries | Entry and exit counts, in that order when both are present. |
| `50` | `number_of_occupants` | `uint32` | O | occupants | Current estimated number of occupants. |
| `51` | `sensor_channel` | `uint32` | O | zero-based index | Input channel for multi-channel temperature, voltage, current, or pressure measurements. |
| `52` | `network_id` | `uint32` | O | — | Source network identifier. |
| `53` | `flags` | `uint32` | O | bit field | Source-format flags; interpretation follows `kind`. |
| `54` | `record_number` | `uint32` | O | — | Source record sequence number. |
| `55` | `timestamp` | `uint32` | O | seconds | Source timestamp. For Laird sensor formats it is Unix time; for DirAct formats it is source elapsed seconds; otherwise interpretation follows `kind`. |
| `56` | `profile` | `uint32` | O | — | Source profile identifier. |
| `57` | `uptime` | `uint32` | O | seconds | Advertiser uptime. |
| `58` | `measurement_period_seconds` | `uint32` | O | seconds | Interval between measurements. |
| `59` | `firmware_version` | `str` | O | Maximum 15 bytes | Advertiser firmware version. Omission represents an empty/unavailable value. |
| `60` | `hardware_version` | `str` | O | Maximum 7 bytes | Advertiser hardware version. Omission represents an empty/unavailable value. |
| `61` | `name` | `str` | O | Maximum 8 bytes | Advertiser-provided name. Omission represents an empty/unavailable value. |
| `62` | `checksum` | `bin` | O | Maximum 4 bytes | Authentication trailer of a signed or encrypted payload; interpretation follows `kind`. |
| `63` | `salt` | `uint32` | O | — | Authentication salt or nonce component. |
| `64` | `board_id` | `bin` | O | Exactly 3 bytes | HibouAir board identifier. |
| `65` | `peers` | `array[BleDirActPeer]` | O | `0..3` entries | DirAct proximity or interaction-digest peers. |
| `66` | `page_index` | `uint32` | O | Zero-based | DirAct peer page index; each page starts at `page_index × 3`. |
| `67` | `angular_velocity` | `array[float64]` | O | `0..3` values; °/s | Angular velocity in x, y, z order. |
| `68` | `magnetic_field` | `array[float64]` | O | `0..3` values; gauss | Magnetic field in x, y, z order. |
| `69` | `luminous_flux` | `float64` | O | lm | Luminous flux. |
| `70` | `is_light_detected` | `bool` | O | — | Light-detection state. |

###### `BleDirActPeer`

| Key | Field | Type | Presence | Default / constraints | Metadata |
| ---: | --- | --- | :---: | --- | --- |
| `1` | `device_id` | `bin` | R | Exactly 4 bytes | DirAct peer identifier. |
| `2` | `rssi` | `sint32` | O | Absent | Peer signal strength in dBm for proximity records. |
| `3` | `count` | `uint32` | O | Absent | Number of interactions for digest records. |

##### Enumerations

Unknown numeric enumeration values MUST be preserved by generic decoders for forward compatibility.
A decoder that interprets a value semantically MAY reject an unsupported value without rejecting the
enclosing raw Event.

###### `AuthMethod`

| Value | Name | Meaning |
| ---: | --- | --- |
| `0` | `AUTH_METHOD_UNSPECIFIED` | No logout method supplied. |
| `1` | `AUTH_METHOD_MANUAL` | Operator explicitly ended the session. |
| `2` | `AUTH_METHOD_AUTO` | An automatic rule ended the session. |

###### `SubmitType`

| Value | Name | Meaning |
| ---: | --- | --- |
| `0` | `SUBMIT_TYPE_UNSPECIFIED` | No submission context supplied. |
| `1` | `SUBMIT_TYPE_NORMAL` | Ordinary form opened from a dashboard or equivalent flow. |
| `2` | `SUBMIT_TYPE_CHECKLIST` | Checklist required as part of session startup. |
| `3` | `SUBMIT_TYPE_RETURN` | Checklist associated with returning to a previous context. |

###### `BleDeviceIdType`

| Value | Name | `device_id` interpretation |
| ---: | --- | --- |
| `0` | `BLE_DEVICE_ID_TYPE_UNSPECIFIED` | No namespace supplied. |
| `1` | `BLE_DEVICE_ID_TYPE_VENDOR` | Vendor identifier, as transmitted. |
| `2` | `BLE_DEVICE_ID_TYPE_EUI48` | EUI-48 address, most-significant byte first. |
| `3` | `BLE_DEVICE_ID_TYPE_RANDOM48` | Random 48-bit device address, most-significant byte first. |
| `4` | `BLE_DEVICE_ID_TYPE_IBEACON` | iBeacon UUID (16 bytes), major (2 bytes), minor (2 bytes). |

###### `BlePayloadKind`

| Value | Name | Payload family |
| ---: | --- | --- |
| `0` | `BLE_PAYLOAD_KIND_UNSPECIFIED` | No identified payload format. |
| `1` | `BLE_PAYLOAD_KIND_APPLE_IBEACON` | Apple iBeacon. |
| `2` | `BLE_PAYLOAD_KIND_APPLE_AIRPRINT` | Apple AirPrint. |
| `3` | `BLE_PAYLOAD_KIND_APPLE_HOMEKIT` | Apple HomeKit. |
| `4` | `BLE_PAYLOAD_KIND_APPLE_AIRPODS` | Apple AirPods. |
| `5` | `BLE_PAYLOAD_KIND_APPLE_AIRPLAY` | Apple AirPlay. |
| `6` | `BLE_PAYLOAD_KIND_APPLE_WATCH` | Apple Watch. |
| `7` | `BLE_PAYLOAD_KIND_APPLE_OTHER` | Other Apple payload; raw data remains necessary. |
| `10` | `BLE_PAYLOAD_KIND_MOKO_TOF` | MOKO time-of-flight. |
| `20` | `BLE_PAYLOAD_KIND_LAIRD_SENSOR` | Laird sensor. |
| `21` | `BLE_PAYLOAD_KIND_LAIRD_CONTACT_TRACER` | Laird contact tracer. |
| `30` | `BLE_PAYLOAD_KIND_EFENTO_V5` | Efento v5. |
| `31` | `BLE_PAYLOAD_KIND_EFENTO_V6_ADVERTISING` | Efento v6 advertising frame. |
| `32` | `BLE_PAYLOAD_KIND_EFENTO_V6_SCAN_RESPONSE` | Efento v6 scan-response frame. |
| `40` | `BLE_PAYLOAD_KIND_ENOCEAN_SWITCH` | EnOcean switch. |
| `41` | `BLE_PAYLOAD_KIND_ENOCEAN_SENSOR` | EnOcean sensor. |
| `42` | `BLE_PAYLOAD_KIND_ENOCEAN_STATUS` | EnOcean status. |
| `43` | `BLE_PAYLOAD_KIND_ENOCEAN_OTHER` | Other EnOcean payload; raw data remains necessary. |
| `50` | `BLE_PAYLOAD_KIND_RUUVI_RAWV2` | Ruuvi RAWv2. |
| `51` | `BLE_PAYLOAD_KIND_RUUVI_AIR` | Ruuvi Air. |
| `52` | `BLE_PAYLOAD_KIND_RUUVI_OTHER` | Other Ruuvi payload; raw data remains necessary. |
| `60` | `BLE_PAYLOAD_KIND_WILIOT` | Wiliot opaque payload. |
| `70` | `BLE_PAYLOAD_KIND_DIRACT_PROXIMITY` | DirAct proximity report. |
| `71` | `BLE_PAYLOAD_KIND_DIRACT_DIGEST` | DirAct interaction digest. |
| `80` | `BLE_PAYLOAD_KIND_ESPRUINO` | Espruino JSON text payload. |
| `90` | `BLE_PAYLOAD_KIND_MINEW_MSE01` | Minew MSE01. |
| `91` | `BLE_PAYLOAD_KIND_MINEW_MSE02` | Minew MSE02. |
| `92` | `BLE_PAYLOAD_KIND_MINEW_MSE` | Minew MSE. |
| `93` | `BLE_PAYLOAD_KIND_MINEW_S3_INFO` | Minew S3 device information. |
| `94` | `BLE_PAYLOAD_KIND_MINEW_S3_TEMPERATURE_HUMIDITY` | Minew S3 temperature/humidity. |
| `95` | `BLE_PAYLOAD_KIND_MINEW_S4_INFO` | Minew S4 device information. |
| `96` | `BLE_PAYLOAD_KIND_MINEW_S4_DOOR` | Minew S4 door state. |
| `97` | `BLE_PAYLOAD_KIND_MINEW_V3_INFO` | Minew V3 device information. |
| `98` | `BLE_PAYLOAD_KIND_MINEW_V3_COMBINATION` | Minew V3 combined sensors. |
| `99` | `BLE_PAYLOAD_KIND_MINEW_V3_TEMPERATURE_HUMIDITY` | Minew V3 temperature/humidity. |
| `100` | `BLE_PAYLOAD_KIND_MINEW_V3_RADAR_PASSAGE` | Minew V3 radar passage. |
| `101` | `BLE_PAYLOAD_KIND_MINEW_V3_RADAR_OCCUPANTS` | Minew V3 radar occupancy. |
| `102` | `BLE_PAYLOAD_KIND_MINEW_V3_MTB02` | Minew MTB02. |
| `103` | `BLE_PAYLOAD_KIND_MINEW_V3_TAG` | Minew V3 tag. |
| `104` | `BLE_PAYLOAD_KIND_MINEW_V3_SENSOR` | Minew V3 sensor. |
| `105` | `BLE_PAYLOAD_KIND_MINEW_V3_ENCRYPTED` | Minew V3 encrypted payload; raw data remains necessary. |
| `106` | `BLE_PAYLOAD_KIND_MINEW_V3_TIME_OF_FLIGHT` | Minew V3 time-of-flight. |
| `110` | `BLE_PAYLOAD_KIND_ELA` | ELA Innovation payload. |
| `120` | `BLE_PAYLOAD_KIND_HIBOUAIR` | HibouAir payload. |
| `121` | `BLE_PAYLOAD_KIND_SMART_SENSOR_DEVICES_OTHER` | Other Smart Sensor Devices payload; raw data remains necessary. |
| `130` | `BLE_PAYLOAD_KIND_MOKO_SENSOR` | MOKO sensor payload. |
| `140` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_TEMPERATURE_HUMIDITY` | Minew BeaconPlus temperature/humidity service frame. |
| `141` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_VISIBLE_LIGHT` | Minew BeaconPlus visible-light service frame. |
| `142` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_ACC_AXIS` | Minew BeaconPlus acceleration-axis service frame. |
| `143` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_ILLUMINANCE` | Minew BeaconPlus illuminance service frame. |
| `144` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_DFU` | Minew BeaconPlus DFU service frame. |
| `145` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_INFO` | Minew BeaconPlus device-information service frame. |
| `146` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_PIR` | Minew BeaconPlus PIR service frame. |
| `147` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_TVOC` | Minew BeaconPlus TVOC service frame. |
| `148` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_TEMPERATURE` | Minew BeaconPlus temperature service frame. |
| `149` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_ACC_GYRO` | Minew BeaconPlus acceleration/gyroscope service frame. |
| `150` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_MAGNETIC_FIELD` | Minew BeaconPlus magnetic-field service frame. |
| `151` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_PRESSURE` | Minew BeaconPlus pressure service frame. |
| `152` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_VIBRATION` | Minew BeaconPlus vibration service frame. |
| `153` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_PHOTORESISTANCE` | Minew BeaconPlus photoresistance service frame. |
| `154` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_TAMPER` | Minew BeaconPlus tamper service frame. |
| `155` | `BLE_PAYLOAD_KIND_MINEW_BEACONPLUS_WATER_DETECTION` | Minew BeaconPlus water-detection service frame. |

##### Canonical encoding

For deterministic output and stable test vectors, a canonical encoder:

1. Uses the shortest MessagePack representation for every integer and container length.
2. Uses `bin` for binary fields and `str` for UTF-8 text, never textual hexadecimal or Base64
   substitutions.
3. Emits common data-map keys in `"v"`, `"m"`, `"c"` order, followed by numeric payload fields in
   ascending numeric order, followed by `"a"` and `"q"` where applicable.
4. Orders nested numeric maps by ascending field identifier.
5. Preserves array order.
6. Omits optional fields whose defaults are documented as omitted, except required empty strings,
   arrays, and byte strings. An aggregated `Submit` omits `answers_count`; a header-only `Submit`
   includes it.
7. Emits exactly one complete MessagePack Event array with no trailing values.

Receivers MUST accept any valid MessagePack map order and any legal MessagePack integer width that
represents the same value. Canonical ordering is an encoder/test-vector requirement, not a decoder
requirement. No additional compression or content-encoding layer is defined by schema version 1.

##### Validation rules

Before interpreting a MicroflowPayload Event, a semantic receiver MUST validate:

1. The outer array has four entries, kind is `4`, and `hop` fits `uint8`.
2. `"v"` is supported, `"m"` is in `1..6`, and `"c"` is a finite number.
3. Every known field has the declared type and every required field is present.
4. Every byte-length, text-length, array-length, and integer-range constraint is satisfied.
5. `static_answers` has even length and every aggregated `dynamic_answers` entry has the
   embedded-answer structure.
6. An aggregated `Submit` contains both answer collections and at least one answer; a header-only
   `Submit` contains a positive `answers_count` and neither answer collection. If `answers_count` is
   present in an aggregated `Submit`, it equals the derived count. Embedded answers do not repeat
   inherited `submit_id` or `login_id` keys.
7. A `BleScan` contains at most five beacons and all nested limits are respected.
8. The body contains no trailing MessagePack value.

A validation failure MUST NOT produce a partial semantic event. The raw PPNet Event MAY still be
retained for diagnostics. Negative semantic-validation vectors include:

| Case | Invalid vector |
| --- | --- |
| Duplicate keys | A data map containing the numeric key `1000` twice, even with equal values |
| Missing required field | `{"v":1, "m":1, "c":1.0}` without `login_id` |
| Invalid length | A `Submit` whose `form_id` is 15 bytes, or a `BleBeacon` whose `address` is 5 bytes |
| Odd static-answer data | Aggregated `Submit` with `"a"` containing one byte and `"q":[]` |
| Excessive collection | `BleScan` with six beacon records, or `decoded.acceleration` with four values |
| Trailing value | A complete MessagePack Event array followed by another MessagePack value |
| Unsupported version | `{"v":2, "m":1, "c":1.0, 1000:7}` interpreted by a version-1-only receiver |

##### Fragmentation and delivery

A body up to 243 bytes fits one standard PPNet frame. A larger body uses the standard PPNet
chunk-header/chunk-body mechanism for type 4. Fragmentation is transport-only and does not change any
field or message boundary.

A receiver MUST reassemble the complete Event body before applying the validation rules. `seq` and
`total` paginate BLE observation windows; they are unrelated to PPNet transport chunks.

`submit_id` identifies a logical submission and MUST remain unchanged across retransmission.
Receivers that persist submissions SHOULD use it for idempotent handling. PPNet delivery does not, by
itself, guarantee exactly-once processing of login, logout, or BLE messages.

##### Versioning and extensibility

- Event kind `4`, schema version `1`, message-type values `1..6`, field identifiers, and enumeration
  values already assigned are stable and MUST NOT be reused with different meanings.
- New OPTIONAL fields and new enumeration values MAY be added without changing `"v"`. Existing
  decoders MUST ignore unknown additive map fields while retaining the raw Event when required for
  diagnostics.
- New message types MAY be added with a previously unused `"m"` value.
- Removing or changing a required field, changing a field type or unit, or changing existing semantics
  requires a new `"v"` value.
- Receivers MUST NOT silently reinterpret an unsupported schema version.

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
