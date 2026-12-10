defmodule KittAgentWeb.KittController do
  use KittAgentWeb, :controller
  action_fallback KittAgentWeb.FallbackController

  alias KittAgent.Datasets.{Kitt, Content}
  alias KittAgent.{Kitts, Speakers}
  alias KittAgent.Talks.Queue
  alias KittAgent.Voice.{AcousticFeatures, WhisperClient}

  require Logger

  @compile_env_uploads_dir Application.compile_env(:kitt_agent, :uploads_dir)

  def index(conn, _params) do
    kitts = Kitts.all_kitts()
    json(conn, kitts)
  end

  def show(conn, %{"id" => id}) do
    kitt = Kitts.get_kitt!(id)
    json(conn, kitt)
  end

  def ws(conn, %{"id" => id} = params) do
    protocol_version =
      case params["v"] do
        "3" -> 3
        "2" -> 2
        _ -> 1
      end

    conn
    |> WebSockAdapter.upgrade(
      KittAgentWeb.TalkerSocket,
      %{kitt_id: id, protocol_version: protocol_version},
      timeout: 120_000
    )
    |> halt()
  end

  def talk(conn, %{"id" => id, "text" => user_text} = params) do
    opts =
      []
      |> maybe_put_opt(:speaker, params["speaker"])
      |> maybe_put_opt(:speaker_type, params["speaker_type"])
      |> maybe_put_opt(:speaker_kitt_id, params["speaker_kitt_id"])

    with %Kitt{} = kitt <- Kitts.get_cached_kitt(id),
         {:ok, res} <- kitt |> KittAgent.talk(user_text, opts) do
      conn
      |> json(res)
    end
  end

  defp maybe_put_opt(opts, _key, val) when val in [nil, ""], do: opts
  defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)

  def talk_audio(conn, %{"id" => id} = params) do
    case Kitts.get_cached_kitt(id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "Kitt not found"})

      %Kitt{} = kitt ->
        audio_source =
          case params do
            %{"audio" => %Plug.Upload{} = upload} ->
              upload

            %{"audio_base64" => b64} when is_binary(b64) and b64 != "" ->
              case Base.decode64(b64) do
                {:ok, binary} -> binary
                :error -> nil
              end

            _ ->
              nil
          end

        if is_nil(audio_source) do
          conn
          |> put_status(:bad_request)
          |> json(%{
            error:
              "Missing or invalid audio parameter (expected 'audio' file upload or 'audio_base64')"
          })
        else
          KittAgent.SystemActions.set_thinking(kitt.id, true)
          callers = [self() | Process.get(:"$callers", [])]

          obs_task =
            Task.async(fn ->
              Process.put(:"$callers", callers)
              Speakers.observe_audio(audio_source)
            end)

          stt_result = WhisperClient.transcribe(audio_source)

          audio_obs =
            case Task.yield(obs_task, 250) do
              {:ok, obs} ->
                obs

              _ ->
                Task.shutdown(obs_task, :brutal_kill)

                if is_binary(audio_source) do
                  AcousticFeatures.analyze_binary(audio_source) |> Map.put(:voiceprint, nil)
                else
                  Speakers.empty_audio_obs()
                end
            end

          case stt_result do
            {:ok, ""} ->
              KittAgent.SystemActions.set_thinking(kitt.id, false)
              Logger.debug("talk_audio: No speech detected in audio")

              conn
              |> json(%{status: "ignored", text: "", message: "No speech detected"})

            {:ok, user_text} ->
              speaker_res =
                Speakers.identify_and_learn(kitt, user_text, audio_obs,
                  speaker: params["speaker"]
                )

              talk_opts =
                [speaker_identified?: true]
                |> maybe_put_opt(
                  :speaker,
                  params["speaker"] ||
                    if(match?(%{confidence: :high}, speaker_res), do: speaker_res.name, else: nil)
                )

              Logger.debug("talk_audio: Transcribed \"#{user_text}\", triggering talk...")
              KittAgent.Talks.broadcast_ws(kitt.id, %{type: "stt", text: user_text})

              case KittAgent.talk(kitt, user_text, talk_opts) do
                {:ok, %Content{} = content} ->
                  conn
                  |> json(%{
                    status: "ok",
                    text: user_text,
                    speaker: speaker_res && speaker_res.name,
                    speaker_confidence: speaker_res && speaker_res.confidence,
                    reply: content.message,
                    mood: content.mood,
                    action: content.action,
                    parameter: content.parameter,
                    audio_path: content.audio_path
                  })

                {:error, reason} ->
                  KittAgent.SystemActions.set_thinking(kitt.id, false)
                  Logger.error("talk_audio: Talk error: #{inspect(reason)}")

                  conn
                  |> put_status(:internal_server_error)
                  |> json(%{status: "error", error: inspect(reason), text: user_text})
              end

            {:error, reason} ->
              KittAgent.SystemActions.set_thinking(kitt.id, false)
              Logger.error("talk_audio: STT error: #{inspect(reason)}")

              conn
              |> put_status(:bad_gateway)
              |> json(%{status: "error", error: "STT error: #{inspect(reason)}"})
          end
        end
    end
  end

  def dequeue_talk(conn, %{"id" => id}) do
    with %Kitt{} = _ <- Kitts.get_kitt(id),
         %Content{audio_path: x} = c when is_binary(x) <- Queue.dequeue(id) do
      conn
      |> json(c)
    else
      %Content{} = x ->
        Logger.debug(fn -> "dequeue_talk without audio_path: #{inspect(x)}" end)
        nil

      e ->
        e
    end
  end

  def debug_uploads(conn, _params) do
    uploads_dir = Application.get_env(:kitt_agent, :uploads_dir)

    files =
      case File.ls(uploads_dir) do
        {:ok, list} -> list
        {:error, reason} -> "Error: #{inspect(reason)}"
      end

    conn
    |> json(%{
      env: to_string(Application.get_env(:kitt_agent, :env, :dev)),
      config_uploads_dir: uploads_dir,
      compile_env_uploads_dir: @compile_env_uploads_dir,
      files_in_dir: files
    })
  end
end
