# credo:disable-for-this-file Credo.Check.Design.DuplicatedCode
defmodule PpnetEncodeTest do
  use ExUnit.Case, async: true

  alias PPNet.Message.ChunkedMessageAck
  alias PPNet.Message.ChunkedMessageBody
  alias PPNet.Message.ChunkedMessageHeader
  alias PPNet.Message.ConfigAck
  alias PPNet.Message.ConfigData
  alias PPNet.Message.Document
  alias PPNet.Message.Event
  alias PPNet.Message.Hello
  alias PPNet.Message.Image
  alias PPNet.Message.OTAFinish
  alias PPNet.Message.OTAProgress
  alias PPNet.Message.OTARequest
  alias PPNet.Message.Ping
  alias PPNet.Message.SingleCounter

  @full_config "test/support/static/config.json"
               |> File.read!()
               |> Jason.decode!()

  @config_data_by_kind %{
    schema: %{
      "type" => "object",
      "required" => ["version", "revision"],
      "properties" => %{
        "version" => %{"const" => 1},
        "revision" => %{"type" => "integer"}
      }
    },
    full_report: %{"version" => 1, "revision" => 7, "tz_offset_minutes" => 60},
    partial_report: %{"version" => 1, "revision" => 7, "tz_offset_minutes" => 60},
    request_schema: nil,
    request_full_config: nil,
    request_partial_config: ["/settings/tz_offset_minutes", "/cameras"],
    set_config: %{
      "version" => 1,
      "revision" => 6,
      "operations" => [
        %{"op" => "replace", "path" => "/settings/tz_offset_minutes", "value" => 0},
        %{"op" => "replace", "path" => "/cameras/1/recording_enabled", "value" => false}
      ]
    }
  }

  @invalid_config_data_by_kind %{
    # missing required "version"/"revision"
    schema: %{"type" => "object"},
    # missing "version"/"revision" fields
    full_report: %{"settings" => %{}},
    partial_report: %{"settings" => %{}},
    # must be nil — no payload allowed
    request_schema: %{"unexpected" => true},
    request_full_config: %{"unexpected" => true},
    # not a JSON Pointer (doesn't start with "/" or "#")
    request_partial_config: ["not-a-pointer"],
    # unknown "op"
    set_config: %{
      "version" => 1,
      "revision" => 1,
      "operations" => [%{"op" => "bogus", "path" => "/x"}]
    }
  }

  describe "encode PPNet.Message.Hello" do
    test "encode/1 with valid data" do
      message =
        %Hello{
          board_identifier: "Tester",
          board_version: 17_185,
          boot_id: 87_372_886,
          unique_id: "TestRunner",
          version: 4660,
          datetime: ~U[2026-03-26 21:00:55Z]
        }

      assert {:ok, <<_size, 1, _rest::binary>> = frame} = PPNet.encode_message(message)

      # pack/1 sends the library version, not the struct field
      expected = %{message | ppnet_version: to_string(Application.spec(:pp_net, :vsn))}

      assert %{messages: [^expected], errors: []} = PPNet.parse(frame)
    end

    test "pack/1 omits empty capabilities and encodes atom lists as bitfields" do
      message = %Hello{
        board_identifier: "Tester",
        board_version: 17_185,
        boot_id: 87_372_886,
        unique_id: "TestRunner",
        version: 4660,
        datetime: ~U[2026-03-26 21:00:55Z]
      }

      assert {:ok, packed} = Hello.pack(message)
      assert length(Msgpax.unpack!(packed)) == 7

      for {capabilities, bitfield} <- [
            {[:brotli], 0b001},
            {[:gzip], 0b010},
            {[:heatshrink], 0x04},
            {[:mqtt_ota], 0x08},
            {[:http_ota], 0x10},
            {[:config_json], 0x20},
            {[:config_msgpack], 0x40},
            {[:brotli, :heatshrink], 0x05},
            {[:brotli, :gzip, :heatshrink], 0x07},
            {[:heatshrink, :mqtt_ota], 0x0C},
            {[:brotli, :gzip, :heatshrink, :mqtt_ota, :http_ota, :config_json, :config_msgpack], 0x7F}
          ] do
        capable_message = struct!(message, capabilities: capabilities)
        assert {:ok, packed} = Hello.pack(capable_message)
        unpacked = Msgpax.unpack!(packed)
        assert length(unpacked) == 8
        assert List.last(unpacked) == bitfield

        assert {:ok, frame} = PPNet.encode_message(capable_message)
        expected = %{capable_message | ppnet_version: to_string(Application.spec(:pp_net, :vsn))}
        assert %{messages: [^expected], errors: []} = PPNet.parse(frame)
      end
    end

    test "pack/1 writes capabilities before a non-empty open extra map" do
      message = %Hello{
        board_identifier: "Tester",
        board_version: 17_185,
        boot_id: 87_372_886,
        unique_id: "TestRunner",
        version: 4660,
        datetime: ~U[2026-03-26 21:00:55Z],
        extra: %{"imei" => "862092064056967", "future" => [1, true, nil]}
      }

      for {capabilities, bitfield} <- [{[], 0}, {[:gzip], 0b010}] do
        message_with_capabilities = struct!(message, capabilities: capabilities)
        assert {:ok, packed} = Hello.pack(message_with_capabilities)
        unpacked = Msgpax.unpack!(packed)
        assert length(unpacked) == 9
        assert Enum.at(unpacked, 7) == bitfield
        assert Enum.at(unpacked, 8) == message.extra

        assert {:ok, frame} = PPNet.encode_message(message_with_capabilities)
        expected = %{message_with_capabilities | ppnet_version: to_string(Application.spec(:pp_net, :vsn))}
        assert %{messages: [^expected], errors: []} = PPNet.parse(frame)
      end
    end

    test "pack/1 rejects non-map extra data" do
      message = %Hello{
        board_identifier: "Tester",
        board_version: 17_185,
        boot_id: 87_372_886,
        unique_id: "TestRunner",
        version: 4660,
        datetime: ~U[2026-03-26 21:00:55Z]
      }

      for extra <- [-1, 1.0, "extra", nil, []] do
        assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
                 message
                 |> struct!(extra: extra)
                 |> Hello.pack()
      end
    end

    test "message too large is split into chunks" do
      hello = %Hello{
        board_identifier: "Tester",
        board_version: 17_185,
        boot_id: 87_372_886,
        unique_id: "TestRunner",
        version: 4660,
        datetime: ~U[2026-03-26 21:00:55Z]
      }

      {:ok, [encoded_header | encoded_chunks]} = PPNet.encode_message(hello, limit: 35)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               [encoded_header | encoded_chunks]
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == Hello
      assert decoded_header.total_chunks == length(decoded_chunks)

      assert Enum.all?(decoded_chunks, fn decoded_chunk ->
               decoded_chunk.transaction_id == decoded_header.transaction_id
             end)

      expected = %{hello | ppnet_version: to_string(Application.spec(:pp_net, :vsn))}

      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, expected}
    end

    test "pack/1 with invalid struct returns error" do
      # negative version violates non-negative integer guard
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Hello.pack(%Hello{
                 unique_id: "TestRunner",
                 board_identifier: "Tester",
                 version: -1,
                 board_version: 17_185,
                 boot_id: 87_372_886,
                 datetime: ~U[2026-03-26 21:00:55.352750Z]
               })

      # unique_id not a binary
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Hello.pack(%Hello{
                 unique_id: 12_345,
                 board_identifier: "Tester",
                 version: 1,
                 board_version: 17_185,
                 boot_id: 87_372_886,
                 datetime: ~U[2026-03-26 21:00:55.352750Z]
               })
    end

    test "pack/1 rejects invalid capabilities" do
      message = %Hello{
        unique_id: "TestRunner",
        board_identifier: "Tester",
        version: 1,
        board_version: 17_185,
        boot_id: 87_372_886,
        datetime: ~U[2026-03-26 21:00:55.352750Z]
      }

      for capabilities <- [-1, 0, 1, 1.0, "1", nil, [:unknown], [:brotli, :unknown], [1]] do
        assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
                 message
                 |> struct!(capabilities: capabilities)
                 |> Hello.pack()
      end
    end
  end

  describe "encode PPNet.Message.SingleCounter" do
    test "encode/1 with valid data" do
      message = %SingleCounter{
        duration_ms: 1500,
        kind: "bar",
        pulses: 0,
        value: 42,
        datetime: ~U[2026-03-27 12:58:06Z]
      }

      assert {:ok, frame} = PPNet.encode_message(message)

      assert frame ==
               <<8, 2, 150, 163, 98, 97, 114, 42, 9, 205, 5, 220, 206, 105, 198, 126, 222, 9, 105, 151, 89, 8, 209, 243,
                 113, 69, 0>>
    end

    test "encode_message/2 and parse/1 keep the hop" do
      for hop <- [0, 1, 255] do
        message = %SingleCounter{
          duration_ms: 1500,
          kind: "bar",
          pulses: 0,
          value: 42,
          datetime: ~U[2026-03-27 12:58:06Z],
          hop: hop
        }

        assert {:ok, frames} = PPNet.encode_message(message)
        assert %{messages: [^message], errors: []} = PPNet.parse(frames)
      end
    end

    test "parse/1 returns hop 0 when the struct was built without hop" do
      message = %SingleCounter{
        duration_ms: 1500,
        kind: "bar",
        pulses: 0,
        value: 42,
        datetime: ~U[2026-03-27 12:58:06Z]
      }

      assert {:ok, frames} = PPNet.encode_message(message)
      assert %{messages: [%SingleCounter{hop: 0}], errors: []} = PPNet.parse(frames)
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 SingleCounter.pack(%SingleCounter{
                   kind: "bar",
                   value: 42,
                   pulses: 0,
                   duration_ms: 1500,
                   datetime: ~U[2026-03-27 12:58:06Z],
                   hop: hop
                 })
      end
    end

    test "pack/1 with invalid struct returns error" do
      # kind must be a binary string
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               SingleCounter.pack(%SingleCounter{kind: 123, value: 42, pulses: 0, duration_ms: 1500, datetime: nil})

      # duration_ms must be an integer
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               SingleCounter.pack(%SingleCounter{
                 kind: "bar",
                 value: 42,
                 pulses: 0,
                 duration_ms: "1500ms",
                 datetime: nil
               })
    end

    test "encode_message/2 with limit above maximum clamps to 254" do
      message = %SingleCounter{kind: "a", value: 0, pulses: 0, duration_ms: 0, datetime: DateTime.utc_now()}
      assert PPNet.encode_message(message, limit: 9999) == PPNet.encode_message(message)
    end

    test "encode_message/2 with limit below minimum clamps to 22" do
      # a SingleCounter frame no longer fits in 22 bytes with the hop, so use a smaller message
      message = %Event{kind: :detection, data: %{}, datetime: DateTime.utc_now()}
      assert PPNet.encode_message(message, limit: 5) == PPNet.encode_message(message, limit: 22)
    end
  end

  describe "encode PPNet.Message.Ping" do
    test "encode/1 with valid data" do
      message =
        %Ping{
          session_id: "5388724c-457e-4332-a98c-e67b2053662c",
          temperature: 25.0,
          uptime_ms: 100_000,
          location: %{lat: 40.712812345, lon: -74.006012345, accuracy: 10_000},
          cpu: 0.5,
          tpu_memory_percent: 50,
          tpu_ping_ms: 100,
          wifi: [
            %{mac: "00:1A:2B:3C:4D:5E", rssi: -42},
            %{mac: "01:23:45:67:89:AB", rssi: -55}
          ],
          datetime: ~U[2026-03-27 16:25:12Z],
          storage: %{total: 1000, used: 500}
        }

      assert {:ok, frame} = PPNet.encode_message(message)

      assert frame ==
               <<0x04, 0x03, 0x9B, 0xDC, 0x19, 0x10, 0x53, 0xCC, 0x88, 0x72, 0x4C, 0x45, 0x7E, 0x43, 0x32, 0xCC, 0xA9,
                 0xCC, 0x8C, 0xCC, 0xE6, 0x7B, 0x20, 0x53, 0x66, 0x2C, 0xCB, 0x40, 0x39, 0x01, 0x01, 0x01, 0x01, 0x01,
                 0x02, 0xCE, 0x1D, 0x01, 0x86, 0xA0, 0x93, 0xCB, 0x40, 0x44, 0x5B, 0x3D, 0x6F, 0x56, 0xFA, 0xE4, 0xCB,
                 0xC0, 0x52, 0x80, 0x62, 0x81, 0x9A, 0x49, 0x6D, 0xCD, 0x27, 0x10, 0xCB, 0x3F, 0xE0, 0x01, 0x01, 0x01,
                 0x01, 0x01, 0x05, 0x32, 0x64, 0x92, 0xA7, 0x24, 0x1A, 0x2B, 0x3C, 0x4D, 0x5E, 0xD6, 0xA7, 0x01, 0x23,
                 0x45, 0x67, 0x89, 0xAB, 0xC9, 0x92, 0xCD, 0x03, 0xE8, 0xCD, 0x01, 0xF4, 0xCE, 0x69, 0xC6, 0xAF, 0x68,
                 0x80, 0x5D, 0xA5, 0xE1, 0x9E, 0x28, 0xB5, 0xED, 0xEC, 0x00>>
    end

    test "encode/1 with valid data and extra" do
      message = %Ping{
        session_id: "5388724c-457e-4332-a98c-e67b2053662c",
        temperature: 25.0,
        uptime_ms: 1000,
        extra: %{foo: "bar", baz: 123},
        location: %{lat: 40.712812345, lon: -74.006012345, accuracy: 10_000},
        cpu: 0.5,
        tpu_memory_percent: 50,
        tpu_ping_ms: 100,
        wifi: [],
        datetime: ~U[2026-03-27 16:25:12Z],
        storage: %{total: 1000, used: 500}
      }

      assert {:ok, frame} = PPNet.encode_message(message)

      assert frame ==
               <<0x04, 0x03, 0x9B, 0xDC, 0x19, 0x10, 0x53, 0xCC, 0x88, 0x72, 0x4C, 0x45, 0x7E, 0x43, 0x32, 0xCC, 0xA9,
                 0xCC, 0x8C, 0xCC, 0xE6, 0x7B, 0x20, 0x53, 0x66, 0x2C, 0xCB, 0x40, 0x39, 0x01, 0x01, 0x01, 0x01, 0x01,
                 0x1D, 0xCD, 0x03, 0xE8, 0x93, 0xCB, 0x40, 0x44, 0x5B, 0x3D, 0x6F, 0x56, 0xFA, 0xE4, 0xCB, 0xC0, 0x52,
                 0x80, 0x62, 0x81, 0x9A, 0x49, 0x6D, 0xCD, 0x27, 0x10, 0xCB, 0x3F, 0xE0, 0x01, 0x01, 0x01, 0x01, 0x01,
                 0x25, 0x32, 0x64, 0x90, 0x92, 0xCD, 0x03, 0xE8, 0xCD, 0x01, 0xF4, 0xCE, 0x69, 0xC6, 0xAF, 0x68, 0x82,
                 0xA3, 0x62, 0x61, 0x7A, 0x7B, 0xA3, 0x66, 0x6F, 0x6F, 0xA3, 0x62, 0x61, 0x72, 0x31, 0x0A, 0xE5, 0xB4,
                 0x2B, 0xC1, 0xC1, 0x01, 0x00>>
    end

    test "message too large is split into chunks" do
      message = %Ping{
        session_id: "5388724c-457e-4332-a98c-e67b2053662c",
        temperature: 25.0,
        uptime_ms: 1_262_304_000_000,
        location: %{lat: 40.712812345, lon: -74.006012345, accuracy: 10_000},
        cpu: 0.5,
        tpu_memory_percent: 50,
        tpu_ping_ms: 100,
        wifi: [
          %{mac: "00:1A:2B:3C:4D:5E", rssi: -42},
          %{mac: "01:23:45:67:89:AB", rssi: -55},
          %{mac: "DC:FE:01:23:45:67", rssi: -70},
          %{mac: "12:34:56:78:9A:BC", rssi: -65},
          %{mac: "A1:B2:C3:D4:E5:F6", rssi: -80},
          %{mac: "9A:BC:DE:F0:12:34", rssi: -60},
          %{mac: "FE:DC:BA:98:76:54", rssi: -75},
          %{mac: "02:04:06:08:0A:0C", rssi: -49},
          %{mac: "F0:E1:D2:C3:B4:A5", rssi: -58},
          %{mac: "55:44:33:22:11:00", rssi: -61}
        ],
        storage: %{total: 1000, used: 500},
        datetime: ~U[2026-03-27 16:25:12Z],
        extra: %{
          "foo" => String.duplicate("a", 100),
          "bar" => String.duplicate("b", 100),
          "baz" => String.duplicate("c", 100)
        }
      }

      {:ok, [encoded_header | encoded_chunks]} = PPNet.encode_message(message, limit: 200)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               [encoded_header | encoded_chunks]
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == Ping
      assert decoded_header.total_chunks == length(decoded_chunks)

      assert Enum.all?(decoded_chunks, fn decoded_chunk ->
               decoded_chunk.transaction_id == decoded_header.transaction_id
             end)

      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "pack/1 with invalid struct returns error" do
      # temperature must be a float
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Ping.pack(%Ping{
                 session_id: "5388724c-457e-4332-a98c-e67b2053662c",
                 temperature: 25,
                 uptime_ms: 1000,
                 location: %{lat: 40.0, lon: -74.0, accuracy: 10_000},
                 cpu: 0.5,
                 tpu_memory_percent: 50,
                 tpu_ping_ms: 100,
                 wifi: [],
                 datetime: ~U[2026-03-27 16:25:12Z],
                 storage: %{total: 1000, used: 500}
               })

      # cpu must be between 0.0 and 1.0
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Ping.pack(%Ping{
                 session_id: "5388724c-457e-4332-a98c-e67b2053662c",
                 temperature: 25.0,
                 uptime_ms: 1000,
                 location: %{lat: 40.0, lon: -74.0, accuracy: 10_000},
                 cpu: 1.5,
                 tpu_memory_percent: 50,
                 tpu_ping_ms: 100,
                 wifi: [],
                 datetime: ~U[2026-03-27 16:25:12Z],
                 storage: %{total: 1000, used: 500}
               })
    end
  end

  describe "encode PPNet.Message.Event" do
    test "encode/1 with valid data" do
      assert {:ok, frame} =
               PPNet.encode_message(%Event{
                 kind: :detection,
                 data: %{sensor_id: 1, value: 100},
                 datetime: ~U[2026-03-27 18:46:39Z]
               })

      assert frame ==
               <<28, 4, 148, 1, 130, 169, 115, 101, 110, 115, 111, 114, 95, 105, 100, 1, 165, 118, 97, 108, 117, 101,
                 100, 206, 105, 198, 208, 143, 9, 13, 241, 43, 187, 221, 2, 154, 66, 0>>
    end

    test "encode_message/2 and parse/1 keep the hop" do
      for hop <- [0, 1, 255] do
        message = %Event{
          kind: :detection,
          data: %{"sensor_id" => 1, "value" => 100},
          datetime: ~U[2026-03-27 18:46:39Z],
          hop: hop
        }

        assert {:ok, frames} = PPNet.encode_message(message)
        assert %{messages: [^message], errors: []} = PPNet.parse(frames)
      end
    end

    test "encode_message/2 and parse/1 keep the ble_scan kind" do
      message = %Event{
        kind: :ble_scan,
        data: %{"devices" => [%{"mac" => "00:1A:2B:3C:4D:5E", "rssi" => -60}]},
        datetime: ~U[2026-11-19 12:00:00Z],
        hop: 3
      }

      assert {:ok, frame} = PPNet.encode_message(message)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "pack/1 sends the ble_scan kind as code 2" do
      assert {:ok, packed} = Event.pack(%Event{kind: :ble_scan, data: %{}, datetime: ~U[2026-11-19 12:00:00Z]})
      assert {:ok, [2 | _rest]} = Msgpax.unpack(packed)
    end

    test "hop_network_structure uses code 3 and round-trips the canonical snapshot" do
      data = %{
        "v" => 1,
        "d" => [
          [1, "aabbccddeeff", %{"fw" => 10_203}],
          [2, "112233445566", %{}]
        ]
      }

      message = %Event{
        kind: :hop_network_structure,
        data: data,
        datetime: DateTime.from_unix!(1_796_380_800),
        hop: 0
      }

      assert {:ok, packed} = Event.pack(message)
      assert Msgpax.unpack(packed) == {:ok, [3, data, 1_796_380_800, 0]}

      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "hop_network_structure preserves identity strings and extension data" do
      message = %Event{
        kind: :hop_network_structure,
        data: %{
          "v" => 1,
          "d" => [[1, String.duplicate("u", 32), %{"unknown_metadata" => %{"nested" => true}}]],
          "future_top_level" => ["preserved", 42]
        },
        datetime: DateTime.from_unix!(1_796_380_800),
        hop: 0
      }

      assert {:ok, frame} = PPNet.encode_message(message)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "hop_network_structure matches the size model and reassembles chunked snapshots" do
      datetime = DateTime.from_unix!(1_796_380_800)

      event = fn count ->
        entries =
          Enum.map(1..count//1, fn entry_hop ->
            device_id =
              entry_hop
              |> Integer.to_string()
              |> String.pad_leading(12, "0")

            [entry_hop, device_id, %{}]
          end)

        %Event{
          kind: :hop_network_structure,
          data: %{"v" => 1, "d" => entries},
          datetime: datetime,
          hop: 0
        }
      end

      for {count, packed_size} <- [{0, 15}, {15, 255}, {16, 273}] do
        assert {:ok, packed} = Event.pack(event.(count))
        assert byte_size(packed) == packed_size
      end

      message = event.(16)
      assert {:ok, [_encoded_header | _encoded_chunks] = frames} = PPNet.encode_message(message)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               frames
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == Event
      assert decoded_header.total_chunks == length(decoded_chunks)
      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "microflow_payload uses code 4 and round-trips common metadata" do
      data = %{"v" => 1, "m" => 1, "c" => 1.0, 1000 => 42, 1100 => true}

      message = %Event{
        kind: :microflow_payload,
        data: data,
        datetime: DateTime.from_unix!(1_796_380_800),
        hop: 0
      }

      assert {:ok, packed} = Event.pack(message)
      assert Msgpax.unpack(packed) == {:ok, [4, data, 1_796_380_800, 0]}
      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "microflow_payload canonical vectors cover every message type" do
      datetime = DateTime.from_unix!(1_796_380_800)
      form_id = <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 255>>

      event = fn data ->
        %Event{kind: :microflow_payload, data: data, datetime: datetime, hop: 0}
      end

      login = %{"v" => 1, "m" => 1, "c" => 1.0, 1000 => 42, 1100 => false}

      logout = %{
        "v" => 1,
        "m" => 2,
        "c" => 1.0,
        1000 => 42,
        1100 => 600,
        1200 => 1,
        1300 => 10_000
      }

      submit_header = %{
        "v" => 1,
        "m" => 3,
        "c" => 2.0,
        1100 => 2,
        1150 => 42,
        1201 => form_id,
        1202 => 7,
        1210 => 9_223_372_036_854_775_808,
        1220 => 3,
        1250 => 12_000,
        1260 => false
      }

      embedded_answer = %{
        120 => 9,
        1000 => 4,
        1001 => "Operator note",
        1002 => "Clear",
        1003 => false
      }

      aggregated_submit =
        submit_header
        |> Map.delete(1220)
        |> Map.merge(%{"a" => <<0, 1, 2, 255>>, "q" => [embedded_answer]})

      submit_answer = %{
        "v" => 1,
        "m" => 4,
        "c" => 2.0,
        100 => 9_223_372_036_854_775_808,
        110 => 42,
        120 => 9,
        1000 => 4,
        1001 => "Operator note",
        1002 => "Clear",
        1003 => false
      }

      submit_static = %{
        "v" => 1,
        "m" => 5,
        "c" => 2.0,
        1200 => form_id,
        1201 => 7,
        1210 => 9_223_372_036_854_775_808,
        1230 => <<0, 1, 2, 255>>
      }

      beacon_page = fn page ->
        %{
          "v" => 1,
          "m" => 6,
          "c" => 3.0,
          1 => 88,
          2 => 2,
          3 => 5_000,
          4 => [
            %{
              1 => <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, page>>,
              2 => 1,
              3 => -40 - page,
              4 => 2,
              5 => 100,
              6 => <<0xFF, page>>,
              7 => 76
            }
          ]
        }
      end

      messages =
        Enum.map(
          [
            login,
            logout,
            submit_header,
            aggregated_submit,
            submit_answer,
            submit_static,
            beacon_page.(1),
            beacon_page.(2)
          ],
          event
        )

      for message <- messages do
        assert {:ok, packed} = Event.pack(message)
        assert Msgpax.unpack(packed) == {:ok, [4, message.data, 1_796_380_800, 0]}
        assert {:ok, frame} = PPNet.encode_message(message)
        assert %{messages: [^message], errors: []} = PPNet.parse(frame)
      end
    end

    test "microflow_payload preserves a fully populated decoded beacon through chunking" do
      decoded = %{
        1 => 120,
        2 => <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 255>>,
        3 => 4,
        4 => -4,
        5 => 1_000,
        6 => 9,
        7 => 21.5,
        8 => 45.25,
        9 => 100_125.5,
        10 => 123.5,
        11 => 3.7,
        12 => 88.0,
        13 => [0.1, -0.2, 1.0],
        14 => 2.5,
        15 => 50.0,
        16 => 3.3,
        17 => 0.02,
        18 => 12.5,
        19 => 35.5,
        20 => 1.2,
        21 => 0.5,
        22 => 450.0,
        23 => 0.1,
        24 => 0.2,
        25 => 0.3,
        26 => 0.4,
        27 => 2.0,
        28 => 1.0,
        29 => 2.5,
        30 => 10.0,
        31 => [true, false, true, false],
        32 => true,
        33 => false,
        34 => true,
        35 => false,
        36 => true,
        37 => false,
        38 => true,
        39 => false,
        40 => 10,
        41 => 11,
        42 => 12,
        43 => 13,
        44 => 14,
        45 => 15,
        46 => 16,
        47 => 17,
        48 => 18,
        49 => [19, 20],
        50 => 2,
        51 => 1,
        52 => 0x1234,
        53 => 0x55,
        54 => 99,
        55 => 1_796_380_800,
        56 => 3,
        57 => 100_000,
        58 => 60,
        59 => "1.2.3",
        60 => "A1",
        61 => "beacon",
        62 => <<1, 2, 255, 4>>,
        63 => 42,
        64 => <<1, 255, 3>>,
        65 => [%{1 => <<1, 2, 255, 4>>, 2 => -60, 3 => 8}, %{1 => <<5, 6, 255, 8>>}],
        66 => 1,
        67 => [1.0, 2.0, 3.0],
        68 => [0.1, 0.2, 0.3],
        69 => 100.0,
        70 => true
      }

      message = %Event{
        kind: :microflow_payload,
        data: %{
          "v" => 1,
          "m" => 6,
          "c" => 3.0,
          1 => 89,
          2 => 1,
          3 => 5_000,
          4 => [
            %{
              1 => <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF>>,
              2 => 1,
              3 => -42,
              4 => 3,
              5 => 100,
              6 => <<0xFF, 0xEE>>,
              7 => 76,
              8 => decoded
            }
          ]
        },
        datetime: DateTime.from_unix!(1_796_380_800),
        hop: 0
      }

      assert {:ok, packed} = Event.pack(message)
      assert byte_size(packed) > 243
      assert {:ok, [_encoded_header | _encoded_chunks] = frames} = PPNet.encode_message(message)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               frames
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == Event
      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "microflow_payload preserves unknown additive fields and enumeration values" do
      message = %Event{
        kind: :microflow_payload,
        data: %{
          "v" => 1,
          "m" => 2,
          "c" => 4.0,
          1000 => 42,
          1200 => 99,
          9999 => %{"future" => [1, 2, 3]}
        },
        datetime: DateTime.from_unix!(1_796_380_800),
        hop: 0
      }

      assert {:ok, frame} = PPNet.encode_message(message)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "microflow_payload JSON encoding stringifies integer data keys" do
      message = %Event{
        kind: :microflow_payload,
        data: %{"v" => 1, "m" => 1, "c" => 1.0, 1000 => 42, 1100 => true},
        datetime: DateTime.from_unix!(1_796_380_800),
        hop: 0
      }

      assert %{"kind" => "microflow_payload", "data" => decoded_data} =
               message
               |> Jason.encode!()
               |> Jason.decode!()

      assert decoded_data == %{
               "v" => 1,
               "m" => 1,
               "c" => 1.0,
               "1000" => 42,
               "1100" => true
             }
    end

    test "microflow_payload JSON encoding rejects string and integer key collisions recursively" do
      colliding_payloads = [
        %{"v" => 1, "m" => 1, "c" => 1.0, 1000 => 42, "1000" => "collision"},
        %{
          "v" => 1,
          "m" => 1,
          "c" => 1.0,
          1000 => 42,
          "nested" => %{1000 => "integer", "1000" => "string"}
        }
      ]

      for data <- colliding_payloads do
        message = %Event{
          kind: :microflow_payload,
          data: data,
          datetime: DateTime.from_unix!(1_796_380_800),
          hop: 0
        }

        assert {:error, %Jason.EncodeError{message: "duplicate key: 1000"}} = Jason.encode(message)

        assert_raise Jason.EncodeError, "duplicate key: 1000", fn ->
          Jason.encode!(message)
        end
      end
    end

    test "parse/1 returns hop 0 when the struct was built without hop" do
      message = %Event{
        kind: :detection,
        data: %{"sensor_id" => 1, "value" => 100},
        datetime: ~U[2026-03-27 18:46:39Z]
      }

      assert {:ok, frames} = PPNet.encode_message(message)
      assert %{messages: [%Event{hop: 0}], errors: []} = PPNet.parse(frames)
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 Event.pack(%Event{
                   kind: :detection,
                   data: %{"sensor_id" => 1},
                   datetime: ~U[2026-03-27 18:46:39Z],
                   hop: hop
                 })
      end
    end

    test "encode/1 encode sensor alert map data" do
      image_id =
        "997a6060-d384-4a35-8507-3eead1aed51e"
        |> UUID.string_to_binary!()
        |> :binary.bin_to_list()

      data = %{
        "image_id" => image_id,
        "d" => [
          %{
            "bbox" => [339.9502060711384, 152.13321420550346, 86.00608867406845, 85.85731941461563],
            "c" => 0,
            "s" => 0.53912
          },
          %{
            "bbox" => [339.9502060711384, 152.13321420550346, 86.00608867406845, 85.85731941461563],
            "c" => 0,
            "s" => 0.53912
          },
          %{
            "bbox" => [339.9502060711384, 152.13321420550346, 86.00608867406845, 85.85731941461563],
            "c" => 0,
            "s" => 0.53912
          }
        ]
      }

      event = %Event{
        kind: :detection,
        data: data,
        datetime: ~U[2026-03-27 18:46:39Z]
      }

      assert {:ok, frame} = PPNet.encode_message(event)

      assert frame ==
               <<15, 4, 148, 1, 130, 168, 105, 109, 97, 103, 101, 95, 105, 100, 220, 43, 16, 204, 153, 122, 96, 96, 204,
                 211, 204, 132, 74, 53, 204, 133, 7, 62, 204, 234, 204, 209, 204, 174, 204, 213, 30, 161, 100, 147, 131,
                 161, 115, 203, 63, 225, 64, 120, 150, 19, 211, 28, 161, 99, 14, 164, 98, 98, 111, 120, 148, 203, 64,
                 117, 63, 52, 11, 72, 1, 8, 203, 64, 99, 4, 67, 74, 112, 1, 8, 203, 64, 85, 128, 99, 193, 192, 1, 8,
                 203, 64, 85, 118, 222, 82, 64, 1, 15, 131, 161, 115, 203, 63, 225, 64, 120, 150, 19, 211, 28, 161, 99,
                 14, 164, 98, 98, 111, 120, 148, 203, 64, 117, 63, 52, 11, 72, 1, 8, 203, 64, 99, 4, 67, 74, 112, 1, 8,
                 203, 64, 85, 128, 99, 193, 192, 1, 8, 203, 64, 85, 118, 222, 82, 64, 1, 15, 131, 161, 115, 203, 63,
                 225, 64, 120, 150, 19, 211, 28, 161, 99, 14, 164, 98, 98, 111, 120, 148, 203, 64, 117, 63, 52, 11, 72,
                 1, 8, 203, 64, 99, 4, 67, 74, 112, 1, 8, 203, 64, 85, 128, 99, 193, 192, 1, 8, 203, 64, 85, 118, 222,
                 82, 64, 1, 6, 206, 105, 198, 208, 143, 9, 11, 147, 2, 39, 198, 67, 193, 82, 0>>
    end

    test "message too large is split into chunks" do
      message = %Event{
        kind: :detection,
        data: %{"sensor_id" => 1, "value" => String.duplicate("a", 100)},
        datetime: ~U[2026-03-27 18:46:39Z]
      }

      {:ok, [encoded_header | encoded_chunks]} = PPNet.encode_message(message, limit: 35)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               [encoded_header | encoded_chunks]
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == Event
      assert decoded_header.total_chunks == length(decoded_chunks)

      assert Enum.all?(decoded_chunks, fn decoded_chunk ->
               decoded_chunk.transaction_id == decoded_header.transaction_id
             end)

      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "pack/1 with invalid struct returns error" do
      # kind must be a valid atom (:detection), not an unknown one
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Event.pack(%Event{kind: :unknown_event, data: %{"sensor_id" => 1}, datetime: DateTime.utc_now()})

      # data must be a map
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Event.pack(%Event{kind: :detection, data: ["not", "a", "map"], datetime: DateTime.utc_now()})
    end

    test "pack/1 accepts data with valid UTF-8 string values" do
      assert {:ok, packed} =
               Event.pack(%Event{kind: :detection, data: %{"label" => "valid string"}, datetime: DateTime.utc_now()})

      assert is_binary(packed)
    end

    test "pack/1 accepts nested non-UTF-8 binary values" do
      invalid_utf8 = <<0xFF, 0xFE>>
      refute String.valid?(invalid_utf8)

      message = %Event{
        kind: :ble_scan,
        data: %{"items" => ["valid", invalid_utf8], "nested" => %{"raw" => invalid_utf8}},
        datetime: DateTime.utc_now()
      }

      assert {:ok, packed} = Event.pack(message)
      assert {:ok, [2, data, _datetime, 0]} = Msgpax.unpack(packed)
      assert data == message.data
    end
  end

  describe "encode image" do
    test "encode/1 with valid data limited to 200 bytes" do
      image = File.read!("test/support/static/image.webp")

      id = UUID.uuid4()

      {:ok, [header | chunks]} =
        PPNet.encode_message(
          %Image{
            id: id,
            format: :webp,
            data: image,
            datetime: ~U[2026-03-27 20:15:41Z]
          },
          limit: 200
        )

      assert %{
               messages: [
                 %ChunkedMessageHeader{
                   message_module: Image,
                   transaction_id: transaction_id,
                   datetime: %DateTime{},
                   total_chunks: 153
                 } = decoded_header
               ],
               errors: []
             } = PPNet.parse(header)

      assert is_integer(transaction_id)

      decoded_chunks =
        Enum.map(chunks, fn chunk ->
          assert %{
                   messages: [
                     %ChunkedMessageBody{
                       transaction_id: ^transaction_id,
                       chunk_index: chunk_index,
                       chunk_size: chunk_size,
                       chunk_data: chunk_data
                     } = decoded_chunk
                   ],
                   errors: []
                 } = PPNet.parse(chunk)

          assert is_integer(transaction_id)
          assert is_integer(chunk_index)
          assert is_binary(chunk_data)
          assert byte_size(chunk_data) == chunk_size
          assert byte_size(chunk) <= 200

          decoded_chunk
        end)

      assert {:ok, %Image{id: ^id, data: ^image, format: :webp}} =
               PPNet.chunked_to_message([decoded_header | decoded_chunks])
    end

    test "encode/1 with valid data without limit uses default limit of 254" do
      image = File.read!("test/support/static/image.webp")

      {:ok, frames} =
        PPNet.encode_message(%Image{
          id: UUID.uuid4(),
          data: image,
          format: :webp,
          datetime: ~U[2026-03-27 20:15:41Z]
        })

      messages = Enum.join(frames)

      assert %{
               errors: [],
               messages: [
                 %ChunkedMessageHeader{
                   message_module: Image,
                   transaction_id: transaction_id,
                   total_chunks: 118
                 } = header
                 | chunks
               ]
             } = PPNet.parse(messages)

      assert length(chunks) == header.total_chunks

      assert Enum.all?(Enum.with_index(chunks), fn {chunk, index} ->
               assert %ChunkedMessageBody{
                        chunk_data: chunk_data,
                        chunk_size: chunk_size,
                        chunk_index: ^index,
                        transaction_id: ^transaction_id
                      } = chunk

               assert is_binary(chunk_data)
               assert chunk_size <= 254
             end)

      assert {:ok, %Image{data: ^image, format: :webp}} =
               PPNet.chunked_to_message([header | chunks])
    end

    test "encode_message/2 and parse/1 keep the hop" do
      for hop <- [0, 1, 255] do
        message = %Image{
          id: UUID.uuid4(),
          format: :jpeg,
          data: <<1, 2, 3, 4>>,
          datetime: ~U[2026-03-27 20:15:41Z],
          hop: hop
        }

        assert {:ok, frames} = PPNet.encode_message(message)
        assert %{messages: [^message], errors: []} = PPNet.parse(frames)
      end
    end

    test "parse/1 returns hop 0 when the struct was built without hop" do
      message = %Image{id: UUID.uuid4(), format: :jpeg, data: <<1, 2, 3, 4>>, datetime: ~U[2026-03-27 20:15:41Z]}

      assert {:ok, frames} = PPNet.encode_message(message)
      assert %{messages: [%Image{hop: 0}], errors: []} = PPNet.parse(frames)
    end

    test "pack/1 refuses an invalid hop" do
      annex_b_data = <<0, 0, 1>> <> "frame"

      for hop <- [256, -1, "1", nil], {format, data} <- [{:jpeg, <<1, 2, 3, 4>>}, {:h264, annex_b_data}] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 Image.pack(%Image{
                   id: UUID.uuid4(),
                   format: format,
                   data: data,
                   datetime: ~U[2026-03-27 20:15:41Z],
                   hop: hop
                 })
      end
    end

    test "a chunked image keeps the hop" do
      message = %Image{
        id: UUID.uuid4(),
        format: :webp,
        data: File.read!("test/support/static/image.webp"),
        datetime: ~U[2026-03-27 20:15:41Z],
        hop: 3
      }

      assert {:ok, frames} = PPNet.encode_message(message, force_chunked: true)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               frames
               |> Enum.join()
               |> PPNet.parse()

      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "pack/1 with invalid struct returns error" do
      # format :gif is not a supported format
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Image.pack(%Image{
                 id: "00000000-0000-0000-0000-000000000000",
                 format: :gif,
                 data: "image data",
                 datetime: DateTime.utc_now()
               })

      # id must be a valid UUID — 10-byte string is neither a 16-byte raw UUID nor a formatted one
      assert {:error, %PPNet.PackError{}} =
               Image.pack(%Image{
                 id: "short-uuid",
                 format: :webp,
                 data: "image data",
                 datetime: DateTime.utc_now()
               })
    end

    test "pack/1 accepts H.264 data with a 3-byte Annex-B start code" do
      # Only the leading start code is validated; the trailing bytes are opaque payload.
      data = <<0, 0, 1>> <> "frame"

      {:ok, packed} =
        Image.pack(%Image{id: UUID.uuid4(), format: :h264, data: data, datetime: ~U[2026-03-27 20:15:41Z]})

      assert {:ok, %Image{format: :h264, data: ^data}} = Image.parse(packed)
    end

    test "pack/1 accepts H.264 data with a 4-byte Annex-B start code" do
      data = <<0, 0, 0, 1>> <> "frame"

      {:ok, packed} =
        Image.pack(%Image{id: UUID.uuid4(), format: :h264, data: data, datetime: ~U[2026-03-27 20:15:41Z]})

      assert {:ok, %Image{format: :h264, data: ^data}} = Image.parse(packed)
    end

    test "pack/1 rejects H.264 data without an Annex-B start code" do
      assert {:error, %PPNet.PackError{reason: :not_annex_b}} =
               Image.pack(%Image{
                 id: UUID.uuid4(),
                 format: :h264,
                 data: <<1, 2, 3, 4, 5>>,
                 datetime: DateTime.utc_now()
               })
    end
  end

  describe "encode PPNet.Message.Document" do
    test "encode_message/2 and parse/1 keep all fields" do
      message = %Document{
        id: UUID.uuid4(),
        mime: "application/pdf",
        data: <<0, 1, 2, 255>>,
        datetime: ~U[2026-11-18 12:00:00Z],
        hop: 7,
        metadata: %{"name" => "a.pdf"}
      }

      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "pack/1 sends an empty metadata as metadata_size 0" do
      message = %Document{id: UUID.uuid4(), mime: "text/plain", data: "hello", datetime: ~U[2026-11-18 12:00:00Z]}

      assert message.metadata == %{}
      assert {:ok, packed} = Document.pack(message)
      assert byte_size(packed) == 16 + 1 + byte_size("text/plain") + 1 + 4 + 4 + byte_size("hello") + 2
      assert binary_part(packed, byte_size(packed) - 2, 2) == <<0, 0>>
      assert {:ok, ^message} = Document.parse(packed)
    end

    test "pack/1 writes metadata_size before metadata" do
      message = %Document{
        id: UUID.uuid4(),
        mime: "text/plain",
        data: "hello",
        datetime: ~U[2026-11-18 12:00:00Z],
        metadata: %{"k" => "v"}
      }

      metadata = Msgpax.pack!(%{"k" => "v"}, iodata: false)
      metadata_size = byte_size(metadata)

      assert {:ok, packed} = Document.pack(message)

      assert binary_part(packed, byte_size(packed) - metadata_size - 2, metadata_size + 2) ==
               <<metadata_size::unsigned-integer-size(2)-unit(8), metadata::binary>>
    end

    test "pack/1 accepts nested metadata; atom keys come back as strings" do
      message = %Document{
        id: UUID.uuid4(),
        mime: "text/csv",
        data: "a,b",
        datetime: ~U[2026-11-18 12:00:00Z],
        metadata: %{name: "r.csv", size: 10, tags: ["a", "b"], extra: %{"ok" => true, "ratio" => 0.5, "n" => nil}}
      }

      assert {:ok, packed} = Document.pack(message)

      assert {:ok, %Document{metadata: metadata}} = Document.parse(packed)

      assert metadata == %{
               "name" => "r.csv",
               "size" => 10,
               "tags" => ["a", "b"],
               "extra" => %{"ok" => true, "ratio" => 0.5, "n" => nil}
             }
    end

    test "pack/1 accepts empty data" do
      message = %Document{id: UUID.uuid4(), mime: "text/plain", data: "", datetime: ~U[2026-11-18 12:00:00Z]}

      assert {:ok, packed} = Document.pack(message)
      assert {:ok, ^message} = Document.parse(packed)
    end

    test "a chunked document is reassembled without loss" do
      message = %Document{
        id: UUID.uuid4(),
        mime: "application/octet-stream",
        data: :crypto.strong_rand_bytes(10_000),
        datetime: ~U[2026-11-18 12:00:00Z],
        hop: 3,
        metadata: %{"name" => "blob.bin"}
      }

      assert {:ok, [_header | _chunks] = frames} = PPNet.encode_message(message)

      assert %{messages: [%ChunkedMessageHeader{message_module: Document} | _chunks] = decoded, errors: []} =
               frames
               |> Enum.join()
               |> PPNet.parse()

      assert PPNet.chunked_to_message(decoded) == {:ok, message}
    end

    test "pack/1 refuses an invalid mime" do
      for mime <- ["", String.duplicate("a", 256), <<0xFF>>, :pdf, nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_mime}} =
                 Document.pack(%Document{id: UUID.uuid4(), mime: mime, data: "x", datetime: ~U[2026-11-18 12:00:00Z]})
      end
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 Document.pack(%Document{
                   id: UUID.uuid4(),
                   mime: "text/plain",
                   data: "x",
                   datetime: ~U[2026-11-18 12:00:00Z],
                   hop: hop
                 })
      end
    end

    test "pack/1 refuses metadata that is not a serializable map" do
      for metadata <- [[a: 1], %{"pid" => self()}, %{"t" => {1, 2}}, %{"big" => String.duplicate("a", 0xFFFF)}] do
        assert {:error, %PPNet.PackError{reason: :invalid_metadata}} =
                 Document.pack(%Document{
                   id: UUID.uuid4(),
                   mime: "text/plain",
                   data: "x",
                   datetime: ~U[2026-11-18 12:00:00Z],
                   metadata: metadata
                 })
      end
    end

    test "pack/1 with invalid struct returns error" do
      # datetime is required
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               Document.pack(%Document{id: UUID.uuid4(), mime: "text/plain", data: "x", datetime: nil})

      assert {:error, %PPNet.PackError{reason: :invalid_struct}} = Document.pack(%{})
    end
  end

  describe "encode PPNet.Message.OTAProgress" do
    test "encode_message/2 and parse/1 keep all fields" do
      message = %OTAProgress{id: UUID.uuid4(), hop: 7, progress: 42, datetime: ~U[2026-11-18 12:00:00Z]}

      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "pack/1 writes id, hop, progress and datetime in 22 bytes" do
      id = UUID.uuid4()
      datetime = ~U[2026-11-18 12:00:00Z]

      assert {:ok, packed} = OTAProgress.pack(%OTAProgress{id: id, hop: 7, progress: 42, datetime: datetime})

      assert packed ==
               <<UUID.string_to_binary!(id)::binary, 7, 42,
                 DateTime.to_unix(datetime)::unsigned-integer-size(4)-unit(8)>>
    end

    test "pack/1 accepts progress 0 and 100" do
      for progress <- [0, 100] do
        message = %OTAProgress{id: UUID.uuid4(), progress: progress, datetime: ~U[2026-11-18 12:00:00Z]}

        assert {:ok, packed} = OTAProgress.pack(message)
        assert {:ok, ^message} = OTAProgress.parse(packed)
      end
    end

    test "pack/1 refuses progress outside 0..100" do
      for progress <- [-1, 101, 50.0, "50", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_progress}} =
                 OTAProgress.pack(%OTAProgress{
                   id: UUID.uuid4(),
                   progress: progress,
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 OTAProgress.pack(%OTAProgress{
                   id: UUID.uuid4(),
                   hop: hop,
                   progress: 42,
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 with invalid struct returns error" do
      # datetime is required
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               OTAProgress.pack(%OTAProgress{id: UUID.uuid4(), progress: 42, datetime: nil})

      assert {:error, %PPNet.PackError{reason: :invalid_struct}} = OTAProgress.pack(%{})
    end
  end

  describe "encode PPNet.Message.OTAFinish" do
    test "encode_message/2 and parse/1 keep all fields of a failed update" do
      message = %OTAFinish{
        id: UUID.uuid4(),
        hop: 7,
        success: false,
        error_message: "checksum mismatch",
        datetime: ~U[2026-11-18 12:00:00Z]
      }

      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "encode_message/2 and parse/1 keep a successful update without error_message" do
      message = %OTAFinish{id: UUID.uuid4(), success: true, datetime: ~U[2026-11-18 12:00:00Z]}

      assert message.error_message == nil
      assert {:ok, frame} = PPNet.encode_message(message)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "pack/1 writes id, hop, success, datetime, error_message_size and error_message" do
      id = UUID.uuid4()
      datetime = ~U[2026-11-18 12:00:00Z]

      assert {:ok, packed} =
               OTAFinish.pack(%OTAFinish{id: id, hop: 7, success: false, error_message: "boom", datetime: datetime})

      assert packed ==
               <<UUID.string_to_binary!(id)::binary, 7, 0, DateTime.to_unix(datetime)::unsigned-integer-size(4)-unit(8),
                 4, "boom">>
    end

    test "pack/1 sends an empty error_message as size 0 and parse/1 reads it back as nil" do
      message = %OTAFinish{id: UUID.uuid4(), success: true, error_message: "", datetime: ~U[2026-11-18 12:00:00Z]}

      assert {:ok, packed} = OTAFinish.pack(message)
      assert binary_part(packed, byte_size(packed) - 1, 1) == <<0>>
      assert {:ok, %OTAFinish{error_message: nil}} = OTAFinish.parse(packed)
    end

    test "pack/1 accepts an error_message that fills the frame up to the default limit" do
      # 254 (limit) - 11 (frame overhead) - 23 (fixed fields) = 220 bytes
      error_message = String.duplicate("a", 220)

      message = %OTAFinish{
        id: UUID.uuid4(),
        success: false,
        error_message: error_message,
        datetime: ~U[2026-11-18 12:00:00Z]
      }

      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "pack/1 refuses an error_message that does not fit in the frame" do
      assert {:error, %PPNet.PackError{reason: :invalid_error_message}} =
               OTAFinish.pack(%OTAFinish{
                 id: UUID.uuid4(),
                 success: false,
                 error_message: String.duplicate("a", 221),
                 datetime: ~U[2026-11-18 12:00:00Z]
               })
    end

    test "encode_message/2 lowers the error_message maximum with a smaller limit" do
      # 100 (limit) - 11 (frame overhead) - 23 (fixed fields) = 66 bytes
      message = %OTAFinish{id: UUID.uuid4(), success: false, datetime: ~U[2026-11-18 12:00:00Z]}

      assert {:ok, frame} = PPNet.encode_message(%{message | error_message: String.duplicate("a", 66)}, limit: 100)
      assert byte_size(frame) <= 100

      assert {:error, %PPNet.PackError{reason: :invalid_error_message}} =
               PPNet.encode_message(%{message | error_message: String.duplicate("a", 67)}, limit: 100)
    end

    test "encode_message/2 refuses to chunk when the limit leaves no room for the fixed fields" do
      # 11 (frame overhead) + 23 (fixed fields) = 34 bytes, more than the limit of 30
      message = %OTAFinish{id: UUID.uuid4(), success: true, datetime: ~U[2026-11-18 12:00:00Z]}

      assert {:error, %PPNet.PackError{reason: :cannot_be_chunked}} = PPNet.encode_message(message, limit: 30)
    end

    test "pack/1 refuses an error_message that is not a UTF-8 string" do
      for error_message <- [<<0xFF>>, :boom, 1] do
        assert {:error, %PPNet.PackError{reason: :invalid_error_message}} =
                 OTAFinish.pack(%OTAFinish{
                   id: UUID.uuid4(),
                   success: false,
                   error_message: error_message,
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 refuses a success that is not a boolean" do
      for success <- [nil, 1, "true"] do
        assert {:error, %PPNet.PackError{reason: :invalid_success}} =
                 OTAFinish.pack(%OTAFinish{id: UUID.uuid4(), success: success, datetime: ~U[2026-11-18 12:00:00Z]})
      end
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 OTAFinish.pack(%OTAFinish{
                   id: UUID.uuid4(),
                   hop: hop,
                   success: true,
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 with invalid struct returns error" do
      # datetime is required
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               OTAFinish.pack(%OTAFinish{id: UUID.uuid4(), success: true, datetime: nil})

      assert {:error, %PPNet.PackError{reason: :invalid_struct}} = OTAFinish.pack(%{})
    end
  end

  describe "encode PPNet.Message.OTARequest" do
    test "encode_message/2 and parse/1 keep all fields for each sumtype" do
      for {sumtype, sum_size} <- [md5: 16, sha256: 32, sha512: 64] do
        message = %OTARequest{
          id: UUID.uuid4(),
          hop: 7,
          sumtype: sumtype,
          sum: :crypto.strong_rand_bytes(sum_size),
          url: "https://example.com/firmware.bin",
          datetime: ~U[2026-11-18 12:00:00Z]
        }

        assert {:ok, frame} = PPNet.encode_message(message)
        assert is_binary(frame)
        assert %{messages: [^message], errors: []} = PPNet.parse(frame)
      end
    end

    test "pack/1 writes id, hop, datetime, sumtype, sum, url_size and url" do
      id = UUID.uuid4()
      sum = :crypto.strong_rand_bytes(32)
      url = "https://example.com/fw.bin"
      datetime = ~U[2026-11-18 12:00:00Z]

      assert {:ok, packed} =
               OTARequest.pack(%OTARequest{
                 id: id,
                 hop: 7,
                 sumtype: :sha256,
                 sum: sum,
                 url: url,
                 datetime: datetime
               })

      assert packed ==
               <<UUID.string_to_binary!(id)::binary, 7, DateTime.to_unix(datetime)::unsigned-integer-size(4)-unit(8), 1,
                 sum::binary, byte_size(url)::unsigned-integer-size(2)-unit(8), url::binary>>
    end

    test "a request with a long url is chunked and reassembled without loss" do
      # about the size of a presigned S3 url
      url = "https://bucket.s3.amazonaws.com/firmware.bin?" <> String.duplicate("X-Amz-Signature=abcdef&", 85)

      message = %OTARequest{
        id: UUID.uuid4(),
        hop: 3,
        sumtype: :sha512,
        sum: :crypto.strong_rand_bytes(64),
        url: url,
        datetime: ~U[2026-11-18 12:00:00Z]
      }

      assert {:ok, [_header | _chunks] = frames} = PPNet.encode_message(message)

      assert %{messages: [%ChunkedMessageHeader{message_module: OTARequest} | _chunks] = decoded, errors: []} =
               frames
               |> Enum.join()
               |> PPNet.parse()

      assert PPNet.chunked_to_message(decoded) == {:ok, message}
    end

    test "pack/1 refuses a sumtype outside the enum" do
      for sumtype <- [:sha1, "md5", 0, nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_sumtype}} =
                 OTARequest.pack(%OTARequest{
                   id: UUID.uuid4(),
                   sumtype: sumtype,
                   sum: :crypto.strong_rand_bytes(16),
                   url: "https://example.com/fw.bin",
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 refuses a sum whose size does not match the sumtype" do
      for {sumtype, sum} <- [
            md5: :crypto.strong_rand_bytes(32),
            sha256: :crypto.strong_rand_bytes(16),
            sha512: :crypto.strong_rand_bytes(32),
            md5: nil,
            md5: "d41d8cd98f00b204e9800998ecf8427e"
          ] do
        assert {:error, %PPNet.PackError{reason: :invalid_sum}} =
                 OTARequest.pack(%OTARequest{
                   id: UUID.uuid4(),
                   sumtype: sumtype,
                   sum: sum,
                   url: "https://example.com/fw.bin",
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 refuses an invalid url" do
      for url <- ["", <<0xFF>>, String.duplicate("a", 0x10000), :url, nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_url}} =
                 OTARequest.pack(%OTARequest{
                   id: UUID.uuid4(),
                   sumtype: :md5,
                   sum: :crypto.strong_rand_bytes(16),
                   url: url,
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 OTARequest.pack(%OTARequest{
                   id: UUID.uuid4(),
                   hop: hop,
                   sumtype: :md5,
                   sum: :crypto.strong_rand_bytes(16),
                   url: "https://example.com/fw.bin",
                   datetime: ~U[2026-11-18 12:00:00Z]
                 })
      end
    end

    test "pack/1 with invalid struct returns error" do
      # datetime is required
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               OTARequest.pack(%OTARequest{
                 id: UUID.uuid4(),
                 sumtype: :md5,
                 sum: :crypto.strong_rand_bytes(16),
                 url: "https://example.com/fw.bin",
                 datetime: nil
               })

      assert {:error, %PPNet.PackError{reason: :invalid_struct}} = OTARequest.pack(%{})
    end
  end

  describe "encode_message/2 retransmission options" do
    setup do
      image = %Image{
        id: UUID.uuid4(),
        format: :webp,
        data: File.read!("test/support/static/image.webp"),
        datetime: ~U[2026-03-27 20:15:41Z]
      }

      {:ok, image: image}
    end

    test "when transaction_id is given, it is used instead of generating one", %{image: image} do
      {:ok, [header_bin | _chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 42)

      assert %{messages: [%ChunkedMessageHeader{transaction_id: 42}], errors: []} = PPNet.parse(header_bin)
    end

    test "return a tuple of transaction_id and chunks when return_transaction_id: true", %{image: image} do
      # pin transaction_id on both calls — without it each call generates its own random id,
      # so the frames (which embed transaction_id) would never compare equal
      {:ok, default} = PPNet.encode_message(image, limit: 200, transaction_id: 7)
      assert is_list(default)

      assert {:ok, {7, ^default}} =
               PPNet.encode_message(image, limit: 200, transaction_id: 7, return_transaction_id: true)
    end

    test "when the encoded message is a single frame, `return_transaction_id: true` is a no-op" do
      message = %SingleCounter{kind: "a", value: 0, pulses: 0, duration_ms: 0, datetime: DateTime.utc_now()}

      assert PPNet.encode_message(message, return_transaction_id: true) == PPNet.encode_message(message)
    end

    test "encoding the same message with the same transaction_id is byte-for-byte deterministic", %{image: image} do
      assert PPNet.encode_message(image, limit: 200, transaction_id: 7) ==
               PPNet.encode_message(image, limit: 200, transaction_id: 7)
    end

    test "chunk_indexes: [...] returns only those body chunks, no header", %{image: image} do
      {:ok, [_header | all_chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      {:ok, chunks_to_resend} = PPNet.encode_message(image, limit: 200, transaction_id: 7, chunk_indexes: [3, 5])

      # The chunks generated for retransmission must be exactly the same as the original chunks.
      assert chunks_to_resend == [Enum.at(all_chunks, 3), Enum.at(all_chunks, 5)]
    end

    test "chunk_indexes: [...] rejects an out-of-range index", %{image: image} do
      assert_raise ArgumentError, ~r/out of range/, fn ->
        PPNet.encode_message(image, limit: 200, transaction_id: 7, chunk_indexes: [999_999])
      end
    end

    test "encode_message_stream/2 accepts the same chunk_indexes option", %{image: image} do
      {:ok, [_header | all_chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      # It continues to return a stream normally.
      assert {:ok, %Stream{} = stream} =
               PPNet.encode_message_stream(image, limit: 200, transaction_id: 7, chunk_indexes: [3])

      assert Enum.to_list(stream) == [Enum.at(all_chunks, 3)]
    end

    test "return_header: true adds the header to the chunks selected by chunk_indexes", %{image: image} do
      {:ok, [header | all_chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      opts = [limit: 200, transaction_id: 7, chunk_indexes: [3, 5], return_header: true]

      assert PPNet.encode_message(image, opts) == {:ok, [header, Enum.at(all_chunks, 3), Enum.at(all_chunks, 5)]}
    end

    test "chunk_indexes: [] with return_header: true encodes only the header", %{image: image} do
      {:ok, [header | _chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      opts = [limit: 200, transaction_id: 7, chunk_indexes: [], return_header: true]

      assert PPNet.encode_message(image, opts) == {:ok, [header]}
    end

    test "return_header: false keeps chunk_indexes chunks-only", %{image: image} do
      {:ok, [_header | all_chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      opts = [limit: 200, transaction_id: 7, chunk_indexes: [3], return_header: false]

      assert PPNet.encode_message(image, opts) == {:ok, [Enum.at(all_chunks, 3)]}
    end

    test "return_header has no effect without chunk_indexes, the header is always included", %{image: image} do
      all_frames = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      assert {:ok, [_header | _chunks]} = all_frames
      assert PPNet.encode_message(image, limit: 200, transaction_id: 7, return_header: true) == all_frames
      assert PPNet.encode_message(image, limit: 200, transaction_id: 7, return_header: false) == all_frames
    end

    test "return_header: true still rejects an out-of-range chunk index", %{image: image} do
      assert_raise ArgumentError, ~r/out of range/, fn ->
        PPNet.encode_message(image, limit: 200, transaction_id: 7, chunk_indexes: [999_999], return_header: true)
      end
    end

    test "encode_message_stream/2 accepts return_header", %{image: image} do
      {:ok, [header | all_chunks]} = PPNet.encode_message(image, limit: 200, transaction_id: 7)

      opts = [limit: 200, transaction_id: 7, chunk_indexes: [3], return_header: true]

      assert {:ok, stream} = PPNet.encode_message_stream(image, opts)
      assert Enum.to_list(stream) == [header, Enum.at(all_chunks, 3)]
    end
  end

  describe "encode_message/2 force_chunked" do
    setup do
      {:ok,
       message: %SingleCounter{kind: "a", value: 1, pulses: 0, duration_ms: 10, datetime: ~U[2026-03-27 16:25:12Z]}}
    end

    test "a message that fits in one frame is a single binary by default", %{message: message} do
      assert {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
    end

    test "force_chunked: true splits it into a header and a chunk anyway", %{message: message} do
      assert {:ok, [_header_bin | _chunk_bins] = frames} = PPNet.encode_message(message, force_chunked: true)

      assert %{
               messages: [%ChunkedMessageHeader{message_module: SingleCounter, total_chunks: 1} = header | chunks],
               errors: []
             } =
               PPNet.parse(frames)

      assert length(chunks) == 1
      assert PPNet.chunked_to_message([header | chunks]) == {:ok, message}
    end

    test "force_chunked: true works with transaction_id and return_transaction_id", %{message: message} do
      assert {:ok, {42, [header_bin, _chunk_bin]}} =
               PPNet.encode_message(message, force_chunked: true, transaction_id: 42, return_transaction_id: true)

      assert %{messages: [%ChunkedMessageHeader{transaction_id: 42}], errors: []} = PPNet.parse(header_bin)
    end

    test "force_chunked: true works with chunk_indexes", %{message: message} do
      {:ok, [_header | [chunk]]} = PPNet.encode_message(message, force_chunked: true, transaction_id: 42)

      assert PPNet.encode_message(message, force_chunked: true, transaction_id: 42, chunk_indexes: [0]) ==
               {:ok, [chunk]}
    end

    test "encode_message_stream/2 also honors force_chunked", %{message: message} do
      assert {:ok, stream} = PPNet.encode_message_stream(message, force_chunked: true)
      assert [_header_bin, _chunk_bin] = Enum.to_list(stream)
    end

    test "force_chunked: false keeps the single frame", %{message: message} do
      assert PPNet.encode_message(message, force_chunked: false) == PPNet.encode_message(message)
    end
  end

  describe "encode_message/2 option validation" do
    setup do
      {:ok,
       message: %SingleCounter{kind: "a", value: 1, pulses: 0, duration_ms: 10, datetime: ~U[2026-03-27 16:25:12Z]}}
    end

    for {name, opts} <- [
          {"a negative limit", [limit: -1]},
          {"a non-integer limit", [limit: "254"]},
          {"a negative transaction_id", [transaction_id: -1]},
          {"a transaction_id that does not fit in 4 bytes", [transaction_id: 4_294_967_296]},
          {"a non-boolean return_transaction_id", [return_transaction_id: "yes"]},
          {"a non-boolean force_chunked", [force_chunked: 1]},
          {"a non-boolean return_header", [return_header: :header]},
          {"chunk_indexes that is not a list", [chunk_indexes: 3]},
          {"a negative chunk index", [chunk_indexes: [-1]]},
          {"a non-integer chunk index", [chunk_indexes: ["1"]]},
          {"an unknown option", [chunk_indxes: [1]]}
        ] do
      @tag opts: opts
      test "encode_message/2 rejects #{name}, even for a single-frame message", %{message: message, opts: opts} do
        assert_raise NimbleOptions.ValidationError, fn -> PPNet.encode_message(message, opts) end
      end

      @tag opts: opts
      test "encode_message_stream/2 rejects #{name}", %{message: message, opts: opts} do
        assert_raise NimbleOptions.ValidationError, fn -> PPNet.encode_message_stream(message, opts) end
      end
    end

    test "transaction_id accepts the whole 4-byte range", %{message: message} do
      for transaction_id <- [0, 4_294_967_295] do
        assert {:ok, {^transaction_id, [_header, _chunk]}} =
                 PPNet.encode_message(message,
                   force_chunked: true,
                   transaction_id: transaction_id,
                   return_transaction_id: true
                 )
      end
    end

    test "an out-of-range limit is clamped instead of rejected", %{message: message} do
      assert PPNet.encode_message(message, limit: 9999) == PPNet.encode_message(message, limit: 254)

      # a SingleCounter frame no longer fits in 22 bytes with the hop, so use a smaller message
      small_message = %Event{kind: :detection, data: %{}, datetime: message.datetime}
      assert PPNet.encode_message(small_message, limit: 0) == PPNet.encode_message(small_message, limit: 22)
    end
  end

  describe "encode_message/2 pack errors" do
    setup do
      {
        :ok,
        # kind must be a binary
        invalid_message: %SingleCounter{kind: 123, value: 1, pulses: 0, duration_ms: 10, datetime: DateTime.utc_now()},
        ack: %ChunkedMessageAck{
          transaction_id: 1,
          status: :ok,
          missing_chunks: [],
          datetime: ~U[2026-03-27 16:25:12Z]
        }
      }
    end

    test "an invalid struct returns an error instead of raising", %{invalid_message: message} do
      assert {:error, %PPNet.PackError{message: "Invalid struct provided to pack/1", reason: :invalid_struct}} =
               PPNet.encode_message(message)
    end

    test "a ConfigData payload that does not validate returns the validation error" do
      message = %ConfigData{
        kind: :full_report,
        request_id: 1,
        format: :json,
        compression: :none,
        # a report must carry "version" and "revision"
        request_payload: %{"settings" => %{}},
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:error, %PPNet.PackError{reason: {%ArgumentError{message: reason_message}, _stacktrace}}} =
               PPNet.encode_message(message)

      assert reason_message =~ "version and revision"
    end

    test "return_transaction_id: true still returns the plain error", %{invalid_message: message} do
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               PPNet.encode_message(message, return_transaction_id: true)

      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               PPNet.encode_message_stream(message, return_transaction_id: true)
    end

    test "encode_message_stream/2 returns the error before producing any frame", %{invalid_message: message} do
      assert {:error, %PPNet.PackError{message: "Invalid struct provided to pack/1", reason: :invalid_struct}} =
               PPNet.encode_message_stream(message)
    end

    test "force_chunked: true on a message type that cannot be chunked returns :cannot_be_chunked", %{ack: ack} do
      expected =
        {:error,
         %PPNet.PackError{
           message: "PPNet.Message.ChunkedMessageAck cannot be chunked",
           reason: :cannot_be_chunked,
           data: %{message_module: ChunkedMessageAck}
         }}

      assert PPNet.encode_message(ack, force_chunked: true) == expected
      assert PPNet.encode_message_stream(ack, force_chunked: true) == expected
    end

    test "chunk_indexes without the header still returns :cannot_be_chunked for a type that cannot be chunked", %{
      ack: ack
    } do
      assert {:error, %PPNet.PackError{reason: :cannot_be_chunked, data: %{message_module: ChunkedMessageAck}}} =
               PPNet.encode_message(ack, force_chunked: true, chunk_indexes: [0])
    end

    test "a ChunkedMessageAck whose missing_chunks do not fit in one frame returns :too_many_missing_chunks", %{
      ack: ack
    } do
      # 116 entries, three of them with gaps of 16384 or more (3 varint bytes each): 235 encoded bytes
      missing_chunks = [16_384, 32_768, 49_152] ++ Enum.map(1..113, &(49_152 + &1 * 128))

      message = %{ack | status: :incomplete, missing_chunks: missing_chunks}

      assert {:error,
              %PPNet.PackError{
                message: "missing_chunks takes 235 bytes encoded, exceeds the maximum of 233 for limit 254",
                reason: :too_many_missing_chunks,
                data: %{count: 116, size: 235, max_size: 233, limit: 254}
              }} = PPNet.encode_message(message)
    end
  end

  describe "encode PPNet.Message.ConfigData" do
    for kind <- Map.keys(@config_data_by_kind),
        format <- [:json, :msgpack],
        compression <- [:none, :brotli, :gzip, :heatshrink] do
      @tag kind: kind, format: format, compression: compression
      test "#{kind} round-trips with format: #{format}, compression: #{compression}",
           %{kind: kind, format: format, compression: compression} do
        message = %ConfigData{
          kind: kind,
          request_id: System.unique_integer([:positive]),
          format: format,
          compression: compression,
          request_payload: @config_data_by_kind[kind],
          datetime: ~U[2026-03-27 16:25:12Z]
        }

        {:ok, encoded} = PPNet.encode_message(message)
        assert is_binary(encoded), "expected a single frame, got: #{inspect(encoded)}"

        assert %{messages: [decoded], errors: []} = PPNet.parse(encoded)
        assert decoded == message
      end
    end

    test "gzip uses compression code 2 and RFC 1952 bytes" do
      payload = %{"version" => 1, "revision" => 1}
      serialized = Msgpax.pack!(payload, iodata: false)

      message = %ConfigData{
        kind: :full_report,
        request_id: 1,
        format: :msgpack,
        compression: :gzip,
        request_payload: payload,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, packed} = ConfigData.pack(message)

      assert <<1, 0, 1::32, 1, 2, _datetime::binary-size(4), data_size::24, compressed::binary-size(data_size)>> =
               packed

      assert <<0x1F, 0x8B, _rest::binary>> = compressed
      assert :zlib.gunzip(compressed) == serialized
    end

    test "Heatshrink uses compression code 3 and a raw upstream stream" do
      payload = %{"version" => 1, "revision" => 1}
      serialized = Msgpax.pack!(payload, iodata: false)

      message = %ConfigData{
        kind: :full_report,
        request_id: 1,
        format: :msgpack,
        compression: :heatshrink,
        request_payload: payload,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, packed} = ConfigData.pack(message)

      assert <<1, 0, 1::32, 1, 3, _datetime::binary-size(4), data_size::24, compressed::binary-size(data_size)>> =
               packed

      refute compressed == serialized
      assert {:ok, ^serialized} = PPNet.Heatshrink.decode(compressed)
    end

    for kind <- [:full_report, :set_config], hop <- [0, 1, 255] do
      @tag kind: kind, hop: hop
      test "#{kind} keeps the hop #{hop}", %{kind: kind, hop: hop} do
        message = %ConfigData{
          kind: kind,
          request_id: System.unique_integer([:positive]),
          format: :json,
          compression: :none,
          request_payload: @config_data_by_kind[kind],
          datetime: ~U[2026-03-27 16:25:12Z],
          hop: hop
        }

        assert {:ok, encoded} = PPNet.encode_message(message)
        assert %{messages: [^message], errors: []} = PPNet.parse(encoded)
      end
    end

    test "parse/1 returns hop 0 when the struct was built without hop" do
      message = %ConfigData{
        kind: :full_report,
        request_id: 1,
        format: :json,
        compression: :none,
        request_payload: @config_data_by_kind[:full_report],
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, encoded} = PPNet.encode_message(message)
      assert %{messages: [%ConfigData{hop: 0}], errors: []} = PPNet.parse(encoded)
    end

    test "pack/1 refuses an invalid hop" do
      for hop <- [256, -1, "1", nil] do
        assert {:error, %PPNet.PackError{reason: :invalid_hop}} =
                 ConfigData.pack(%ConfigData{
                   kind: :full_report,
                   request_id: 1,
                   format: :json,
                   compression: :none,
                   request_payload: @config_data_by_kind[:full_report],
                   datetime: ~U[2026-03-27 16:25:12Z],
                   hop: hop
                 })
      end
    end

    for kind <- Map.keys(@invalid_config_data_by_kind) do
      @tag kind: kind
      test "#{kind} rejects an invalid request_payload", %{kind: kind} do
        message = %ConfigData{
          kind: kind,
          request_id: System.unique_integer([:positive]),
          format: :json,
          compression: :none,
          request_payload: @invalid_config_data_by_kind[kind],
          datetime: ~U[2026-03-27 16:25:12Z]
        }

        assert {:error, %PPNet.PackError{}} = ConfigData.pack(message)
      end
    end

    test "message too large is split into chunks" do
      schema =
        "test/support/static/config.schema.json"
        |> File.read!()
        |> Jason.decode!()

      message = %ConfigData{
        kind: :schema,
        request_id: System.unique_integer([:positive]),
        format: :json,
        compression: :none,
        request_payload: schema,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      {:ok, [encoded_header | encoded_chunks]} = PPNet.encode_message(message)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               [encoded_header | encoded_chunks]
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == ConfigData
      assert decoded_header.total_chunks == length(decoded_chunks)

      assert Enum.all?(decoded_chunks, fn decoded_chunk ->
               decoded_chunk.transaction_id == decoded_header.transaction_id
             end)

      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "full_report too large is split into chunks" do
      message = %ConfigData{
        kind: :full_report,
        request_id: System.unique_integer([:positive]),
        format: :json,
        compression: :none,
        request_payload: @full_config,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      {:ok, [encoded_header | encoded_chunks]} = PPNet.encode_message(message)

      assert %{messages: [decoded_header | decoded_chunks], errors: []} =
               [encoded_header | encoded_chunks]
               |> Enum.join()
               |> PPNet.parse()

      assert decoded_header.message_module == ConfigData
      assert decoded_header.total_chunks == length(decoded_chunks)

      assert Enum.all?(decoded_chunks, fn decoded_chunk ->
               decoded_chunk.transaction_id == decoded_header.transaction_id
             end)

      assert PPNet.chunked_to_message([decoded_header | decoded_chunks]) == {:ok, message}
    end

    test "pack/1 with invalid struct returns error" do
      # :unknown is not a valid kind
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ConfigData.pack(%ConfigData{
                 kind: :unknown,
                 request_id: System.unique_integer([:positive]),
                 format: :json,
                 compression: :none,
                 request_payload: nil,
                 datetime: DateTime.utc_now()
               })
    end
  end

  describe "encode PPNet.Message.ConfigAck" do
    test "encode/1 with valid data" do
      message = %ConfigAck{request_id: 1, status: :ok, datetime: ~U[2026-03-27 16:25:12Z]}

      assert {:ok, frame} = PPNet.encode_message(message)

      assert frame ==
               <<0x02, 0x0A, 0x01, 0x01, 0x02, 0x01, 0x0D, 0x69, 0xC6, 0xAF, 0x68, 0x5E, 0x59, 0x38, 0x8F, 0x73, 0x15,
                 0xD5, 0x60, 0x00>>
    end

    for status <- [:ok, :invalid_patch, :conflict, :decode_error, :unknown] do
      @tag status: status
      test "#{status} round-trips", %{status: status} do
        message = %ConfigAck{
          request_id: System.unique_integer([:positive]),
          status: status,
          datetime: ~U[2026-03-27 16:25:12Z]
        }

        {:ok, encoded} = PPNet.encode_message(message)
        assert byte_size(encoded) == 20

        assert %{messages: [decoded], errors: []} = PPNet.parse(encoded)
        assert decoded == message
      end
    end

    test "pack/1 with invalid struct returns error" do
      # negative request_id violates guard
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ConfigAck.pack(%ConfigAck{request_id: -1, status: :ok, datetime: DateTime.utc_now()})

      # :bogus is not a valid status
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ConfigAck.pack(%ConfigAck{request_id: 1, status: :bogus, datetime: DateTime.utc_now()})
    end
  end

  describe "encode PPNet.Message.ChunkedMessageAck" do
    test "encode/1 with valid data" do
      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :ok,
        missing_chunks: [],
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, frame} = PPNet.encode_message(message)

      assert frame ==
               <<0x02, 0x08, 0x01, 0x01, 0x02, 0x2A, 0x01, 0x0D, 0x69, 0xC6, 0xAF, 0x68, 0x60, 0x0D, 0x7B, 0x91, 0x3D,
                 0x47, 0xC6, 0x71, 0x00>>
    end

    test "missing_chunks is delta+varint encoded" do
      # [3, 5, 130, 1000] -> deltas [3, 2, 125, 870]; 870 needs two varint bytes (0xE6, 0x06)
      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: [3, 5, 130, 1000],
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, frame} = PPNet.encode_message(message)

      assert frame ==
               <<0x02, 0x08, 0x01, 0x01, 0x15, 0x2A, 0x01, 0x05, 0x03, 0x02, 0x7D, 0xE6, 0x06, 0x69, 0xC6, 0xAF, 0x68,
                 0x01, 0x8B, 0x6A, 0xD9, 0x71, 0x5C, 0xDC, 0x1A, 0x00>>
    end

    for {status, missing_chunks} <- [
          ok: [],
          incomplete: [3],
          incomplete: [3, 5, 130, 1000],
          incomplete: [200],
          missing_header: []
        ] do
      @tag status: status, missing_chunks: missing_chunks
      test "#{status} with missing_chunks #{inspect(missing_chunks)} round-trips",
           %{status: status, missing_chunks: missing_chunks} do
        message = %ChunkedMessageAck{
          transaction_id: System.unique_integer([:positive]),
          status: status,
          missing_chunks: missing_chunks,
          datetime: ~U[2026-03-27 16:25:12Z]
        }

        {:ok, encoded} = PPNet.encode_message(message)
        assert is_binary(encoded), "expected a single frame, got: #{inspect(encoded)}"

        assert %{messages: [decoded], errors: []} = PPNet.parse(encoded)
        assert decoded == message
      end
    end

    test "missing_chunks is sorted before encoding" do
      unsorted = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: [1000, 3, 130, 5],
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert PPNet.encode_message(unsorted) ==
               PPNet.encode_message(%{unsorted | missing_chunks: [3, 5, 130, 1000]})
    end

    # The budget is in encoded bytes, not entries: 254 limit - 11 frame overhead - 10 fixed fields = 233.
    # Consecutive indexes have a delta of 1, one varint byte each, so 233 of them fill it exactly.
    test "pack/2 accepts as many missing_chunks as fit in the byte budget, and the frame stays within the limit" do
      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: Enum.to_list(0..232),
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, packed} = ChunkedMessageAck.pack(message, 254)
      assert is_binary(packed)

      {:ok, frame} = PPNet.encode_message(message)
      assert is_binary(frame)
      assert byte_size(frame) <= 254
      assert %{messages: [^message], errors: []} = PPNet.parse(frame)
    end

    test "pack/2 rejects missing_chunks whose encoded size exceeds the byte budget" do
      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: Enum.to_list(0..233),
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:error,
              %PPNet.PackError{
                reason: :too_many_missing_chunks,
                data: %{count: 234, size: 234, max_size: 233, limit: 254}
              }} = ChunkedMessageAck.pack(message, 254)
    end

    test "pack/2 counts 3 bytes for gaps of 16384 or more, so 116 widely spaced entries do not fit" do
      # chunk_index is 16 bits: three gaps of 16384 cost 3 bytes each, the other 113 entries cost 2,
      # for 235 bytes. Counting 2 bytes per entry (116 * 2 = 232) would let this through and the
      # frame would exceed the limit.
      missing_chunks = [16_384, 32_768, 49_152] ++ Enum.map(1..113, &(49_152 + &1 * 128))

      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: missing_chunks,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert length(missing_chunks) == 116

      assert {:error,
              %PPNet.PackError{
                reason: :too_many_missing_chunks,
                data: %{count: 116, size: 235, max_size: 233, limit: 254}
              }} = ChunkedMessageAck.pack(message, 254)
    end

    test "pack/1 assumes the minimum limit, a budget of 1 encoded byte" do
      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: [1],
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      assert {:ok, packed} = ChunkedMessageAck.pack(message)
      assert is_binary(packed)

      assert {:error, %PPNet.PackError{reason: :too_many_missing_chunks, data: %{size: 2, max_size: 1, limit: nil}}} =
               ChunkedMessageAck.pack(%{message | missing_chunks: [1, 2]})
    end

    test "pack/2 rejects missing_chunks that are not non-negative integers" do
      message = %ChunkedMessageAck{
        transaction_id: 42,
        status: :incomplete,
        missing_chunks: [],
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      for invalid <- [[-1, 2], [1, :a], [1.5], [nil]] do
        expected = "missing_chunks must contain only non-negative integers, got: #{inspect(Enum.sort(invalid))}"

        assert {:error, %PPNet.PackError{reason: {%ArgumentError{message: ^expected}, _stacktrace}}} =
                 ChunkedMessageAck.pack(%{message | missing_chunks: invalid}, 254)
      end

      assert {:ok, _packed} = ChunkedMessageAck.pack(%{message | missing_chunks: [0, 2, 5]}, 254)
    end

    test "pack/1 with invalid struct returns error" do
      # negative transaction_id violates guard
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ChunkedMessageAck.pack(%ChunkedMessageAck{
                 transaction_id: -1,
                 status: :ok,
                 datetime: DateTime.utc_now()
               })

      # :bogus is not a valid status
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ChunkedMessageAck.pack(%ChunkedMessageAck{
                 transaction_id: 1,
                 status: :bogus,
                 datetime: DateTime.utc_now()
               })

      # missing_chunks must be a list
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ChunkedMessageAck.pack(%ChunkedMessageAck{
                 transaction_id: 1,
                 status: :incomplete,
                 missing_chunks: 3,
                 datetime: DateTime.utc_now()
               })
    end
  end

  describe "encode PPNet.Message.ChunkedMessageBody" do
    test "pack/1 with invalid struct returns error" do
      # negative transaction_id violates guard
      assert {:error, %PPNet.PackError{reason: :invalid_struct}} =
               ChunkedMessageBody.pack(%ChunkedMessageBody{
                 transaction_id: -1,
                 datetime: DateTime.utc_now(),
                 chunk_index: 0,
                 chunk_size: 5,
                 chunk_data: "hello"
               })

      # chunk_size declared as 100 but chunk_data is only 2 bytes — triggers rescue
      assert {:error, %PPNet.PackError{}} =
               ChunkedMessageBody.pack(%ChunkedMessageBody{
                 transaction_id: 0,
                 datetime: DateTime.utc_now(),
                 chunk_index: 0,
                 chunk_size: 100,
                 chunk_data: "hi"
               })
    end
  end

  describe "The following tests are only to remind me approximately of the message sizes" do
    test "encode a Ping message" do
      message = %Ping{
        session_id: "5388724c-457e-4332-a98c-e67b2053662c",
        temperature: 60.0,
        uptime_ms: 300_000_000_000,
        location: %{lat: 89.123456789, lon: 179.987654321, accuracy: 10},
        cpu: 1.0,
        tpu_memory_percent: 100,
        tpu_ping_ms: 600,
        wifi: [
          %{mac: "01:23:45:67:89:AB", rssi: -5},
          %{mac: "00:1A:2B:3C:4D:5E", rssi: -12},
          %{mac: "DC:FE:01:23:45:67", rssi: -20},
          %{mac: "12:34:56:78:9A:BC", rssi: -25},
          %{mac: "A1:B2:C3:D4:E5:F6", rssi: -30},
          %{mac: "9A:BC:DE:F0:12:34", rssi: -43},
          %{mac: "FE:DC:BA:98:76:54", rssi: -55},
          %{mac: "02:04:06:08:0A:0C", rssi: -69},
          %{mac: "F0:E1:D2:C3:B4:A5", rssi: -78},
          %{mac: "55:44:33:22:11:00", rssi: -99}
        ],
        storage: %{total: 4_294_967, used: 4_000_000},
        datetime: ~U[2026-03-27 16:25:12Z],
        extra: %{}
      }

      {:ok, frames} = PPNet.encode_message(message)
      assert byte_size(frames) == 184
    end

    test "encode a Hello message" do
      message = %Hello{
        unique_id: "5388724c-457e-4332-a98c-e67b2053662c",
        board_identifier: "Raspberry-Pi-Zero-2W",
        version: 10_000,
        board_version: 10_000,
        boot_id: 1_000_000_000,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      {:ok, frames} = PPNet.encode_message(message)
      assert byte_size(frames) == 93
    end

    test "encode a SingleCounter message" do
      message = %SingleCounter{
        kind: "energy-meter-kwh",
        value: 999_999,
        pulses: 10_000,
        duration_ms: 3_600_000,
        datetime: ~U[2026-03-27 16:25:12Z]
      }

      {:ok, frames} = PPNet.encode_message(message)
      assert byte_size(frames) == 48
    end

    test "encode an Event message" do
      image_id =
        "997a6060-d384-4a35-8507-3eead1aed51e"
        |> UUID.string_to_binary!()
        |> :binary.bin_to_list()

      message = %Event{
        kind: :detection,
        data: %{
          "image_id" => image_id,
          "d" => [
            %{
              "bbox" => [339.9502060711384, 152.13321420550346, 86.00608867406845, 85.85731941461563],
              "c" => 0,
              "s" => 0.53912
            },
            %{
              "bbox" => [339.9502060711384, 152.13321420550346, 86.00608867406845, 85.85731941461563],
              "c" => 0,
              "s" => 0.53912
            },
            %{
              "bbox" => [339.9502060711384, 152.13321420550346, 86.00608867406845, 85.85731941461563],
              "c" => 0,
              "s" => 0.53912
            }
          ]
        },
        datetime: ~U[2026-03-27 18:46:39Z]
      }

      {:ok, encoded} = PPNet.encode_message(message)
      assert is_binary(encoded)
      assert byte_size(encoded) == 230
    end
  end
end
