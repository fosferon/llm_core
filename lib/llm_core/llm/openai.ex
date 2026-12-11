defmodule LlmCore.LLM.OpenAI do
  @moduledoc """
  OpenAI-compatible API provider implementing the Provider behaviour.

  Works with OpenAI, OpenRouter, Together, Groq, local vLLM — any endpoint
  that speaks the OpenAI chat completions format.

  ## Configuration

  Defaults to OpenAI. Override per-call via opts or globally via app config:

      # Per-call
      OpenAI.send(prompt, base_url: "https://openrouter.ai/api/v1",
                          api_key: System.get_env("OPENROUTER_API_KEY"),
                          model: "anthropic/claude-sonnet-4-20250514")

      # Global (application config)
      config :llm_core, :openai_base_url, "https://openrouter.ai/api/v1"
      config :llm_core, :openai_api_key, System.get_env("OPENROUTER_API_KEY")

  ## Auth Resolution Order

  1. `opts[:api_key]` (per-call)
  2. `Application.get_env(:llm_core, :openai_api_key)`
  3. the credential `OPENAI_API_KEY`, through `LlmCore.Credentials.lookup/1` (the OS environment
     by default; see `LlmCore.Credentials` for a host-supplied resolver)

  ## URL Resolution Order

  1. `opts[:base_url]` (per-call)
  2. `Application.get_env(:llm_core, :openai_base_url)`
  3. `"https://api.openai.com/v1"` (default)
  """
  @behaviour LlmCore.LLM.Provider

  alias LlmCore.LLM.{Response, Error, Messages}
  alias LlmCore.Structured.JsonMode
  alias LlmCore.Tool.Codec
  require Logger

  import Kernel, except: [send: 2]

  @default_timeout 60_000
  @default_base_url "https://api.openai.com/v1"
  @completions_path "/chat/completions"
  @type stream_event :: String.t() | {:usage, map()} | {:error, Error.t()}

  @doc """
  Checks if an OpenAI-compatible API key is configured.
  """
  @impl true
  @spec available?() :: boolean()
  def available? do
    api_key() not in [nil, ""]
  end

  @doc """
  Checks availability using the TOML-resolved auth config.

  When a provider alias (e.g. zai) reuses this module with a different
  `api_key_env`, this callback checks the correct env var instead of
  the hardcoded `OPENAI_API_KEY` default.
  """
  @impl true
  @spec available?(map()) :: boolean()
  def available?(%{"api_key_env" => env} = auth) when is_binary(env) do
    if auth["api_key_present"] == true do
      true
    else
      api_key() not in [nil, ""]
    end
  end

  def available?(_auth), do: available?()

  @doc """
  Returns the OpenAI capability map including streaming, structured output,
  tool use, vision, and supported models.
  """
  @impl true
  @spec capabilities() :: LlmCore.LLM.Provider.capabilities()
  def capabilities do
    %{
      streaming: true,
      structured_output: true,
      tool_use: true,
      vision: true,
      models: ["gpt-4o", "gpt-4-turbo", "gpt-3.5-turbo"],
      max_context: 128_000
    }
  end

  @doc """
  Returns `:api` — OpenAI is a cloud API provider.
  """
  @impl true
  @spec provider_type() :: :api
  def provider_type, do: :api

  @doc """
  Sends a prompt to the OpenAI-compatible chat completions endpoint.

  When `opts[:tools]` contains a list of `LlmToolkit.Tool` structs, tool
  definitions are encoded into the request body. If the model responds
  with `finish_reason: "tool_calls"`, the returned `Response.tool_calls`
  will contain decoded `LlmToolkit.Tool.Call` structs.

  `opts[:response_format]` requests structured output:

    * `{:json_schema, schema}` or `{:json_schema, schema, name: ..., strict: ...}` is sent as
      `response_format: %{type: "json_schema", json_schema: %{name, schema, strict}}` (`strict`
      defaults to `true`; the name defaults to the schema's `title`, else `"structured_output"`)
    * `:json` (or `:json_object`) is sent as `response_format: %{type: "json_object"}`
    * a `{:json_schema, schema}` whose schema is not a map (a module, say) cannot be sent; it is
      requested as `:json`, with a warning logged once

  If the endpoint answers 400 rejecting that format (its error message or `param` names the
  response format, JSON schema/object or structured output), the call is retried once with
  `json_object` and the schema in a system message, and if that is rejected too, once more with
  the instruction in the prompt only. The reply content is decoded (a surrounding Markdown code fence is tolerated)
  into `Response.structured`, which is `nil` if it is not valid JSON;
  `Response.metadata.response_format_mode` records the mode that answered. Calls without
  `:response_format` are unchanged.
  """
  @impl true
  @spec send(LlmCore.LLM.Provider.prompt(), keyword()) ::
          {:ok, LlmCore.LLM.Response.t()} | {:error, LlmCore.LLM.Error.t()}
  def send(prompt, opts \\ []) do
    key = resolve_api_key(opts)

    if key in [nil, ""] do
      {:error,
       Error.new(:authentication,
         message: "No API key set (OPENAI_API_KEY or opts[:api_key])",
         provider: :openai
       )}
    else
      do_send(prompt, opts, key)
    end
  end

  defp do_send(prompt, opts, key) do
    model = Keyword.get(opts, :model, "gpt-4o")
    messages = Messages.normalize_chat(prompt)

    req_body =
      %{model: model, messages: messages}
      |> maybe_put(:max_tokens, opts[:max_tokens])
      |> maybe_put(:temperature, opts[:temperature])
      |> maybe_put_tools(opts[:tools])

    request = %{
      url: completions_url(opts),
      timeout: Keyword.get(opts, :timeout, @default_timeout),
      headers: [
        {"Authorization", "Bearer #{key}"},
        {"Content-Type", "application/json"}
      ]
    }

    case structured_request(opts[:response_format]) do
      nil ->
        with {:ok, body} <- post_completion(request, req_body) do
          build_ok_response(body, model)
        end

      structured ->
        send_structured(request, req_body, structured, model)
    end
  end

  defp post_completion(request, req_body) do
    case Req.post(request.url,
           json: req_body,
           headers: request.headers,
           receive_timeout: request.timeout,
           compressed: true
         ) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, provider_error(status, body)}

      {:error, exception} ->
        {:error, Error.new(:connection, message: Exception.message(exception), provider: :openai)}
    end
  end

  # ---------------------------------------------------------------------------
  # Structured output (response_format)
  # ---------------------------------------------------------------------------
  #
  # `{:json_schema, schema}` / `{:json_schema, schema, opts}` is sent as the
  # OpenAI `json_schema` response format; `:json` (or `:json_object`) as
  # `json_object`. Not every OpenAI-compatible endpoint accepts these, so a
  # 400 that rejects the format degrades, once per step and never in a loop:
  #
  #     json_schema -> json_object + schema in a system message -> prompt only
  #
  # Whatever mode succeeds, the reply content is decoded (tolerating a
  # Markdown code fence) into `Response.structured`.

  defp structured_request({:json_schema, schema}),
    do: structured_request({:json_schema, schema, []})

  defp structured_request({:json_schema, schema, schema_opts}) when is_map(schema) do
    %{
      schema: schema,
      name: schema_name(Keyword.get(schema_opts, :name), schema),
      strict: Keyword.get(schema_opts, :strict, true),
      modes: [:json_schema, :json_object, :prompt]
    }
  end

  # Only a JSON Schema map can be put on the wire. Any other schema (a module or
  # a keyword list, which LlmCore.Structured can still validate against) is
  # requested as plain JSON instead; say so once.
  defp structured_request({:json_schema, schema, _schema_opts}) do
    warn_non_map_schema_once(schema)
    structured_request(:json)
  end

  defp structured_request(format) when format in [:json, :json_object, "json", "json_object"],
    do: %{schema: nil, modes: [:json_object, :prompt]}

  defp structured_request(_other), do: nil

  defp send_structured(request, req_body, structured, model) do
    structured.modes
    |> Enum.with_index(1)
    |> Enum.reduce_while(nil, fn {mode, step}, _acc ->
      body = structured_body(req_body, mode, structured)
      last? = step == length(structured.modes)

      case post_completion(request, body) do
        {:ok, reply} ->
          {:halt, structured_response(reply, model, mode)}

        {:error, %Error{} = error} ->
          if not last? and format_rejected?(error) do
            Logger.debug("OpenAI-compatible endpoint rejected #{mode} response format; degrading")
            {:cont, {:error, error}}
          else
            {:halt, {:error, error}}
          end
      end
    end)
  end

  defp structured_body(req_body, :json_schema, structured) do
    Map.put(req_body, :response_format, %{
      type: "json_schema",
      json_schema: %{name: structured.name, schema: structured.schema, strict: structured.strict}
    })
  end

  defp structured_body(req_body, :json_object, structured) do
    req_body
    |> Map.put(:response_format, %{type: "json_object"})
    |> prepend_json_instruction(structured)
  end

  defp structured_body(req_body, :prompt, structured) do
    prepend_json_instruction(req_body, structured)
  end

  defp prepend_json_instruction(req_body, %{schema: nil}) do
    put_system_message(req_body, "Respond with a single JSON object and nothing else.")
  end

  defp prepend_json_instruction(req_body, %{schema: schema}) do
    put_system_message(
      req_body,
      "Respond with a single JSON object and nothing else. " <>
        "It must conform to this JSON Schema:\n" <> Jason.encode!(schema)
    )
  end

  defp put_system_message(req_body, text) do
    Map.update!(req_body, :messages, &[%{"role" => "system", "content" => text} | &1])
  end

  # A 400 whose error message or `param` names the response format (or
  # structured output) means the endpoint does not support that mode. Any
  # other error, including a 400 about some other schema (a tool's, say), is
  # returned as is.
  @format_rejection ~r/response[_ ]?format|json[_ ]?schema|json[_ ]?object|structured[ _]output/i

  defp format_rejected?(%Error{message: "API error 400:" <> _, details: details}) do
    details
    |> rejection_fields()
    |> Enum.any?(&(is_binary(&1) and Regex.match?(@format_rejection, &1)))
  end

  defp format_rejected?(_error), do: false

  defp rejection_fields(%{"error" => %{} = error}), do: [error["message"], error["param"]]
  defp rejection_fields(%{"error" => message}) when is_binary(message), do: [message]
  defp rejection_fields(%{} = body), do: [body["message"], body["param"]]
  defp rejection_fields(body) when is_binary(body), do: [body]
  defp rejection_fields(_body), do: []

  defp structured_response(reply, model, mode) do
    {:ok, response} = build_ok_response(reply, model)

    structured =
      case JsonMode.decode(response.content) do
        {:ok, decoded} -> decoded
        {:error, _reason} -> nil
      end

    metadata = Map.put(response.metadata || %{}, :response_format_mode, mode)
    {:ok, %{response | structured: structured, metadata: metadata}}
  end

  defp warn_non_map_schema_once(schema) do
    key = {__MODULE__, :non_map_schema_warned}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "LlmCore.LLM.OpenAI: response_format {:json_schema, schema} needs a JSON Schema map to send " <>
          "the schema; got #{inspect(schema, limit: 5)}. Requesting plain JSON (json_object) instead. " <>
          "Logged once."
      )
    end
  end

  # OpenAI requires the schema name to match ^[a-zA-Z0-9_-]{1,64}$.
  defp schema_name(name, _schema) when is_binary(name) and name != "", do: sanitize_name(name)
  defp schema_name(_name, %{"title" => title}) when is_binary(title), do: sanitize_name(title)
  defp schema_name(_name, %{title: title}) when is_binary(title), do: sanitize_name(title)
  defp schema_name(_name, _schema), do: "structured_output"

  defp sanitize_name(name) do
    case name |> String.replace(~r/[^A-Za-z0-9_-]+/, "_") |> String.slice(0, 64) do
      "" -> "structured_output"
      sanitized -> sanitized
    end
  end

  @spec build_ok_response(map(), String.t()) :: {:ok, Response.t()}
  defp build_ok_response(body, model) do
    content = get_in(body, ["choices", Access.at(0), "message", "content"])
    finish_reason = get_in(body, ["choices", Access.at(0), "finish_reason"])

    usage = usage_from_openai(body["usage"])

    tool_calls =
      if finish_reason == "tool_calls" do
        Codec.decode_tool_calls(body, :openai)
      else
        nil
      end

    {:ok,
     Response.new(
       content: content,
       provider: :openai,
       model: model,
       usage: usage,
       tool_calls: tool_calls,
       raw: body,
       metadata: %{finish_reason: finish_reason}
     )}
  end

  @doc """
  Streams a response from the OpenAI-compatible chat completions endpoint.
  """
  @impl true
  @spec stream(LlmCore.LLM.Provider.prompt(), keyword()) ::
          {:ok, Enumerable.t()} | {:error, LlmCore.LLM.Error.t()}
  def stream(prompt, opts \\ []) do
    key = resolve_api_key(opts)

    if key in [nil, ""] do
      {:error, Error.new(:authentication, message: "No API key set", provider: :openai)}
    else
      do_stream(prompt, opts, key)
    end
  end

  defp do_stream(prompt, opts, key) do
    url = completions_url(opts)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    req_body = build_stream_body(prompt, opts)

    headers = [
      {"Authorization", "Bearer #{key}"},
      {"Content-Type", "application/json"}
    ]

    Stream.resource(
      fn -> start_streaming_request(url, req_body, headers, timeout) end,
      fn
        {:req_pid, ref, usage_seen?} -> receive_chunks(ref, usage_seen?)
        {:stream_error, error} -> {[{:error, error}], :done}
        :done -> {:halt, :done}
      end,
      fn _ -> :ok end
    )
    |> then(&{:ok, &1})
  end

  # ---------------------------------------------------------------------------
  # Resolution helpers
  # ---------------------------------------------------------------------------

  defp resolve_api_key(opts) do
    opts[:api_key] || api_key()
  end

  defp api_key do
    Application.get_env(:llm_core, :openai_api_key) ||
      LlmCore.Credentials.lookup("OPENAI_API_KEY")
  end

  defp completions_url(opts) do
    base =
      opts[:base_url] ||
        Application.get_env(:llm_core, :openai_base_url, @default_base_url)

    String.trim_trailing(base, "/") <> @completions_path
  end

  defp error_message(%{"error" => %{"message" => msg}}), do: msg
  defp error_message(body) when is_map(body), do: inspect(body)
  defp error_message(body), do: to_string(body)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp usage_from_openai(%{"prompt_tokens" => prompt, "completion_tokens" => completion} = usage) do
    total = Map.get(usage, "total_tokens", prompt + completion)

    %{
      prompt_tokens: prompt,
      completion_tokens: completion,
      total_tokens: total
    }
    |> maybe_put_cached_tokens(usage)
  end

  defp usage_from_openai(%{"total_tokens" => total}) do
    %{total_tokens: total}
  end

  defp usage_from_openai(_), do: %{}

  # OpenAI-compatible providers report prompt-cache hits in
  # usage.prompt_tokens_details.cached_tokens (OpenAI, z.ai, Kimi, DeepSeek...).
  # cached_tokens is a subset of prompt_tokens, already billed by the provider
  # at its (much lower) cached rate — surfaced so callers can measure hit rates
  # and true input cost instead of re-billing cache at full price (gc_daemon#3).
  defp maybe_put_cached_tokens(acc, %{"prompt_tokens_details" => %{"cached_tokens" => cached}})
       when is_integer(cached),
       do: Map.put(acc, :cached_tokens, cached)

  defp maybe_put_cached_tokens(acc, _usage), do: acc

  @spec maybe_put_tools(map(), [LlmToolkit.Tool.t()] | nil) :: map()
  defp maybe_put_tools(body, nil), do: body
  defp maybe_put_tools(body, []), do: body

  defp maybe_put_tools(body, tools) when is_list(tools) do
    Map.put(body, :tools, Codec.encode_definitions(tools, :openai))
  end

  # ---------------------------------------------------------------------------
  # Streaming internals
  # ---------------------------------------------------------------------------

  @doc false
  @spec build_stream_body(LlmCore.LLM.Provider.prompt(), keyword()) :: map()
  def build_stream_body(prompt, opts \\ []) do
    model = Keyword.get(opts, :model, "gpt-4o")

    %{model: model, messages: Messages.normalize_chat(prompt), stream: true}
    |> Map.put(:stream_options, %{include_usage: true})
    |> maybe_put(:max_tokens, opts[:max_tokens])
    |> maybe_put(:temperature, opts[:temperature])
  end

  @doc false
  @spec decode_stream_chunk(String.t(), boolean()) :: {[stream_event()], boolean(), boolean()}
  def decode_stream_chunk(data, usage_seen? \\ false) when is_binary(data) do
    {events, done?, usage_seen?} =
      data
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&LlmCore.LLM.SSEParser.parse_line/1)
      |> Enum.reduce({[], false, usage_seen?}, fn
        :done, {events, _done?, usage_seen?} ->
          {events, true, usage_seen?}

        {:ok, json}, {events, done?, usage_seen?} ->
          case extract_stream_event(json) do
            nil ->
              {events, done?, usage_seen?}

            {:usage, _usage} = event ->
              {[event | events], done?, true}

            event ->
              {[event | events], done?, usage_seen?}
          end

        _other, acc ->
          acc
      end)

    events = Enum.reverse(events)
    events = if done? and not usage_seen?, do: events ++ [{:usage, %{}}], else: events

    {events, done?, usage_seen?}
  end

  defp start_streaming_request(url, body, headers, timeout) do
    ref = make_ref()
    parent = self()

    case Task.start(fn ->
           result =
             Req.post(url,
               json: body,
               headers: headers,
               receive_timeout: timeout,
               into: fn {:data, data}, {req, resp} ->
                 send(parent, {:stream_chunk, ref, data})
                 {:cont, {req, resp}}
               end
             )

           case result do
             {:ok, %Req.Response{status: status}} when status in 200..299 ->
               send(parent, {:stream_done, ref})

             {:ok, %Req.Response{status: status, body: body}} ->
               send(parent, {:stream_error, ref, provider_error(status, body)})

             {:error, exception} ->
               send(parent, {:stream_error, ref, connection_error(exception)})
           end
         end) do
      {:ok, _pid} -> {:req_pid, ref, false}
      {:error, reason} -> {:stream_error, connection_error(reason)}
    end
  end

  defp provider_error(status, body) do
    Error.new(:provider_error,
      message: "API error #{status}: #{error_message(body)}",
      provider: :openai,
      details: body
    )
  end

  defp connection_error(%_{} = exception) do
    Error.new(:connection, message: Exception.message(exception), provider: :openai)
  end

  defp connection_error(reason) do
    Error.new(:connection, message: inspect(reason), provider: :openai)
  end

  defp receive_chunks(ref, usage_seen?) do
    receive do
      {:stream_chunk, ^ref, data} ->
        {events, done?, usage_seen?} = decode_stream_chunk(data, usage_seen?)
        next = if done?, do: :done, else: {:req_pid, ref, usage_seen?}

        {events, next}

      {:stream_error, ^ref, error} ->
        {[{:error, error}], :done}

      {:stream_done, ^ref} ->
        if usage_seen? do
          {:halt, :done}
        else
          {[{:usage, %{}}], :done}
        end
    after
      @default_timeout -> {:halt, :done}
    end
  end

  defp extract_stream_event(%{"choices" => [%{"delta" => %{"content" => content}} | _]})
       when not is_nil(content),
       do: content

  defp extract_stream_event(%{"usage" => usage}) when not is_nil(usage),
    do: {:usage, usage_from_openai(usage)}

  defp extract_stream_event(%{"error" => error}),
    do:
      {:error,
       Error.new(:provider_error,
         message: error_message(%{"error" => error}),
         provider: :openai,
         details: error
       )}

  defp extract_stream_event(_), do: nil
end
