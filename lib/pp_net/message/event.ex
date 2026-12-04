defmodule PPNet.Message.Event do
  @moduledoc """
  This module defines the `PPNet.Message.Event` struct and provides functions to parse
  a binary or list representation of an Event message into this struct.
  """
  @behaviour PPNet.Message

  use TypedStruct

  import PPNet.Guards, only: [is_hop: 1]

  alias PPNet.PackError
  alias PPNet.ParseError

  @derive Jason.Encoder
  @type_code 4
  @type event_kind :: :detection | :ble_scan | :hop_network_structure | :microflow_payload
  @event_kind_to_code %{detection: 1, ble_scan: 2, hop_network_structure: 3, microflow_payload: 4}
  @code_to_event_kind Map.new(@event_kind_to_code, fn {k, v} -> {v, k} end)
  @valid_event_kind_codes Map.values(@event_kind_to_code)
  @valid_event_kinds Map.keys(@event_kind_to_code)

  typedstruct do
    @typedoc """
    The `PPNet.Message.Event` struct

    ## Fields

    * `kind` - The kind of event (`:detection`, `:ble_scan`, `:hop_network_structure` /
      HOPNetworkStructure, or `:microflow_payload` / MicroflowPayload)
    * `data` - Arbitrary key/value payload associated with the event, including integer map keys and
      nested raw binaries; `:ble_scan`, `:hop_network_structure`, and `:microflow_payload` use the
      versioned schemas documented in the README
    * `datetime` - Timestamp of the event
    * `hop` - Unsigned 8-bit integer (0–255): the address of the device on the board's internal bus
      that generated the event; 0 (the default) is the board itself
    """

    field(:kind, event_kind(), enforce: true)
    field(:data, %{optional(term()) => any()}, enforce: true)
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

  def pack(%__MODULE__{kind: kind, data: data, datetime: %DateTime{} = datetime, hop: hop})
      when kind in @valid_event_kinds and is_map(data) do
    {:ok,
     Msgpax.pack!(
       [@event_kind_to_code[kind], data, DateTime.to_unix(datetime), hop],
       iodata: false
     )}
  rescue
    error ->
      {:error, %PackError{message: "Invalid struct provided to pack/1", reason: {error, __STACKTRACE__}}}
  end

  def pack(_message) do
    {:error, %PackError{message: "Invalid struct provided to pack/1", reason: :invalid_struct}}
  end

  @impl true
  def parse(payload)

  def parse(packaged_body) when is_binary(packaged_body) do
    with {:ok, unpacked_body} <- Msgpax.unpack(packaged_body) do
      parse(unpacked_body)
    end
  end

  def parse([kind_code, data, datetime, hop])
      when kind_code in @valid_event_kind_codes and is_map(data) and is_integer(datetime) and is_hop(hop) do
    {:ok,
     %__MODULE__{
       kind: @code_to_event_kind[kind_code],
       data: data,
       datetime: DateTime.from_unix!(datetime),
       hop: hop
     }}
  end

  def parse([kind_code, data, datetime])
      when kind_code in @valid_event_kind_codes and is_map(data) and is_integer(datetime) do
    {:ok,
     %__MODULE__{
       kind: @code_to_event_kind[kind_code],
       data: data,
       datetime: DateTime.from_unix!(datetime),
       hop: 0
     }}
  end

  def parse([kind_code, data]) when kind_code in @valid_event_kind_codes and is_map(data) do
    {:ok, %__MODULE__{kind: @code_to_event_kind[kind_code], data: data, datetime: nil, hop: 0}}
  end

  def parse(unpacked_body) when is_list(unpacked_body) do
    {:error,
     %ParseError{
       message: "The message body does not match the expected format",
       reason: :unknown_format,
       data: {:unpacked_body, unpacked_body}
     }}
  end
end
