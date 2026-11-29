defmodule KittAgent.Requests.Embeddings do
  @moduledoc """
  OpenAI-compatible Embeddings client backed by OpenRouter (`/api/v1/embeddings`).

  Reuses the existing OpenRouter API key (`Configs.get_config("api_key")` / `OPENROUTER_KEY`)
  and outputs 1536-dimensional float vectors (defaulting to `openai/text-embedding-3-small`).
  When no API key is configured or in test mode without a mock embedder, returns
  `{:error, :embeddings_unavailable}` immediately so `KittAgent.Memories.Recall` falls back
  cleanly to local `pg_trgm` + `subject_name` lexical recall.
  """

  require Logger
  alias KittAgent.Configs

  @default_embeddings_url "https://openrouter.ai/api/v1/embeddings"
  @default_model "openai/text-embedding-3-small"
  @target_dimensions 1536
  @receive_timeout 15_000

  def default_model, do: @default_model
  def dimensions, do: @target_dimensions

  @doc """
  Generates a 1536-dim embedding vector for `text`.
  """
  def embed_text(text, opts \\ [])

  def embed_text(text, opts) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" ->
        {:error, :empty_text}

      is_function(opts[:embedder], 1) ->
        opts[:embedder].(trimmed)

      not embeddings_enabled?(opts) ->
        {:error, :embeddings_disabled}

      true ->
        do_remote_embed(trimmed, opts)
    end
  end

  def embed_text(_, _), do: {:error, :invalid_text}

  def embeddings_enabled?(opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, val} ->
        val == true

      :error ->
        Application.get_env(:kitt_agent, KittAgent.Requests, [])
        |> Keyword.get(:talk, [])
        |> Keyword.get(:enable_summarizer, true)
    end
  end

  def resolve_embeddings_url(chat_url \\ nil) do
    raw =
      chat_url ||
        Configs.get_config("api_url") ||
        Application.get_env(:kitt_agent, :api_urls)[:openrouter] ||
        ""

    cond do
      raw == "" ->
        @default_embeddings_url

      String.ends_with?(raw, "/chat/completions") ->
        String.replace_suffix(raw, "/chat/completions", "/embeddings")

      String.ends_with?(raw, "/embeddings") ->
        raw

      true ->
        @default_embeddings_url
    end
  end

  defp do_remote_embed(text, opts) do
    api_key =
      Keyword.get_lazy(opts, :api_key, fn ->
        Configs.get_config("api_key") ||
          (Application.get_env(:kitt_agent, :keys) || [])[:openrouter]
      end)

    if is_nil(api_key) or String.trim(api_key) == "" do
      {:error, :no_api_key}
    else
      model =
        case Configs.get_config("embedding_model") do
          m when is_binary(m) and m != "" -> String.trim(m)
          _ -> @default_model
        end

      url = Keyword.get_lazy(opts, :url, fn -> resolve_embeddings_url() end)
      send_dims? = not :persistent_term.get({__MODULE__, :no_dimensions, model}, false)

      payload =
        %{model: model, input: text, encoding_format: "float"}
        |> then(fn map ->
          if send_dims?, do: Map.put(map, :dimensions, @target_dimensions), else: map
        end)

      headers = [
        {"Authorization", "Bearer #{api_key}"},
        {"HTTP-Referer", "https://www.kandj.org"},
        {"X-Title", "KJSD"}
      ]

      req_opts =
        Keyword.merge(
          [json: payload, headers: headers, receive_timeout: @receive_timeout, retry: false],
          Keyword.get(opts, :req_options, [])
        )

      case Req.post(url, req_opts) do
        {:ok, %{status: 200, body: %{"data" => [%{"embedding" => values} | _]}}}
        when is_list(values) and length(values) == @target_dimensions ->
          {:ok, values}

        {:ok, %{status: 200, body: %{"data" => [%{"embedding" => values} | _]}}}
        when is_list(values) ->
          {:error, {:dimension_mismatch, length(values)}}

        {:ok, %{status: status}} when status in [400, 422] and send_dims? ->
          :persistent_term.put({__MODULE__, :no_dimensions, model}, true)
          do_remote_embed(text, opts)

        {:ok, resp} ->
          Logger.warning("⚠️ Embeddings API returned #{resp.status}: #{inspect(resp.body)}")
          {:error, {:http_status, resp.status}}

        {:error, reason} ->
          Logger.warning("⚠️ Embeddings API transport error: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end
end
