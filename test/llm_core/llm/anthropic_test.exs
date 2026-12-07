defmodule LlmCore.LLM.AnthropicTest do
  use ExUnit.Case, async: true

  alias LlmCore.LLM.Anthropic

  setup do
    default_model = Application.get_env(:llm_core, :anthropic_default_model)
    max_tokens = Application.get_env(:llm_core, :anthropic_max_tokens)

    Application.put_env(:llm_core, :anthropic_default_model, "claude-test")
    Application.put_env(:llm_core, :anthropic_max_tokens, 512)

    on_exit(fn ->
      put_or_delete(:anthropic_default_model, default_model)
      put_or_delete(:anthropic_max_tokens, max_tokens)
    end)

    :ok
  end

  describe "build_payload/2" do
    test "normalizes prompts and carries defaults" do
      payload = Anthropic.build_payload("hello", [])

      assert payload["model"] == "claude-test"
      assert payload["max_tokens"] == 512

      [%{"role" => "user", "content" => [%{"type" => "text", "text" => content}]}] =
        payload["messages"]

      assert content == "hello"
    end

    test "extracts system prompts" do
      payload =
        Anthropic.build_payload([
          %{role: :system, content: "sys"},
          %{role: :user, content: "hi"}
        ])

      assert payload["system"] == "sys"
      assert [%{"role" => "user", "content" => _}] = payload["messages"]
    end

    test "converts assistant tool calls and tool results to Anthropic content blocks" do
      payload =
        Anthropic.build_payload([
          %{role: :user, content: "look up the account"},
          %{
            role: :assistant,
            content: nil,
            tool_calls: [
              %LlmToolkit.Tool.Call{
                id: "call_lookup",
                name: "lookup_account",
                arguments: %{"id" => 123}
              }
            ]
          },
          %{role: :tool, tool_call_id: "call_lookup", content: ~s({"status":"active"})}
        ])

      assert [
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => "look up the account"}]
               },
               %{
                 "role" => "assistant",
                 "content" => [
                   %{
                     "type" => "tool_use",
                     "id" => "call_lookup",
                     "name" => "lookup_account",
                     "input" => %{"id" => 123}
                   }
                 ]
               },
               %{
                 "role" => "user",
                 "content" => [
                   %{
                     "type" => "tool_result",
                     "tool_use_id" => "call_lookup",
                     "content" => ~s({"status":"active"})
                   }
                 ]
               }
             ] = payload["messages"]
    end

    test "embeds json schema response formats" do
      schema = %{type: "object", properties: %{answer: %{type: "string"}}}

      payload =
        Anthropic.build_payload("hi", response_format: {:json_schema, schema, name: "Reply"})

      assert %{
               "type" => "json_schema",
               "json_schema" => %{"name" => "Reply", "schema" => ^schema, "strict" => true}
             } = payload["response_format"]
    end
  end

  test "extract_content/1 concatenates text blocks" do
    body = %{
      "content" => [
        %{"type" => "text", "text" => "foo"},
        %{"type" => "text", "text" => "bar"}
      ]
    }

    assert Anthropic.extract_content(body) == "foobar"
  end

  test "decode_stream_chunk/1 returns emitted text and done flag" do
    data = """
    event: content_block_delta
    data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hel\"}}

    event: content_block_delta
    data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"lo\"}}

    event: message_stop
    data: {\"type\":\"message_stop\"}
    """

    assert {chunks, true} = Anthropic.decode_stream_chunk(data)
    assert chunks == ["Hel", "lo"]
  end

  describe "the API key" do
    @reply %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-test",
      "content" => [%{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    }

    test "a per-call :api_key is sent, with no global key configured" do
      base_url = start_header_stub(@reply)

      assert {:ok, _} = Anthropic.send("hi", base_url: base_url, api_key: "per-call-key")
      assert_receive {:x_api_key, "per-call-key"}
    end

    test "a per-call :api_key wins over the global key, which is never sent" do
      previous = Application.get_env(:llm_core, :anthropic_api_key)
      Application.put_env(:llm_core, :anthropic_api_key, "global-key")
      on_exit(fn -> put_or_delete(:anthropic_api_key, previous) end)

      base_url = start_header_stub(@reply)

      assert {:ok, _} = Anthropic.send("hi", base_url: base_url, api_key: "per-call-key")
      assert_receive {:x_api_key, "per-call-key"}
    end
  end

  # One-shot HTTP/1.1 server: reports the request's x-api-key header, answers 200.
  defp start_header_stub(reply) do
    test_pid = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    server =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 5_000)
        head = recv_head(socket, "")

        key =
          case Regex.run(~r/^x-api-key:\s*(\S+)/im, head) do
            [_, value] -> value
            nil -> nil
          end

        send(test_pid, {:x_api_key, key})
        payload = Jason.encode!(reply)

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n" <> payload
        )

        :gen_tcp.close(socket)
        :gen_tcp.close(listen)
      end)

    :ok = :gen_tcp.controlling_process(listen, server)
    on_exit(fn -> Process.exit(server, :kill) end)
    "http://127.0.0.1:#{port}/v1"
  end

  # The body is not needed; the head is read up to its blank line.
  defp recv_head(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, 5_000)
      recv_head(socket, acc <> chunk)
    end
  end

  defp put_or_delete(key, nil), do: Application.delete_env(:llm_core, key)
  defp put_or_delete(key, value), do: Application.put_env(:llm_core, key, value)
end
