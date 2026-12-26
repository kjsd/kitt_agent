defmodule KittAgent.Voice.VoiceprintClient do
  @moduledoc """
  Low-latency HTTP client for the external ONNX neural speaker-embedding service
  (`default: http://nina.local:8001/v1/audio/embeddings`, 256-dim WeSpeaker ResNet34-LM).

  Designed so `kitt_agent` stays 100% pure Elixir (preserving lightweight Alpine multi-arch builds)
  and NEVER stalls voice turns when the speaker-embedding server is offline:
  - Fast 300ms connect / 600ms receive timeout.
  - Automatic 15-second circuit breaker on connection error so offline fallback costs `0ms`.
  """

  require Logger
  alias KittAgent.Configs
  alias KittAgent.Datasets.SpeakerProfile

  @default_url "http://nina.local:8001/v1/audio/embeddings"
  @connect_timeout_ms 800
  @receive_timeout_ms 1_500
  @circuit_cooldown_ms 15_000
  @target_dim SpeakerProfile.voiceprint_dimensions()

  def default_url, do: @default_url

  def voiceprint_url do
    case Configs.get_config("voiceprint_url") do
      u when is_binary(u) and u != "" ->
        String.trim(u)

      _ ->
        Application.get_env(:kitt_agent, :voiceprint_url) || @default_url
    end
  end

  @doc """
  Extracts a 256-dim L2-normalized speaker embedding vector from an audio binary or `%Plug.Upload{}`.
  Returns `{:ok, [float()]}` or `{:error, reason}`.
  """
  def embed_audio(audio_source, opts \\ [])

  def embed_audio(%{path: path, filename: filename}, opts) when is_binary(path) do
    case File.read(path) do
      {:ok, bin} -> embed_audio(bin, Keyword.put_new(opts, :filename, filename || "speech.wav"))
      {:error, reason} -> {:error, reason}
    end
  end

  def embed_audio(audio_binary, opts) when is_binary(audio_binary) do
    cond do
      byte_size(audio_binary) < 512 ->
        {:error, :audio_too_short}

      is_function(opts[:embedder], 1) ->
        case opts[:embedder].(audio_binary) do
          {:ok, vec} when is_list(vec) -> normalize_and_validate_vector(vec)
          other -> other
        end

      not enabled?(opts) ->
        {:error, :voiceprint_disabled}

      circuit_open?(opts) ->
        {:error, :circuit_open}

      true ->
        do_remote_embed(audio_binary, opts)
    end
  end

  def embed_audio(_, _), do: {:error, :invalid_audio}

  @doc """
  Resets the circuit breaker (useful in tests or when settings change).
  """
  def reset_circuit do
    :persistent_term.put({__MODULE__, :circuit_open_until_ms}, :closed)
    :ok
  end

  @doc """
  Checks connectivity against the Voiceprint microservice `/health` endpoint.
  """
  def check_connection(url \\ nil, opts \\ []) do
    raw = String.trim(to_string(url || voiceprint_url()))

    if raw in ["", "off", "disabled"] do
      {:error, "Voiceprint URL is empty or disabled"}
    else
      health_url = derive_health_url(raw)
      req_opts = Keyword.get(opts, :req_options, [])

      base_opts =
        [receive_timeout: 3_000, retry: false] ++
          if(Keyword.has_key?(req_opts, :plug),
            do: [],
            else: [connect_options: [timeout: 1_500]]
          )

      case Req.get(health_url, Keyword.merge(base_opts, req_opts)) do
        {:ok, %{status: 200, body: %{"status" => "ok"} = body}} ->
          reset_circuit()
          model = body["model"] || "voiceprint"
          dims = body["dimensions"] || @target_dim
          {:ok, "Connected (#{model}, #{dims}d)"}

        {:ok, %{status: status}} ->
          {:error, "HTTP #{status} from #{health_url}"}

        {:error, reason} ->
          {:error, "Unreachable (#{inspect(reason)}) — using Acoustic F0 + Style fallback"}
      end
    end
  end

  defp derive_health_url(raw_url) do
    uri = URI.parse(raw_url)
    %{uri | path: "/health", query: nil} |> URI.to_string()
  end

  def enabled?(opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, val} ->
        val == true

      :error ->
        cond do
          Keyword.has_key?(opts, :req_options) or Keyword.has_key?(opts, :url) ->
            true

          Application.get_env(:kitt_agent, :voiceprint_enabled) != nil ->
            Application.get_env(:kitt_agent, :voiceprint_enabled) == true

          true ->
            # Follow talk background feature toggle so unit tests without mocks don't hit LAN
            Application.get_env(:kitt_agent, KittAgent.Requests, [])
            |> Keyword.get(:talk, [])
            |> Keyword.get(:enable_summarizer, true)
        end
    end
  end

  @doc """
  L2-normalizes a float vector and validates target dimensionality (`256`).
  """
  def normalize_and_validate_vector(vec) when is_list(vec) do
    floats =
      Enum.map(vec, fn
        x when is_float(x) -> x
        x when is_integer(x) -> x * 1.0
        _ -> 0.0
      end)

    len = length(floats)

    cond do
      len == 0 ->
        {:error, :empty_vector}

      len != @target_dim ->
        {:error, {:unexpected_dimensions, len, @target_dim}}

      true ->
        norm_sq = Enum.reduce(floats, 0.0, fn x, acc -> acc + x * x end)

        if norm_sq < 1.0e-9 do
          {:error, :zero_norm_vector}
        else
          inv_norm = 1.0 / :math.sqrt(norm_sq)
          {:ok, Enum.map(floats, &(&1 * inv_norm))}
        end
    end
  end

  defp do_remote_embed(audio_binary, opts) do
    url = Keyword.get_lazy(opts, :url, &voiceprint_url/0)
    req_opts = Keyword.get(opts, :req_options, [])
    filename = Keyword.get(opts, :filename, "speech.wav")

    if url in [nil, "", "off", "disabled"] do
      {:error, :voiceprint_disabled}
    else
      multipart =
        Multipart.new()
        |> Multipart.add_part(
          Multipart.Part.file_content_field(
            filename,
            audio_binary,
            "file",
            [],
            filename: filename,
            content_type: "audio/wav"
          )
        )

      content_type = Multipart.content_type(multipart, "multipart/form-data")
      body = Multipart.body_binary(multipart)

      connect_opts =
        if Keyword.has_key?(req_opts, :plug) do
          []
        else
          [connect_options: [timeout: Keyword.get(opts, :connect_timeout, @connect_timeout_ms)]]
        end

      base_opts =
        [
          body: body,
          headers: [{"Content-Type", content_type}],
          receive_timeout: Keyword.get(opts, :receive_timeout, @receive_timeout_ms),
          retry: false
        ] ++ connect_opts

      try do
        case Req.post(url, Keyword.merge(base_opts, req_opts)) do
          {:ok, %{status: 200, body: %{"embedding" => vec}}} when is_list(vec) ->
            reset_circuit()
            normalize_and_validate_vector(vec)

          {:ok, %{status: status, body: resp_body}} ->
            Logger.debug("🎙️ Voiceprint server HTTP #{status}: #{inspect(resp_body)}")
            {:error, {:http_error, status}}

          {:error, reason} ->
            trip_circuit()

            Logger.debug(
              "🎙️ Voiceprint server unreachable (falling back to F0+style): #{inspect(reason)}"
            )

            {:error, reason}
        end
      rescue
        e ->
          trip_circuit()

          Logger.debug("🎙️ Voiceprint server error (falling back to F0+style): #{inspect(e)}")

          {:error, e}
      end
    end
  end

  def circuit_open?(opts \\ []) do
    if Keyword.get(opts, :bypass_circuit, false) or Keyword.has_key?(opts, :req_options) do
      false
    else
      case :persistent_term.get({__MODULE__, :circuit_open_until_ms}, :closed) do
        until_ms when is_integer(until_ms) -> System.monotonic_time(:millisecond) < until_ms
        _ -> false
      end
    end
  end

  defp trip_circuit do
    until_ms = System.monotonic_time(:millisecond) + @circuit_cooldown_ms
    :persistent_term.put({__MODULE__, :circuit_open_until_ms}, until_ms)
  end
end
