defmodule LlmCore.LLM.OpenAITest do
  use ExUnit.Case, async: true

  alias LlmCore.LLM.{Error, OpenAI}

  describe "build_stream_body/2" do
    test "requests usage in streamed completions" do
      body = OpenAI.build_stream_body("hello", model: "gpt-4o-mini", max_tokens: 32)

      assert body.model == "gpt-4o-mini"
      assert body.messages == [%{"role" => "user", "content" => "hello"}]
      assert body.stream == true
      assert body.stream_options == %{include_usage: true}
      assert body.max_tokens == 32
    end
  end

  describe "decode_stream_chunk/2" do
    test "keeps content chunks as strings and emits final usage distinctly" do
      chunk = """
      data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}

      data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}

      data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":5,\"total_tokens\":12}}

      data: [DONE]
      """

      assert {events, true, true} = OpenAI.decode_stream_chunk(chunk)

      assert events == [
               "Hel",
               "lo",
               {:usage, %{prompt_tokens: 7, completion_tokens: 5, total_tokens: 12}}
             ]
    end

    test "surfaces prompt_tokens_details.cached_tokens in the final usage event" do
      # OpenAI-compatible providers (OpenAI, z.ai, Kimi, DeepSeek) report
      # prompt-cache hits here; cached_tokens is a subset of prompt_tokens.
      chunk = """
      data: {\"choices\":[],\"usage\":{\"prompt_tokens\":8437,\"completion_tokens\":28,\"total_tokens\":8465,\"prompt_tokens_details\":{\"cached_tokens\":8384}}}

      data: [DONE]
      """

      assert {events, true, true} = OpenAI.decode_stream_chunk(chunk)

      assert events == [
               {:usage,
                %{
                  prompt_tokens: 8437,
                  completion_tokens: 28,
                  total_tokens: 8465,
                  cached_tokens: 8384
                }}
             ]
    end

    test "usage without prompt_tokens_details omits cached_tokens" do
      chunk = """
      data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":5,\"total_tokens\":12}}

      data: [DONE]
      """

      assert {events, true, true} = OpenAI.decode_stream_chunk(chunk)

      assert events == [
               {:usage, %{prompt_tokens: 7, completion_tokens: 5, total_tokens: 12}}
             ]
    end

    test "emits empty usage when the stream ends without provider usage" do
      chunk = """
      data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}

      data: [DONE]
      """
      assert {["Hi", {:usage, %{}}], true, false} = OpenAI.decode_stream_chunk(chunk)
    end

    test "does not duplicate usage when done arrives after a prior usage chunk" do
      assert {[], true, true} = OpenAI.decode_stream_chunk("data: [DONE]", true)
    end

    test "surfaces provider errors distinctly" do
      chunk = """
      data: {\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit\"}}
      """

      assert {[{:error, %Error{} = error}], false, false} = OpenAI.decode_stream_chunk(chunk)
      assert error.type == :provider_error
      assert error.message == "rate limited"
      assert error.provider == :openai
    end
  end

  describe "send/2 with response_format (local stub server)" do
    @schema %{
      "title" => "Person record",
      "type" => "object",
      "properties" => %{"name" => %{"type" => "string"}},
      "required" => ["name"],
      "additionalProperties" => false
    }

    test "sends the json_schema wire format and decodes the reply into structured" do
      url = start_stub([{200, completion(~s({"name":"Ada"}))}])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert_receive {:stub_request, body}

      assert body["response_format"] == %{
               "type" => "json_schema",
               "json_schema" => %{
                 "name" => "Person_record",
                 "schema" => @schema,
                 "strict" => true
               }
             }

      assert body["messages"] == [%{"role" => "user", "content" => "who?"}]
      assert response.content == ~s({"name":"Ada"})
      assert response.structured == %{"name" => "Ada"}
      assert response.metadata.response_format_mode == :json_schema
    end

    test "honours an explicit schema name and strict flag" do
      url = start_stub([{200, completion(~s({"name":"Ada"}))}])
      format = {:json_schema, @schema, name: "person", strict: false}

      assert {:ok, _} = OpenAI.send("who?", stub_opts(url, response_format: format))
      assert_receive {:stub_request, body}
      assert body["response_format"]["json_schema"]["name"] == "person"
      assert body["response_format"]["json_schema"]["strict"] == false
    end

    test "decodes a reply wrapped in a ```json fence" do
      url = start_stub([{200, completion("```json\n{\"name\": \"Ada\"}\n```")}])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert response.structured == %{"name" => "Ada"}
    end

    test "leaves structured nil when the reply is not JSON" do
      url = start_stub([{200, completion("I cannot answer that.")}])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert response.structured == nil
      assert response.content == "I cannot answer that."
    end

    test "falls back to json_object with the schema in a system message on a 400" do
      url =
        start_stub([
          {400, rejection("response_format json_schema is not supported by this model")},
          {200, completion(~s({"name":"Ada"}))}
        ])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert_receive {:stub_request, first}
      assert first["response_format"]["type"] == "json_schema"

      assert_receive {:stub_request, second}
      assert second["response_format"] == %{"type" => "json_object"}
      assert [%{"role" => "system", "content" => system}, user] = second["messages"]
      assert system =~ "JSON Schema"
      assert system =~ Jason.encode!(@schema)
      assert user == %{"role" => "user", "content" => "who?"}

      assert response.structured == %{"name" => "Ada"}
      assert response.metadata.response_format_mode == :json_object
    end

    test "falls back to the prompt only when json_object is rejected too, then stops" do
      url =
        start_stub([
          {400, rejection("json_schema unsupported")},
          {400, rejection("response_format is not supported")},
          {200, completion("```json\n{\"name\":\"Ada\"}\n```")}
        ])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert_receive {:stub_request, _first}
      assert_receive {:stub_request, _second}
      assert_receive {:stub_request, third}
      refute Map.has_key?(third, "response_format")
      assert [%{"role" => "system"}, %{"role" => "user"}] = third["messages"]

      assert response.structured == %{"name" => "Ada"}
      assert response.metadata.response_format_mode == :prompt
    end

    test "never retries more than the three modes" do
      url =
        start_stub([
          {400, rejection("json_schema unsupported")},
          {400, rejection("response_format unsupported")},
          {400, rejection("response_format unsupported")}
        ])

      assert {:error, %Error{type: :provider_error, message: "API error 400:" <> _}} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      for _ <- 1..3, do: assert_receive({:stub_request, _})
      refute_receive {:stub_request, _}, 100
    end

    test "does not degrade on a 400 unrelated to the response format" do
      url = start_stub([{400, rejection("model 'nope' does not exist")}])

      assert {:error, %Error{message: message}} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert message =~ "does not exist"
      assert_receive {:stub_request, _}
      refute_receive {:stub_request, _}, 100
    end

    test "does not degrade on a 400 about another schema (a tool's)" do
      url =
        start_stub([
          {400, rejection("Invalid schema for function 'lookup': 'items' is required")}
        ])

      assert {:error, %Error{message: message}} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert message =~ "Invalid schema for function"
      assert_receive {:stub_request, _}
      refute_receive {:stub_request, _}, 100
    end

    test "does not degrade on a 400 that only says \"unstructured\"" do
      url = start_stub([{400, rejection("unstructured content blocks are not allowed here")}])

      assert {:error, %Error{message: message}} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert message =~ "unstructured"
      assert_receive {:stub_request, _}
      refute_receive {:stub_request, _}, 100
    end

    test "degrades on a 400 that names structured output" do
      url =
        start_stub([
          {400, rejection("This model does not support structured output")},
          {200, completion(~s({"name":"Ada"}))}
        ])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert response.metadata.response_format_mode == :json_object
    end

    test "degrades when only the error's param names the response format" do
      url =
        start_stub([
          {400,
           %{"error" => %{"message" => "Unsupported value", "param" => "response_format.type"}}},
          {200, completion(~s({"name":"Ada"}))}
        ])

      assert {:ok, response} =
               OpenAI.send("who?", stub_opts(url, response_format: {:json_schema, @schema}))

      assert response.metadata.response_format_mode == :json_object
    end

    test "a non-map schema is requested as plain JSON, with a warning" do
      :persistent_term.erase({OpenAI, :non_map_schema_warned})
      url = start_stub([{200, completion(~s({"name":"Ada"}))}])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, response} =
                   OpenAI.send(
                     "who?",
                     stub_opts(url, response_format: {:json_schema, SomeModule})
                   )

          assert response.structured == %{"name" => "Ada"}
        end)

      assert log =~ "needs a JSON Schema map"
      assert_receive {:stub_request, body}
      assert body["response_format"] == %{"type" => "json_object"}
    end

    test ":json sends json_object and decodes the reply" do
      url = start_stub([{200, completion(~s({"ok":true}))}])

      assert {:ok, response} = OpenAI.send("status?", stub_opts(url, response_format: :json))
      assert_receive {:stub_request, body}
      assert body["response_format"] == %{"type" => "json_object"}
      assert [%{"role" => "system"}, %{"role" => "user"}] = body["messages"]
      assert response.structured == %{"ok" => true}
    end

    test "without response_format the request body and response are unchanged" do
      url = start_stub([{200, completion(~s({"name":"Ada"}))}])

      assert {:ok, response} = OpenAI.send("who?", stub_opts(url, max_tokens: 16))
      assert_receive {:stub_request, body}

      assert body == %{
               "model" => "gpt-4o-mini",
               "messages" => [%{"role" => "user", "content" => "who?"}],
               "max_tokens" => 16
             }

      assert response.structured == nil
      refute Map.has_key?(response.metadata, :response_format_mode)
    end
  end

  defp stub_opts(url, extra) do
    [base_url: url, api_key: "test-key", model: "gpt-4o-mini", timeout: 5_000] ++ extra
  end

  defp completion(content) do
    %{
      "choices" => [
        %{"message" => %{"role" => "assistant", "content" => content}, "finish_reason" => "stop"}
      ],
      "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 4, "total_tokens" => 7}
    }
  end

  defp rejection(message),
    do: %{"error" => %{"message" => message, "type" => "invalid_request_error"}}

  # A minimal HTTP/1.1 server on an ephemeral port: answers each connection
  # with the next scripted {status, json_body} and reports the decoded
  # request body to the test process.
  defp start_stub(responses) do
    test_pid = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    server = spawn(fn -> serve(listen, responses, test_pid) end)
    :ok = :gen_tcp.controlling_process(listen, server)
    on_exit(fn -> Process.exit(server, :kill) end)
    "http://127.0.0.1:#{port}/v1"
  end

  defp serve(listen, [], _test_pid), do: :gen_tcp.close(listen)

  defp serve(listen, [{status, reply} | rest], test_pid) do
    {:ok, socket} = :gen_tcp.accept(listen, 5_000)
    {head, body} = recv_head(socket, "")

    length =
      case Regex.run(~r/^content-length:\s*(\d+)/im, head) do
        [_, n] -> String.to_integer(n)
        nil -> 0
      end

    request_body = recv_body(socket, body, length)
    send(test_pid, {:stub_request, Jason.decode!(request_body)})

    payload = Jason.encode!(reply)

    :gen_tcp.send(
      socket,
      "HTTP/1.1 #{status} Stub\r\ncontent-type: application/json\r\n" <>
        "content-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n" <> payload
    )

    :gen_tcp.close(socket)
    serve(listen, rest, test_pid)
  end

  defp recv_head(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, body] ->
        {head, body}

      [_] ->
        {:ok, chunk} = :gen_tcp.recv(socket, 0, 5_000)
        recv_head(socket, acc <> chunk)
    end
  end

  defp recv_body(_socket, body, length) when byte_size(body) >= length, do: body

  defp recv_body(socket, body, length) do
    {:ok, chunk} = :gen_tcp.recv(socket, 0, 5_000)
    recv_body(socket, body <> chunk, length)
  end
end
