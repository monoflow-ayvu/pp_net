defmodule PPNet do
  @moduledoc """
  Message protocol with error correction (Reed-Solomon) and framing (COBS).

  For the full protocol specification, see the [README](readme.html).

  ## Encoding

  `encode_message/2` encodes a message struct into a binary frame ready to be sent and returns
  `{:ok, frame}`. When the message exceeds the frame limit (default 254 bytes), it is
  automatically split into chunks and `{:ok, [header_binary | chunk_binaries]}` is returned.
  A message that cannot be packed (an invalid struct, or a `ConfigData` payload that does not
  validate) returns `{:error, %PPNet.PackError{}}`.

      iex> %PPNet.Message.Hello{
      ...>   unique_id: "TestRunner",
      ...>   board_identifier: "Tester",
      ...>   version: 4660,
      ...>   board_version: 17_185,
      ...>   boot_id: 87_372_886,
      ...>   datetime: ~U[2026-03-26 21:00:55.352750Z]
      ...> } |> PPNet.encode_message()
      {:ok,
       <<51, 1, 151, 170, 84, 101, 115, 116, 82, 117, 110, 110, 101, 114, 166, 84, 101,
         115, 116, 101, 114, 205, 18, 52, 205, 67, 33, 206, 5, 53, 52, 86, 165, 48, 46,
         55, 46, 48, 206, 105, 197, 158, 135, 214, 6, 174, 76, 18, 164, 130, 138, 0>>}

      iex> %PPNet.Message.SingleCounter{
      ...>   kind: "bar",
      ...>   value: 42,
      ...>   pulses: 0,
      ...>   duration_ms: 1500,
      ...>   datetime: ~U[2026-03-27 12:58:06Z]
      ...> } |> PPNet.encode_message()
      {:ok,
       <<8, 2, 150, 163, 98, 97, 114, 42, 9, 205, 5, 220, 206, 105, 198, 126, 222, 9,
         105, 151, 89, 8, 209, 243, 113, 69, 0>>}

      iex> %PPNet.Message.Ping{
      ...>   session_id: "5388724c-457e-4332-a98c-e67b2053662c",
      ...>   temperature: 25.0,
      ...>   uptime_ms: 3_600_000,
      ...>   location: %{lat: 40.7128, lon: -74.0060, accuracy: 10_000},
      ...>   cpu: 0.5,
      ...>   tpu_memory_percent: 50,
      ...>   tpu_ping_ms: 100,
      ...>   wifi: [%{mac: "00:1A:2B:3C:4D:5E", rssi: -42}],
      ...>   datetime: ~U[2026-03-27 16:25:12Z],
      ...>   storage: %{total: 512_000, used: 128_000}
      ...> } |> PPNet.encode_message()
      {:ok,
       <<4, 3, 155, 220, 25, 16, 83, 204, 136, 114, 76, 69, 126, 67, 50, 204, 169, 204,
         140, 204, 230, 123, 32, 83, 102, 44, 203, 64, 57, 1, 1, 1, 1, 1, 2, 206, 29,
         54, 238, 128, 147, 203, 64, 68, 91, 61, 7, 200, 75, 94, 203, 192, 82, 128, 98,
         77, 210, 241, 170, 205, 39, 16, 203, 63, 224, 1, 1, 1, 1, 1, 5, 50, 100, 145,
         167, 9, 26, 43, 60, 77, 94, 214, 146, 206, 3, 7, 208, 2, 206, 3, 1, 244, 15,
         206, 105, 198, 175, 104, 128, 140, 122, 226, 25, 11, 92, 136, 195, 0>>}

      iex> %PPNet.Message.Event{
      ...>   kind: :detection,
      ...>   data: %{"sensor_id" => 1, "value" => 100},
      ...>   datetime: ~U[2026-03-27 18:46:39Z]
      ...> } |> PPNet.encode_message()
      {:ok,
       <<28, 4, 148, 1, 130, 165, 118, 97, 108, 117, 101, 100, 169, 115, 101, 110, 115,
         111, 114, 95, 105, 100, 1, 206, 105, 198, 208, 143, 9, 45, 25, 158, 31, 183, 140, 92, 185, 0>>}

  Event can also be chunked when the data payload is large:

      # {:ok, [header_bin | chunk_bins]} = PPNet.encode_message(%PPNet.Message.Event{
      #   kind: :detection,
      #   data: %{"image_id" => image_id, "d" => detections}
      # })

  Image is usually large enough to be chunked:

      iex> image_data = File.read!("test/support/static/image.webp")
      iex> image = %PPNet.Message.Image{
      ...>   id: "00000000-0000-0000-0000-000000000000",
      ...>   data: image_data,
      ...>   format: :webp,
      ...>   datetime: ~U[2026-03-27 20:15:41Z]
      ...> }
      iex> {:ok, [header_bin | chunks_bin]} = PPNet.encode_message(image)
      iex> %{messages: [header | chunks], errors: []} = PPNet.parse([header_bin | chunks_bin])
      iex> PPNet.chunked_to_message([header | chunks])
      {:ok, %PPNet.Message.Image{id: "00000000-0000-0000-0000-000000000000", format: :webp, data: image_data, datetime: ~U[2026-03-27 20:15:41Z]}}


  The optional `limit` parameter controls the maximum frame size in bytes (default 254).
  Use it to produce smaller chunks when the channel has tighter constraints:

      iex> image_data = File.read!("test/support/static/image.webp")
      iex> {:ok, [_header | chunks]} = PPNet.encode_message(
      ...>   %PPNet.Message.Image{
      ...>     id: "00000000-0000-0000-0000-000000000000",
      ...>     data: image_data,
      ...>     format: :webp,
      ...>     datetime: ~U[2026-03-27 20:15:41Z]
      ...>   },
      ...>   limit: 100
      ...> )
      iex> Enum.all?(chunks, &(byte_size(&1) <= 100))
      true

  On memory-constrained targets, `encode_message_stream/2` produces the same frames as a
  lazy enumerable, so a large chunked message can be fed to the transport one frame at a
  time without materializing the whole `[header_binary | chunk_binaries]` list:

      {:ok, frames} = PPNet.encode_message_stream(message)

      frames
      |> Stream.each(&Transport.send_frame/1)
      |> Stream.run()

  ## Parsing

  `parse/1` accepts a binary or iodata and returns `%{messages: [...], errors: [...]}`.

  Each encoded message is wrapped with **COBS** (_Consistent Overhead Byte Stuffing_), which
  escapes the payload so it never contains the byte `0x00`. A `0x00` delimiter is then appended
  after each frame, allowing multiple messages to be concatenated in a stream and reliably
  separated on the receiver side. `parse/1` splits on `0x00` and decodes each frame automatically.

  Every binary returned by `encode_message/2` — including each chunk in a chunked message —
  already includes the `0x00` delimiter at the end. Concatenating them with `Enum.join/1` is
  therefore sufficient; no extra separator is needed.

  Before parsing the message body, each frame is passed through **Reed-Solomon** error correction
  (8 parity bytes), which can transparently recover up to 4 corrupted bytes per frame. When
  corrections are made, a warning is logged. If corruption exceeds 4 bytes, the frame is
  discarded and an error is added to the result — but the remaining frames in the stream are
  still processed normally. Errors never interrupt the parsing of other messages.

      iex> hello = %PPNet.Message.Hello{
      ...>   unique_id: "TestRunner",
      ...>   board_identifier: "Tester",
      ...>   version: 4660,
      ...>   board_version: 17_185,
      ...>   boot_id: 87_372_886,
      ...>   ppnet_version: "0.7.0",
      ...>   datetime: ~U[2026-03-26 21:00:55Z]
      ...> }
      iex> {:ok, frame} = PPNet.encode_message(hello)
      iex> frame |> PPNet.parse() |> Map.get(:messages) |> hd() == hello
      true

  Reed-Solomon corrects up to 4 corrupted bytes transparently — a warning is logged when
  corrections are made. If corruption exceeds 4 bytes, the frame is discarded and an error
  is returned, but remaining frames in the stream are still processed normally:

      # %{
      #   messages: [%PPNet.Message.Ping{}],
      #   errors: [%PPNet.ParseError{reason: {:reed_solomon, "decode_failed"}}]
      # } = PPNet.parse(stream_with_one_bad_frame)

      # %{
      #   messages: [],
      #   errors: [%PPNet.ParseError{reason: {:cobs, "Offset byte specifies more bytes than available"}}]
      # } = PPNet.parse(garbage_binary)

  ### `PPNet.ParseError`

  Errors are returned as `%PPNet.ParseError{}` structs with the following fields:

  * `message` - Human-readable description of the error
  * `reason` - Machine-readable reason, e.g. `{:reed_solomon, "decode_failed"}`, `{:cobs, reason}`, `:unknown_format`, `:unknown_type`
  * `data` - Raw data associated with the failure, useful for debugging

  ## Limitations

  * Maximum frame size: **254 bytes** (COBS limit). Larger messages are automatically chunked.
  * Minimum chunk size: **22 bytes** — the encoded size of a `ChunkedMessageHeader` frame. Going
    below this would cause the header itself to be chunked, which is not supported.
  * Reed-Solomon can correct up to **4 corrupted bytes** per frame (8 parity bytes, GF(2⁸)).

  ## Reassembling chunked messages

  After parsing a stream that contains chunked frames, use `chunked_to_message/1`
  to reassemble the original message:

      payload = Enum.join([header_bin | chunk_bins])

      %{messages: [header | chunks], errors: []} = PPNet.parse(payload)

      {:ok, %PPNet.Message.Image{data: ^raw_binary, format: :webp}} =
        PPNet.chunked_to_message([header | chunks])

  ## Message types

  | Type | Module                              |
  |------|-------------------------------------|
  | 1    | `PPNet.Message.Hello`               |
  | 2    | `PPNet.Message.SingleCounter`       |
  | 3    | `PPNet.Message.Ping`                |
  | 4    | `PPNet.Message.Event`               |
  | 5    | `PPNet.Message.Image`               |
  | 6    | `PPNet.Message.ChunkedMessageHeader`|
  | 7    | `PPNet.Message.ChunkedMessageBody`  |
  | 8    | `PPNet.Message.ChunkedMessageAck`   |
  | 9    | `PPNet.Message.ConfigData`          |
  | 10   | `PPNet.Message.ConfigAck`           |
  | 11   | `PPNet.Message.Document`            |
  | 12   | `PPNet.Message.OTARequest` / `PPNet.Message.MQTTOTARequest` |
  | 13  | `PPNet.Message.OTAProgress`         |
  | 14   | `PPNet.Message.OTAFinish`           |
  """
  alias PPNet.Message.ChunkedMessageAck
  alias PPNet.Message.ChunkedMessageBody
  alias PPNet.Message.ChunkedMessageHeader
  alias PPNet.Message.ConfigAck
  alias PPNet.Message.ConfigData
  alias PPNet.Message.Document
  alias PPNet.Message.Event
  alias PPNet.Message.Hello
  alias PPNet.Message.Image
  alias PPNet.Message.MQTTOTARequest
  alias PPNet.Message.OTAFinish
  alias PPNet.Message.OTAProgress
  alias PPNet.Message.OTARequest
  alias PPNet.Message.Ping
  alias PPNet.Message.SingleCounter
  alias PPNet.PackError
  alias PPNet.ParseError

  require Logger

  @type message ::
          Hello.t()
          | SingleCounter.t()
          | Ping.t()
          | Event.t()
          | Image.t()
          | ChunkedMessageHeader.t()
          | ChunkedMessageBody.t()
          | ChunkedMessageAck.t()
          | ConfigData.t()
          | ConfigAck.t()
          | Document.t()
          | OTARequest.t()
          | MQTTOTARequest.t()
          | OTAProgress.t()
          | OTAFinish.t()

  @type encode_message_opts :: [
          limit: pos_integer(),
          transaction_id: transaction_id(),
          force_chunked: boolean(),
          return_transaction_id: boolean(),
          chunk_indexes: [non_neg_integer()],
          return_header: boolean()
        ]
  @type transaction_id :: non_neg_integer()
  @type stream :: Enumerable.t()

  # Reed-Solomon is limited to 255 bytes inclusive
  # Cops is limited to 255 bytes exclusive
  @limit 254
  # | Field                 | Size    |
  # |-----------------------|---------|
  # | Message Type          | 1 byte  |
  # | Reed-Solomon Parity   | 8 bytes |
  # | COBS Overhead         | 1 byte  |
  # | Frame Separator (0x00)| 1 byte  |
  #  1 + byte_size(packaged_data) + 8 + 1 + 1
  @frame_overhead 11
  # Minimun chunk size is 22 bytes because this is the size of ChunkedMessageHeader
  @min_chunk_size 22
  # Per-chunk overhead: type (1 byte) + transaction_id (4 bytes) + datetime (4 bytes)
  # + chunk_index (2 bytes) + chunk_size (1 byte) + Reed-Solomon overhead (8 bytes)
  # + COBS overhead (1 byte) + separator (1 byte)
  @chunk_header_size 22

  @delimiter <<0>>

  # the message types a ChunkedMessageHeader can reference, the only ones that can be split into chunks
  @chunkable_modules ChunkedMessageHeader.chunkable_modules()

  @encode_opts_schema NimbleOptions.new!(
                        limit: [
                          type: :non_neg_integer,
                          default: @limit,
                          doc:
                            "Maximum frame size in bytes. Clamped to the range `22..254`. The minimum of 22 " <>
                              "matches the encoded size of a `ChunkedMessageHeader` frame — going below that " <>
                              "would cause the header itself to be chunked. 254 is the COBS limit."
                        ],
                        return_transaction_id: [
                          type: :boolean,
                          default: false,
                          doc: "When `true`, a chunked message returns `{transaction_id, frames}` instead of `frames`."
                        ],
                        transaction_id: [
                          type: {:in, 0..0xFFFF_FFFF},
                          doc:
                            "Use this id instead of generating one. Needed to resend frames of an " <>
                              "already-sent chunked message under the same id."
                        ],
                        force_chunked: [
                          type: :boolean,
                          default: false,
                          doc: "Chunk the message even when it fits in a single frame."
                        ],
                        chunk_indexes: [
                          type: {:list, :non_neg_integer},
                          doc:
                            "Only encode the body chunks with these indexes, to resend what a " <>
                              "`ChunkedMessageAck` reported missing. Raises `ArgumentError` if an index is " <>
                              "out of range for the message."
                        ],
                        return_header: [
                          type: :boolean,
                          default: false,
                          doc:
                            "Also return the `ChunkedMessageHeader` frame when `:chunk_indexes` is given " <>
                              "(use `chunk_indexes: [], return_header: true` to encode only the header). " <>
                              "Has no effect without `:chunk_indexes`, where the header is always included."
                        ]
                      )

  @hello_type_code 1
  @single_counter_type_code 2
  @ping_type_code 3
  @event_type_code 4
  @image_type_code 5
  @chunked_message_header_type_code 6
  @chunked_message_body_type_code 7
  @chunked_message_ack_type_code 8
  @config_data_type_code 9
  @config_ack_type_code 10
  @document_type_code 11
  @ota_request_type_code 12
  @ota_progress_type_code 13
  @ota_finish_type_code 14

  @type_codes [
    @hello_type_code,
    @single_counter_type_code,
    @ping_type_code,
    @event_type_code,
    @image_type_code,
    @chunked_message_header_type_code,
    @chunked_message_body_type_code,
    @chunked_message_ack_type_code,
    @config_data_type_code,
    @config_ack_type_code,
    @document_type_code,
    @ota_request_type_code,
    @ota_progress_type_code,
    @ota_finish_type_code
  ]

  @doc """
  Encodes a message struct into a COBS-framed, Reed-Solomon-protected binary.

  Returns `{:ok, binary}` when the message fits within `limit` bytes (default 254), or
  `{:ok, [header_binary | chunk_binaries]}` when the message is too large and must be split
  into chunks. With `return_transaction_id: true`, a chunked message returns
  `{:ok, {transaction_id, [header_binary | chunk_binaries]}}`.

  Returns `{:error, %PPNet.PackError{}}` when the message cannot be packed, for example an
  invalid struct, or a `ConfigData` whose payload does not validate. Invalid options raise.

  ## Options

  #{NimbleOptions.docs(@encode_opts_schema)}

  Options are validated up front: an invalid value or an unknown option raises
  `NimbleOptions.ValidationError`, even when the message fits in a single frame.
  """
  @spec encode_message(message :: message(), opts :: encode_message_opts()) ::
          {:ok, binary() | [binary()] | {transaction_id(), [binary()]}}
          | {:error, PackError.t()}
  def encode_message(message, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @encode_opts_schema)

    case encode_frames(message, opts) do
      {:single, frame} -> {:ok, frame}
      {:chunked, transaction_id, stream} -> {:ok, with_transaction_id(Enum.to_list(stream), transaction_id, opts)}
      {:error, _error} = error -> error
    end
  end

  @doc """
  Like `encode_message/2`, but returns the encoded frames as a lazy `Enumerable`
  instead of a fully materialized list.

  Returns `{:ok, frames}`: a message that fits in a single frame yields a list with exactly
  that frame; a chunked message yields the `ChunkedMessageHeader` frame followed by one frame
  per chunk, encoded on demand. Feeding the stream straight into a transport (e.g. a chunked
  HTTP body) keeps peak memory at O(chunk size) instead of O(payload).

  Packing errors, and a message type that cannot be chunked, are detected before the stream
  is returned, so they come back as `{:error, %PPNet.PackError{}}` and never surface mid-stream.

  Accepts the same options as `encode_message/2`.
  """
  @spec encode_message_stream(message :: message(), opts :: encode_message_opts()) ::
          {:ok, [binary()] | stream() | {transaction_id(), stream()}}
          | {:error, PackError.t()}
  def encode_message_stream(message, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @encode_opts_schema)

    case encode_frames(message, opts) do
      {:single, frame} -> {:ok, [frame]}
      {:chunked, transaction_id, stream} -> {:ok, with_transaction_id(stream, transaction_id, opts)}
      {:error, _error} = error -> error
    end
  end

  @spec frame_overhead() :: pos_integer()
  def frame_overhead, do: @frame_overhead

  defp encode_frames(%module{} = message, opts) do
    limit = get_limit(opts)

    with {:ok, packaged_data} <- pack(message, limit) do
      if frame_size(packaged_data) <= limit and not opts[:force_chunked] do
        {:single, encode_frame(module.type_code(), packaged_data)}
      else
        encode_chunked(message, packaged_data, opts)
      end
    end
  end

  # only reached when the message needs chunking (too large, or force_chunked), so types that always
  # fit in a single frame, like acks, are still encoded normally
  defp encode_chunked(%module{}, _packaged_data, _opts) when module not in @chunkable_modules do
    {:error,
     %PackError{
       message: "#{inspect(module)} cannot be chunked",
       reason: :cannot_be_chunked,
       data: %{message_module: module}
     }}
  end

  defp encode_chunked(%module{} = message, packaged_data, opts) do
    transaction_id = Keyword.get(opts, :transaction_id, gen_transaction_id())

    with {:ok, stream} <-
           chunked_frame_stream(packaged_data, module.datetime(message), module, transaction_id, opts) do
      {:chunked, transaction_id, stream}
    end
  end

  defp with_transaction_id(frames, transaction_id, opts) do
    if opts[:return_transaction_id], do: {transaction_id, frames}, else: frames
  end

  # type (1 byte) + packaged_data + Reed-Solomon overhead (8 bytes) + COBS overhead (1 byte) + separator (1 byte)
  # = 1 + byte_size(packaged_data) + 8 + 1 + 1
  defp frame_size(packaged_data), do: byte_size(packaged_data) + @frame_overhead

  defp encode_frame(type_code, packaged_data) do
    message = <<
      type_code::unsigned-integer-size(1)-unit(8),
      packaged_data::binary-size(byte_size(packaged_data))-unit(8)
    >>

    {:ok, rs_encoded} = ReedSolomonEx.encode(message, 8)

    IO.iodata_to_binary([PPNet.Cobs.encode_iodata!(rs_encoded), @delimiter])
  end

  defp chunked_frame_stream(binary, datetime, module, transaction_id, opts) do
    limit = get_limit(opts)
    frame_opts = [limit: limit]
    chunk_size = chunk_size!(limit)
    total_chunks = div(byte_size(binary) + chunk_size - 1, chunk_size)

    {indexes, with_header?} = select_frames(opts[:chunk_indexes], opts[:return_header], total_chunks)
    bodies = encode_chunks_stream(binary, datetime, transaction_id, chunk_size, indexes, frame_opts)

    if with_header? do
      # encode_chunked already rejected the modules the header does not support, so this cannot fail
      {:ok, header} = encode_header(module, transaction_id, datetime, total_chunks, frame_opts)
      {:ok, Stream.concat([header], bodies)}
    else
      {:ok, bodies}
    end
  end

  defp chunk_size!(limit) do
    chunk_size = limit - @chunk_header_size

    if chunk_size == 0 do
      raise ArgumentError,
            "limit #{limit} leaves no room for chunk data (per-chunk overhead is #{@chunk_header_size} bytes)"
    end

    chunk_size
  end

  # without chunk_indexes: every chunk, and the header is always included
  defp select_frames(nil, _return_header, total_chunks), do: {0..(total_chunks - 1), true}

  defp select_frames(chunk_indexes, return_header, total_chunks) do
    check_chunck_indexes!(chunk_indexes, total_chunks)
    {chunk_indexes, return_header}
  end

  defp encode_header(module, transaction_id, datetime, total_chunks, opts) do
    encode_message(
      %ChunkedMessageHeader{
        message_module: module,
        transaction_id: transaction_id,
        datetime: datetime,
        total_chunks: total_chunks
      },
      opts
    )
  end

  defp encode_chunks_stream(binary, datetime, transaction_id, chunk_size, chunk_indices, opts) do
    data_size = byte_size(binary)

    Stream.map(chunk_indices, fn index ->
      offset = index * chunk_size
      length = min(chunk_size, data_size - offset)
      chunk = :binary.part(binary, offset, length)

      {:ok, frame} =
        encode_message(
          %ChunkedMessageBody{
            transaction_id: transaction_id,
            datetime: datetime,
            chunk_index: index,
            chunk_size: byte_size(chunk),
            chunk_data: chunk
          },
          opts
        )

      frame
    end)
  end

  @doc """
  Parses a binary or iodata stream of COBS-framed messages.

  Splits the input on `0x00` delimiters, decodes each frame with COBS, applies
  Reed-Solomon error correction, and parses the message body. Returns a map with
  `:messages` and `:errors`. Failed frames are added to `:errors` without
  interrupting the processing of other frames.
  """
  def parse(data) when is_list(data), do: parse(IO.iodata_to_binary(data))

  # credo:disable-for-next-line
  def parse(binary) when is_binary(binary) do
    binary
    |> :binary.split(@delimiter, [:global, :trim])
    |> Enum.reduce({[], []}, fn cobs_encoded, {messages, errors} ->
      with {:ok, cobs_decoded} <- cobs_decode(cobs_encoded),
           {:ok, {rs_corrected, err_count}} <- rs_correct(cobs_decoded),
           {:ok, message} <- decode_line(rs_corrected) do
        maybe_log_error(message, err_count)

        {[message | messages], errors}
      else
        {:error, %ParseError{} = error} ->
          {messages, [error | errors]}

        {:error, reason} ->
          {messages, [build_error(cobs_encoded, reason) | errors]}

        error ->
          {messages, [build_error(cobs_encoded, error) | errors]}
      end
    end)
    |> then(fn {messages, errors} ->
      %{messages: Enum.reverse(messages), errors: Enum.reverse(errors)}
    end)
  end

  defp maybe_log_error(_message, 0), do: :ok

  defp maybe_log_error(%{__struct__: struct}, err_count) do
    Logger.info("Reed-Solomon corrected #{err_count} errors in message of type #{struct}")
  end

  defp cobs_decode(data) do
    case Cobs.decode(data) do
      {:ok, cobs_decoded} ->
        {:ok, cobs_decoded}

      {:error, reason} ->
        {:error, build_error(data, {:cobs, reason})}
    end
  end

  defp rs_correct(data) do
    case ReedSolomonEx.correct_err_count(data, 8) do
      {:ok, {rs_corrected, err_count}} ->
        {:ok, {rs_corrected, err_count}}

      {:error, reason} ->
        {:error, build_error(data, {:reed_solomon, reason})}
    end
  rescue
    error ->
      {:error, build_error(data, {:reed_solomon, error})}
  end

  @doc """
  Reassembles a chunked message from a `ChunkedMessageHeader` and its `ChunkedMessageBody` fragments.

  Expects a list starting with a `%ChunkedMessageHeader{}` followed by all corresponding
  `%ChunkedMessageBody{}` chunks. Fragments are sorted by `chunk_index` before reassembly.
  Returns `{:ok, message}` or `{:error, reason}`.
  """
  def chunked_to_message([
        %ChunkedMessageHeader{
          message_module: message_module,
          transaction_id: transaction_id,
          total_chunks: total_chunks
        } = header
        | chunks
      ])
      when total_chunks == length(chunks) do
    if Enum.all?(chunks, fn %ChunkedMessageBody{transaction_id: ^transaction_id} -> true end) do
      binary =
        chunks
        |> Enum.sort_by(& &1.chunk_index)
        |> Enum.map_join("", & &1.chunk_data)

      case message_module.parse(binary) do
        {:ok, message} ->
          {:ok, message}

        {:error, reason} ->
          {:error, build_error(header, reason)}
      end
    else
      {:error, build_error(header, :invalid_transaction_id)}
    end
  end

  def chunked_to_message([%ChunkedMessageHeader{} | _chunks] = chunked_message) do
    {:error, build_error(chunked_message, :missing_chunks)}
  end

  defp decode_line(<<type_code::unsigned-integer-size(1)-unit(8), packaged_body::binary>> = data)
       when type_code in @type_codes do
    case to_message_type(type_code).parse(packaged_body) do
      {:ok, message} ->
        {:ok, message}

      {:error, reason} ->
        error = build_error(type_code, packaged_body, reason, data)
        {:error, error}
    end
  end

  defp decode_line(data), do: {:error, build_error(data)}

  defp build_error(type, body, reason, payload) do
    %ParseError{
      message: "Failed to parse message of type #{type}",
      reason: reason,
      data: %{type: type, body: body, payload: payload}
    }
  end

  defp build_error(payload, reason) do
    %ParseError{
      message: "Failed to parse message",
      reason: reason,
      data: %{payload: payload}
    }
  end

  defp build_error(payload) do
    build_error(payload, :unknown_type)
  end

  defp to_message_type(@hello_type_code), do: Hello
  defp to_message_type(@single_counter_type_code), do: SingleCounter
  defp to_message_type(@ping_type_code), do: Ping
  defp to_message_type(@event_type_code), do: Event
  defp to_message_type(@image_type_code), do: Image
  defp to_message_type(@chunked_message_header_type_code), do: ChunkedMessageHeader
  defp to_message_type(@chunked_message_body_type_code), do: ChunkedMessageBody
  defp to_message_type(@chunked_message_ack_type_code), do: ChunkedMessageAck
  defp to_message_type(@config_data_type_code), do: ConfigData
  defp to_message_type(@config_ack_type_code), do: ConfigAck
  defp to_message_type(@document_type_code), do: Document
  defp to_message_type(@ota_request_type_code), do: OTARequest
  defp to_message_type(@ota_progress_type_code), do: OTAProgress
  defp to_message_type(@ota_finish_type_code), do: OTAFinish

  defp gen_transaction_id do
    <<int::unsigned-integer-size(4)-unit(8)>> = :crypto.strong_rand_bytes(4)
    int
  end

  defp get_limit(opts) do
    limit = opts[:limit]

    cond do
      is_integer(limit) and limit > @limit -> @limit
      is_integer(limit) and limit < @min_chunk_size -> @min_chunk_size
      is_integer(limit) and limit <= @limit -> limit
      true -> @limit
    end
  end

  defp pack(%module{} = message, limit) do
    if Code.ensure_loaded?(module) and function_exported?(module, :pack, 2) do
      module.pack(message, limit)
    else
      module.pack(message)
    end
  end

  defp check_chunck_indexes!(indexes, total_chunks) do
    for index <- indexes, index < 0 or index >= total_chunks do
      raise ArgumentError, "chunk index #{index} is out of range (0..#{total_chunks - 1})"
    end
  end
end
