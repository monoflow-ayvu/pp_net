defmodule EioCompatibilityTest do
  use ExUnit.Case, async: true

  alias PPNet.Message.ChunkedMessageHeader
  alias PPNet.Message.Event
  alias PPNet.Message.Hello
  alias PPNet.Message.MQTTOTARequest
  alias PPNet.Message.OTARequest

  @id "11220000-0000-0000-0000-000000000000"
  @epoch ~U[1970-01-01 00:00:00Z]

  test "MQTT raw CRC-32 descriptor has byte-identical pack and dual-type parse" do
    message = %MQTTOTARequest{
      id: @id,
      sumtype: :crc32,
      codec: :raw,
      version: 12_345,
      image_size: 4096,
      wire_size: 4096,
      sum: <<0xA5, 0xA5, 0xA5, 0xA5>>,
      datetime: @epoch
    }

    expected =
      <<0x11, 0x22, 0::112, 0, 0::32, 3, 0, 12_345::32, 4096::32, 4096::32, 0xA5, 0xA5, 0xA5, 0xA5>>

    assert byte_size(expected) == 39
    assert MQTTOTARequest.pack(message) == {:ok, expected}
    assert OTARequest.parse(expected) == {:ok, message}
    assert OTARequest.parse(expected <> <<1, 2, 3>>) == {:ok, message}

    assert {:ok, frame} = PPNet.encode_message(message)
    assert %{messages: [^message], errors: []} = PPNet.parse(frame)
  end

  test "MQTT Heatshrink SHA-256 descriptor has byte-identical pack and dual-type parse" do
    sum = :binary.copy(<<0xA5>>, 32)

    message = %MQTTOTARequest{
      id: @id,
      sumtype: :sha256,
      codec: :heatshrink,
      version: 1,
      image_size: 4096,
      wire_size: 2048,
      sum: sum,
      datetime: @epoch
    }

    expected =
      <<0x11, 0x22, 0::112, 0, 0::32, 4, 1, 1::32, 4096::32, 2048::32>> <> sum

    assert byte_size(expected) == 67
    assert MQTTOTARequest.pack(message) == {:ok, expected}
    assert OTARequest.parse(expected) == {:ok, message}
  end

  test "extended MQTT descriptors cannot be decoded as HTTP" do
    crc_message = %MQTTOTARequest{
      id: @id,
      sumtype: :crc32,
      codec: :raw,
      version: 12_345,
      image_size: 4096,
      wire_size: 4096,
      sum: <<0xA5, 0xA5, 0xA5, 0xA5>>,
      datetime: @epoch
    }

    sha_message = %MQTTOTARequest{
      id: @id,
      sumtype: :sha256,
      codec: :heatshrink,
      version: 1,
      image_size: 4096,
      wire_size: 2048,
      sum: :binary.copy(<<0xA5>>, 32),
      datetime: @epoch
    }

    for {message, extension, expected_size} <- [
          {crc_message, <<0::120, 1::16, "x">>, 57},
          {sha_message, <<0::152, 1::16, "x">>, 89}
        ] do
      {:ok, packed} = MQTTOTARequest.pack(message)
      extended = packed <> extension

      assert byte_size(extended) == expected_size
      assert OTARequest.parse(extended) == {:ok, message}
    end
  end

  test "HTTP checksums resembling MQTT fields remain HTTP requests" do
    for {sumtype, sum} <- [
          {:sha256, <<1, 0::32, 1::32, 2::32, 0::152>>},
          {:sha512, <<1, 0::32, 1::32, 2::32, 0::408>>}
        ] do
      message = %OTARequest{
        id: @id,
        sumtype: sumtype,
        sum: sum,
        url: "https://example.com/firmware.bin",
        datetime: @epoch
      }

      {:ok, packed} = OTARequest.pack(message)
      assert OTARequest.parse(packed) == {:ok, message}
    end
  end

  test "MQTT cancel descriptor is exactly the routing prefix" do
    message = %MQTTOTARequest{id: @id, sumtype: :cancel, datetime: @epoch}
    expected = <<0x11, 0x22, 0::112, 0, 0::32, 0xFF>>

    assert byte_size(expected) == 22
    assert MQTTOTARequest.pack(message) == {:ok, expected}
    assert OTARequest.parse(expected) == {:ok, message}
    assert {:error, %PPNet.ParseError{reason: :unknown_format}} = OTARequest.parse(expected <> <<0>>)
  end

  test "MQTT request pack validates codec, digest, version and stream sizes" do
    message = %MQTTOTARequest{
      id: @id,
      sumtype: :crc32,
      codec: :raw,
      version: 1,
      image_size: 4096,
      wire_size: 4096,
      sum: <<0xA5, 0xA5, 0xA5, 0xA5>>,
      datetime: @epoch
    }

    for {field, value, reason} <- [
          {:sumtype, :md5, :invalid_sumtype},
          {:sum, <<0, 0, 0>>, :invalid_sum},
          {:codec, :gzip, :invalid_codec},
          {:version, -1, :invalid_version},
          {:version, 0x1_0000_0000, :invalid_version},
          {:image_size, 0, :invalid_size},
          {:wire_size, 0, :invalid_size},
          {:wire_size, 4095, :invalid_size},
          {:hop, 256, :invalid_hop}
        ] do
      assert {:error, %PPNet.PackError{reason: ^reason}} =
               message
               |> struct!(%{field => value})
               |> MQTTOTARequest.pack()
    end
  end

  test "MQTT request parser refuses malformed eio descriptors" do
    valid =
      <<0x11, 0x22, 0::112, 0, 0::32, 3, 0, 1::32, 4096::32, 4096::32, 0xA5, 0xA5, 0xA5, 0xA5>>

    <<prefix::binary-size(22), _codec, rest::binary>> = valid
    unknown_codec = <<prefix::binary, 2, rest::binary>>
    <<prefix::binary-size(31), _size::32, suffix::binary>> = valid
    size_mismatch = <<prefix::binary, 4095::32, suffix::binary>>

    for body <- [
          binary_part(valid, 0, byte_size(valid) - 1),
          binary_part(valid, 0, 21),
          unknown_codec,
          size_mismatch,
          <<0::176, 5, 0::64>>
        ] do
      assert {:error, %PPNet.ParseError{reason: :unknown_format}} = OTARequest.parse(body)
    end
  end

  test "MQTT request can use the existing type-12 chunk reassembly path" do
    message = %MQTTOTARequest{
      id: @id,
      sumtype: :sha256,
      codec: :heatshrink,
      version: 1,
      image_size: 4096,
      wire_size: 2048,
      sum: :binary.copy(<<0xA5>>, 32),
      datetime: @epoch
    }

    assert {:ok, [_header | _chunks] = frames} = PPNet.encode_message(message, force_chunked: true)

    assert %{messages: [%ChunkedMessageHeader{message_module: OTARequest} | _] = messages, errors: []} =
             frames
             |> Enum.join()
             |> PPNet.parse()

    assert PPNet.chunked_to_message(messages) == {:ok, message}
  end

  test "eio Heatshrink and MQTT OTA capabilities decode from bit 0x0C" do
    base = ["UniqueId", "BoardId", 1, 1, 1, "0.3.0", DateTime.to_unix(~U[2026-11-19 12:00:00Z])]

    assert {:ok, %Hello{capabilities: [:heatshrink, :mqtt_ota]}} = Hello.parse(base ++ [0x0C])
  end

  test "nested non-UTF-8 BLE MAC and advertising bytes survive Event packing" do
    message = %Event{
      kind: :ble_scan,
      data: %{
        "v" => 1,
        "w" => 1000,
        "n" => 1,
        "h" => 1,
        "d" => [
          [<<0xFF, 0xFE, 0, 1, 2, 3>>, 1, [[0, -42, 1, 3, <<0xFF, 0xFE, 0>>]]]
        ]
      },
      datetime: @epoch
    }

    assert {:ok, frame} = PPNet.encode_message(message)
    assert %{messages: [^message], errors: []} = PPNet.parse(frame)
  end
end
