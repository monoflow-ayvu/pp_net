defmodule PPNet.Message.MQTTOTARequest do
  @moduledoc """
  Server-sent firmware update request carried by message type 12.

  This is the MQTT/streamed counterpart of `PPNet.Message.OTARequest`, whose URL tells the device
  to download firmware itself. The server sends the wire stream separately; this message describes
  the final image, its digest, and the stream codec.

  ## Wire format

  | Field      | Type          | Bytes       |
  | ---------- | ------------- | ----------- |
  | id         | binary        | 16 (UUID)   |
  | hop        | uint8         | 1           |
  | datetime   | uint32 (Unix) | 4           |
  | sumtype    | uint8         | 1           |
  | codec      | uint8         | 1           |
  | version    | uint32        | 4           |
  | image_size | uint32        | 4           |
  | wire_size  | uint32        | 4           |
  | sum        | binary        | 4 or 32     |

  `sumtype` is `3` for `:crc32` (four-byte big-endian CRC-32/IEEE) and `4` for `:sha256` (32 raw
  bytes). These codes are deliberately disjoint from HTTP OTA's `0/1/2`, making the two type-12
  layouts unambiguous even with trailing fields. `codec` is `0` for `:raw` and `1` for
  `:heatshrink`. `image_size` is the final firmware
  size; `wire_size` is the server-sent stream size. They must match for `:raw`, and both must be
  positive. `version` uses the same integer firmware version as Hello.

  A cancel request contains only the 22-byte prefix through `sumtype`, with code `0xFF`. All other
  fields after `datetime` are `nil` in the Elixir struct. Bytes after `sum` are ignored on parse so
  newer fields can be appended.
  """
  @behaviour PPNet.Message

  use TypedStruct

  import PPNet.Guards, only: [is_hop: 1]

  alias PPNet.PackError
  alias PPNet.ParseError

  @type_code 12
  @sumtype_codes %{crc32: 3, sha256: 4, cancel: 0xFF}
  @sumtype_codes_reverse Map.new(@sumtype_codes, fn {key, value} -> {value, key} end)
  @sum_sizes %{crc32: 4, sha256: 32}
  @codec_codes %{raw: 0, heatshrink: 1}
  @codec_codes_reverse Map.new(@codec_codes, fn {key, value} -> {value, key} end)
  @max_uint32 0xFFFF_FFFF
  @derive Jason.Encoder

  @type uuidv4 :: String.t()
  @type sumtype :: :crc32 | :sha256 | :cancel
  @type codec :: :raw | :heatshrink

  typedstruct do
    @typedoc """
    A streamed OTA request.

    `sum`, `codec`, `version`, `image_size`, and `wire_size` are `nil` only for `sumtype: :cancel`.
    `sum` contains four raw bytes for `:crc32` or 32 for `:sha256`, not a hexadecimal string.
    """
    field(:id, uuidv4(), enforce: true)
    field(:sumtype, sumtype(), enforce: true)
    field(:sum, binary() | nil, default: nil)
    field(:codec, codec() | nil, default: nil)
    field(:version, non_neg_integer() | nil, default: nil)
    field(:image_size, pos_integer() | nil, default: nil)
    field(:wire_size, pos_integer() | nil, default: nil)
    field(:datetime, DateTime.t(), enforce: true)
    field(:hop, 0..255, default: 0)
  end

  @impl true
  def type_code, do: @type_code

  @impl true
  def datetime(%__MODULE__{datetime: datetime}), do: datetime

  @impl true
  def pack(message)

  def pack(%__MODULE__{hop: hop}) when not is_hop(hop), do: PackError.invalid_hop()

  def pack(%__MODULE__{sumtype: :cancel} = message) do
    pack_cancel(message)
  rescue
    error ->
      {:error, %PackError{message: "Invalid struct provided to pack/1", reason: {error, __STACKTRACE__}}}
  end

  def pack(%__MODULE__{} = message) do
    with :ok <- validate_sumtype(message.sumtype),
         :ok <- validate_sum(message.sumtype, message.sum),
         :ok <- validate_codec(message.codec),
         :ok <- validate_version(message.version),
         :ok <- validate_sizes(message.codec, message.image_size, message.wire_size) do
      pack_request(message)
    end
  rescue
    error ->
      {:error, %PackError{message: "Invalid struct provided to pack/1", reason: {error, __STACKTRACE__}}}
  end

  def pack(_message) do
    {:error, %PackError{message: "Invalid struct provided to pack/1", reason: :invalid_struct}}
  end

  defp pack_cancel(%__MODULE__{
         id: id,
         hop: hop,
         datetime: %DateTime{} = datetime,
         sum: nil,
         codec: nil,
         version: nil,
         image_size: nil,
         wire_size: nil
       })
       when is_binary(id) do
    {:ok,
     <<
       UUID.string_to_binary!(id)::binary-size(16)-unit(8),
       hop::unsigned-integer-size(1)-unit(8),
       DateTime.to_unix(datetime)::unsigned-integer-size(4)-unit(8),
       @sumtype_codes[:cancel]::unsigned-integer-size(1)-unit(8)
     >>}
  end

  defp pack_cancel(_message) do
    {:error, %PackError{message: "Invalid cancel request provided to pack/1", reason: :invalid_struct}}
  end

  defp validate_sumtype(sumtype) when sumtype in [:crc32, :sha256], do: :ok

  defp validate_sumtype(_sumtype) do
    {:error, %PackError{message: "sumtype must be :crc32, :sha256 or :cancel", reason: :invalid_sumtype}}
  end

  defp validate_sum(sumtype, sum) when is_binary(sum) and byte_size(sum) == :erlang.map_get(sumtype, @sum_sizes),
    do: :ok

  defp validate_sum(_sumtype, _sum) do
    {:error, %PackError{message: "sum must be 4 bytes for :crc32 or 32 bytes for :sha256", reason: :invalid_sum}}
  end

  defp validate_codec(codec) when is_map_key(@codec_codes, codec), do: :ok

  defp validate_codec(_codec) do
    {:error, %PackError{message: "codec must be :raw or :heatshrink", reason: :invalid_codec}}
  end

  defp validate_version(version) when is_integer(version) and version >= 0 and version <= @max_uint32, do: :ok

  defp validate_version(_version) do
    {:error, %PackError{message: "version must be an unsigned 32-bit integer", reason: :invalid_version}}
  end

  defp validate_sizes(codec, image_size, wire_size)
       when is_integer(image_size) and image_size > 0 and image_size <= @max_uint32 and is_integer(wire_size) and
              wire_size > 0 and wire_size <= @max_uint32 do
    if codec != :raw or image_size == wire_size do
      :ok
    else
      invalid_sizes()
    end
  end

  defp validate_sizes(_codec, _image_size, _wire_size), do: invalid_sizes()

  defp invalid_sizes do
    {:error,
     %PackError{
       message: "image_size and wire_size must be positive uint32 values and match for :raw",
       reason: :invalid_size
     }}
  end

  defp pack_request(%__MODULE__{
         id: id,
         hop: hop,
         datetime: %DateTime{} = datetime,
         sumtype: sumtype,
         codec: codec,
         version: version,
         image_size: image_size,
         wire_size: wire_size,
         sum: sum
       })
       when is_binary(id) do
    {:ok,
     <<
       UUID.string_to_binary!(id)::binary-size(16)-unit(8),
       hop::unsigned-integer-size(1)-unit(8),
       DateTime.to_unix(datetime)::unsigned-integer-size(4)-unit(8),
       @sumtype_codes[sumtype]::unsigned-integer-size(1)-unit(8),
       @codec_codes[codec]::unsigned-integer-size(1)-unit(8),
       version::unsigned-integer-size(4)-unit(8),
       image_size::unsigned-integer-size(4)-unit(8),
       wire_size::unsigned-integer-size(4)-unit(8),
       sum::binary
     >>}
  end

  @impl true
  def parse(payload)

  def parse(
        <<id::binary-size(16)-unit(8), hop::unsigned-integer-size(1)-unit(8),
          datetime::unsigned-integer-size(4)-unit(8), 0xFF::unsigned-integer-size(1)-unit(8)>>
      ) do
    {:ok,
     %__MODULE__{
       id: UUID.binary_to_string!(id),
       hop: hop,
       datetime: DateTime.from_unix!(datetime),
       sumtype: :cancel
     }}
  end

  def parse(
        <<id::binary-size(16)-unit(8), hop::unsigned-integer-size(1)-unit(8),
          datetime::unsigned-integer-size(4)-unit(8), sumtype_code::unsigned-integer-size(1)-unit(8),
          codec_code::unsigned-integer-size(1)-unit(8), version::unsigned-integer-size(4)-unit(8),
          image_size::unsigned-integer-size(4)-unit(8), wire_size::unsigned-integer-size(4)-unit(8), rest::binary>> =
          payload
      )
      when sumtype_code in [3, 4] and codec_code in [0, 1] do
    sumtype = @sumtype_codes_reverse[sumtype_code]
    sum_size = @sum_sizes[sumtype]
    codec = @codec_codes_reverse[codec_code]

    with :ok <- validate_sizes(codec, image_size, wire_size),
         <<sum::binary-size(sum_size)-unit(8), _future_fields::binary>> <- rest do
      {:ok,
       %__MODULE__{
         id: UUID.binary_to_string!(id),
         hop: hop,
         datetime: DateTime.from_unix!(datetime),
         sumtype: sumtype,
         codec: codec,
         version: version,
         image_size: image_size,
         wire_size: wire_size,
         sum: sum
       }}
    else
      _ -> unknown_format(payload)
    end
  end

  def parse(data), do: unknown_format(data)

  defp unknown_format(data) do
    {:error,
     %ParseError{
       message: "The message body does not match the expected MQTT OTA request format",
       reason: :unknown_format,
       data: %{payload: data}
     }}
  end
end
