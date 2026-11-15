defmodule LlmCore.Structured.JsonMode do
  @moduledoc """
  Helpers for working with providers that support JSON-mode outputs.

  The helpers exposed here are intentionally lightweight so they can be used
  from providers, pipelines, and tests without introducing new dependencies.
  """

  alias LlmCore.LLM.Response

  @type decoded :: map() | list()

  @doc """
  Decodes the response content into a map/list.

  When the content is already a map or list (for example, the provider returns
  parsed JSON), it is returned as-is. Content wrapped in a Markdown code fence
  (` ```json ... ``` ` or a bare ` ``` ... ``` `), as many models return it, is
  decoded from inside the fence. If decoding still fails, the error is that of
  the content as received.
  """
  @spec decode(Response.t() | binary() | decoded()) :: {:ok, decoded()} | {:error, term()}
  def decode(%Response{content: content}), do: decode(content)

  def decode(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, decoded} ->
        {:ok, decoded}

      {:error, reason} ->
        with {:ok, inner} <- strip_code_fence(content),
             {:ok, decoded} <- Jason.decode(inner) do
          {:ok, decoded}
        else
          _ -> {:error, {:invalid_json, reason}}
        end
    end
  end

  def decode(content) when is_map(content) or is_list(content), do: {:ok, content}
  def decode(_), do: {:error, :missing_content}

  @fence ~r/\A\s*```[A-Za-z0-9_-]*[ \t]*\r?\n?(.*?)\r?\n?[ \t]*```\s*\z/s

  defp strip_code_fence(content) do
    case Regex.run(@fence, content, capture: :all_but_first) do
      [inner] -> {:ok, inner}
      nil -> :error
    end
  end

  @doc """
  Ensures the options passed to a provider request include JSON formatting.

  Providers that already set `:format` or `:response_format` are left untouched.
  """
  @spec enforce(keyword()) :: keyword()
  def enforce(opts) when is_list(opts) do
    format = Keyword.get(opts, :format) || Keyword.get(opts, :response_format)

    if format in [:json, "json", :json_schema] do
      opts
    else
      Keyword.put(opts, :format, "json")
    end
  end
end
