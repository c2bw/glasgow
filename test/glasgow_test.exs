defmodule GlasgowTest do
  use ExUnit.Case, async: false
  use Mimic
  doctest Glasgow
  require Logger
  setup :set_mimic_global

  setup do
    :ok = :logger.add_handlers(:glasgow)
    on_exit(fn -> :logger.remove_handler(:glasgow) end)
  end

  describe "logging" do
    test "HTTP request" do
      Mimic.expect(Req, :post, 1, fn _req -> {:ok, %Req.Response{status: 204}} end)
      Logger.info("hello")
      assert :ok = Glasgow.flush()
    end

    test "HTTP request not done when level is below required" do
      Mimic.reject(Req, :post, 1)
      Logger.debug("hello")
      assert :ok = Glasgow.flush()
    end

    test "payload" do
      input = "hello123test"

      parent = self()

      Mimic.expect(Req, :post, fn %{body: payload} ->
        send(parent, {:payload, payload})
        {:ok, %Req.Response{status: 204}}
      end)

      Logger.info(input)
      assert :ok = Glasgow.flush()
      assert_received {:payload, payload}
      line = extract_line_from_push_request(payload)
      assert line =~ input
      assert line =~ "[info]"
    end

    test "metadata in payload" do
      input = "hello_metadata"
      metadata_input = "test123"

      parent = self()

      Mimic.expect(Req, :post, fn %{body: payload} ->
        send(parent, {:payload, payload})
        {:ok, %Req.Response{status: 204}}
      end)

      # The test handler selects :test in config/test.exs.
      # credo:disable-for-next-line Credo.Check.Warning.MissedMetadataKeyInLoggerConfig
      Logger.metadata(test: metadata_input)
      Logger.info(input)
      assert :ok = Glasgow.flush()
      assert_received {:payload, payload}
      line = extract_line_from_push_request(payload)
      assert line =~ input
      assert line =~ "[info]"
      assert line =~ "test=#{metadata_input}"
    end
  end

  describe "configuration" do
    test "setup correctly sets config values according to test.exs" do
      {:ok, handler_config} = :logger.get_handler_config(:glasgow)
      assert handler_config.config.level == :info
      assert handler_config.config.metadata == [:test]
      assert handler_config.config.url == "http://localhost:3100"
      assert handler_config.config.labels == [{"service_name", "service_1"}, {"env", "test"}]
    end

    test "updating only the formatter preserves validated delivery configuration" do
      assert :ok = :logger.update_handler_config(:glasgow, :formatter, Logger.Formatter.new(format: "$message"))
      assert {:ok, %{config: %{batch_size: 100}}} = :logger.get_handler_config(:glasgow)
    end

    test "correctly change config values" do
      :ok =
        :logger.set_handler_config(:glasgow, %{
          config: %{level: :debug, metadata: [], url: "http://test:3100", labels: [{"app", "test"}]},
          formatter: Logger.Formatter.new()
        })

      {:ok, handler_config} = :logger.get_handler_config(:glasgow)
      assert handler_config.config.level == :debug
      assert handler_config.config.metadata == []
      assert handler_config.config.url == "http://test:3100"
      assert handler_config.config.labels == [{"app", "test"}]
    end

    test "validation: url" do
      {:error, reason} = :logger.set_handler_config(:glasgow, %{config: %{url: nil}})
      assert reason =~ "invalid url"
    end

    test "validation: label" do
      {:error, reason} = :logger.set_handler_config(:glasgow, %{config: %{url: "http://test", labels: [{"1", 2}]}})
      assert reason =~ "labels must be a list of binary {key, value} tuples"
    end

    test "validation: level" do
      {:error, reason} = :logger.set_handler_config(:glasgow, %{config: %{level: :invalid, url: "http://test", labels: []}})
      assert reason =~ "invalid log level"
    end

    test "validation: metadata" do
      {:error, reason} =
        :logger.set_handler_config(:glasgow, %{
          config: %{url: "http://test", labels: [{"app", "test"}], metadata: :fail},
          formatter: Logger.Formatter.new()
        })

      assert reason =~ "metadata must be a list of atoms or :all"

      res =
        :logger.set_handler_config(:glasgow, %{
          config: %{url: "http://test", labels: [{"app", "test"}], metadata: :all},
          formatter: Logger.Formatter.new()
        })

      assert :ok == res
      {:ok, handler_config} = :logger.get_handler_config(:glasgow)
      assert handler_config.config.metadata == :all

      res =
        :logger.set_handler_config(:glasgow, %{
          config: %{url: "http://test", labels: [{"app", "test"}], metadata: [:one, :two]},
          formatter: Logger.Formatter.new()
        })

      assert :ok == res
      {:ok, handler_config} = :logger.get_handler_config(:glasgow)
      assert handler_config.config.metadata == [:one, :two]
    end
  end

  describe "handler_removal" do
    test "remove handler successfully" do
      assert :ok == :logger.remove_handler(:glasgow)
    end
  end

  describe "send" do
    test "simple message" do
      Mimic.expect(Req, :post, 2, fn _req -> {:ok, %Req.Response{status: 204}} end)
      res = Glasgow.send("http://localhost:3100", [{"label", "value"}], "hello")
      assert :ok == res
      res = Glasgow.send("http://localhost:3100", [{"label", "value"}], "hello", 123_456_789)
      assert :ok == res
    end
  end

  defp extract_line_from_push_request(payload) do
    {:ok, decompressed} = Snappyrex.decompress(payload, format: :raw)
    push_req = decompressed |> Logproto.PushRequest.decode()
    [stream] = push_req.streams
    [entry] = stream.entries
    entry.line
  end
end
