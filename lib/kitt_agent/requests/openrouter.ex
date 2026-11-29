defmodule KittAgent.Requests.OpenRouter do
  alias KittAgent.Datasets.{Kitt, Content}
  alias KittAgent.{Events, TTS, SystemActions, StageLogger}
  alias KittAgent.Requests.{DialogueProtocol, Prompts, OpenAITTS}
  alias KittAgent.Voice.TurnBarrier

  require Content
  require Logger

  @receive_timeout 60_000

  def list_models() do
    api_key =
      KittAgent.Configs.get_config("api_key") ||
        Application.get_env(:kitt_agent, :keys)[:openrouter]

    headers = if api_key, do: [{"Authorization", "Bearer #{api_key}"}], else: []

    case Req.get("https://openrouter.ai/api/v1/models", headers: headers) do
      {:ok, %{status: 200, body: %{"data" => models}}} ->
        {:ok, Enum.map(models, fn m -> %{id: m["id"], name: m["name"]} end)}

      {:ok, e} ->
        {:error, e}

      {:error, e} ->
        {:error, e}
    end
  end

  def talk(%Kitt{} = kitt, user_text, opts \\ []) do
    barrier = Keyword.get_lazy(opts, :turn_barrier, fn -> TurnBarrier.new(kitt.id) end)
    speech_opts = Keyword.put(Keyword.get(opts, :speech_opts, []), :turn_barrier, barrier)

    api_key =
      KittAgent.Configs.get_config("api_key") ||
        Application.get_env(:kitt_agent, :keys)[:openrouter]

    api_url =
      KittAgent.Configs.get_config("api_url") ||
        Application.get_env(:kitt_agent, :api_urls)[:openrouter]

    resolved_speaker =
      if Keyword.get(opts, :speaker_identified?, false) do
        opts[:speaker]
      else
        try do
          case KittAgent.Speakers.identify_and_learn(kitt, user_text, nil,
                 speaker: opts[:speaker]
               ) do
            %{name: name, confidence: :high} -> name
            _ -> opts[:speaker]
          end
        rescue
          _ -> opts[:speaker]
        end
      end

    last_ev =
      Events.make_user_talk_event(user_text,
        speaker: resolved_speaker,
        speaker_type: opts[:speaker_type],
        speaker_kitt_id: opts[:speaker_kitt_id]
      )

    tts_enabled? =
      Application.get_env(:kitt_agent, KittAgent.Requests, [])
      |> Keyword.get(:talk, [])
      |> Keyword.get(:enable_tts, true)

    SystemActions.set_thinking(kitt.id, true)
    StageLogger.llm_started(user_text)

    base_payload =
      kitt
      |> Prompts.make(last_ev)
      |> Map.put(:stream, true)

    payload = maybe_strip_unsupported_reasoning(base_payload)

    initial_stream_state = %{
      raw_chunks: [],
      sse_buffer: "",
      protocol: DialogueProtocol.new(),
      prefetched_count: 0,
      turn_barrier: barrier,
      speech_opts: speech_opts
    }

    headers = [
      {"Authorization", "Bearer #{api_key}"},
      {"HTTP-Referer", "https://www.kandj.org"},
      {"X-Title", "KJSD"}
    ]

    try do
      case post_openrouter_stream(
             api_url,
             payload,
             headers,
             initial_stream_state,
             kitt,
             tts_enabled?,
             opts[:req_options] || []
           ) do
        {:ok, %{status: 200} = resp} ->
          if TurnBarrier.aborted?(barrier) do
            throw(:turn_aborted)
          end

          with {:ok, res} <-
                 extract_final_response(resp, initial_stream_state, kitt, tts_enabled?) do
            unless tts_enabled? do
              TurnBarrier.commit_or_abort!(barrier)
            end

            if TurnBarrier.aborted?(barrier) do
              throw(:turn_aborted)
            end

            last_ev |> Events.create_kitt_event(kitt)

            with {:ok, event} <-
                   Events.make_kitt_event(res)
                   |> Events.create_kitt_event(kitt) do
              StageLogger.llm_completed(event.content)

              if tts_enabled? do
                # Notify sync barrier immediately so mBot2 launches right alongside Chunk 0 audio!
                TurnBarrier.notify_meta_persisted(barrier, kitt.id, event.content)
                TTS.RequestBroker.exec(kitt, event.content, speech_opts)
              else
                SystemActions.set_thinking(kitt.id, false)

                if event.content.action == Content.action_system() and
                     TurnBarrier.claim_system_action_dispatch?(barrier) do
                  SystemActions.Queue.enqueue(kitt.id, event.content)
                end

                TurnBarrier.finish(barrier)
              end

              if(
                Application.get_env(:kitt_agent, KittAgent.Requests, [])
                |> Keyword.get(:talk, [])
                |> Keyword.get(:enable_summarizer, true)
              ) do
                KittAgent.MemoryMind.notify_turn_completed_async(kitt)
              end

              {:ok, event.content}
            end
          else
            e ->
              TurnBarrier.finish(barrier)
              SystemActions.set_thinking(kitt.id, false)
              Logger.error("OpenRouter talk decode/event error: #{inspect(e)}")
              {:error, e}
          end

        {:ok, e} ->
          TurnBarrier.finish(barrier)
          SystemActions.set_thinking(kitt.id, false)
          Logger.error("OpenRouter talk unexpected response: #{inspect(e)}")
          {:error, e}

        {:error, e} ->
          TurnBarrier.finish(barrier)
          SystemActions.set_thinking(kitt.id, false)
          Logger.error("OpenRouter talk transport error: #{inspect(e)}")
          {:error, e}
      end
    catch
      :throw, :turn_aborted ->
        TurnBarrier.finish(barrier)

        Logger.info(
          "🔄 OpenRouter turn cooperatively aborted for utterance coalescing (kitt=#{kitt.id})"
        )

        {:error, :cancelled}
    end
  end

  defp post_openrouter_stream(
         api_url,
         payload,
         headers,
         initial_stream_state,
         kitt,
         tts_enabled?,
         extra_req_opts
       ) do
    barrier = initial_stream_state.turn_barrier

    into_fun = fn {:data, chunk}, {req, resp} ->
      if TurnBarrier.aborted?(barrier) do
        throw(:turn_aborted)
      end

      if resp.status == 200 do
        state = Map.get(resp.private, :openrouter_stream, initial_stream_state)
        new_state = consume_stream_chunk(state, chunk, kitt, tts_enabled?)
        {:cont, {req, Req.Response.put_private(resp, :openrouter_stream, new_state)}}
      else
        state = Map.get(resp.private, :openrouter_stream, initial_stream_state)

        {:cont,
         {req,
          Req.Response.put_private(resp, :openrouter_stream, %{
            state
            | raw_chunks: [chunk | state.raw_chunks]
          })}}
      end
    end

    req_opts =
      Keyword.merge(
        [
          json: payload,
          into: into_fun,
          receive_timeout: @receive_timeout,
          headers: headers
        ],
        extra_req_opts
      )

    case Req.post(api_url, req_opts) do
      {:ok, %{status: status}} when status in [400, 422] and is_map_key(payload, :reasoning) ->
        model = payload[:model]

        Logger.warning(
          "⚠️ OpenRouter model #{inspect(model)} rejected `reasoning` parameter; memoizing & retrying without it."
        )

        mark_reasoning_unsupported(model)
        retry_payload = Map.delete(payload, :reasoning)

        post_openrouter_stream(
          api_url,
          retry_payload,
          headers,
          initial_stream_state,
          kitt,
          tts_enabled?,
          extra_req_opts
        )

      other ->
        other
    end
  end

  defp maybe_strip_unsupported_reasoning(%{model: model, reasoning: _} = payload)
       when is_binary(model) do
    if :persistent_term.get({__MODULE__, :no_reasoning, model}, false) do
      Map.delete(payload, :reasoning)
    else
      payload
    end
  end

  defp maybe_strip_unsupported_reasoning(payload), do: payload

  defp mark_reasoning_unsupported(model) when is_binary(model) do
    :persistent_term.put({__MODULE__, :no_reasoning, model}, true)
  end

  defp mark_reasoning_unsupported(_), do: :ok

  defp consume_stream_chunk(state, chunk, %Kitt{} = kitt, tts_enabled?) when is_binary(chunk) do
    combined = state.sse_buffer <> chunk
    lines = String.split(combined, "\n")
    {complete_lines, [rem_buffer]} = Enum.split(lines, -1)

    state_with_raw = %{
      state
      | raw_chunks: [chunk | state.raw_chunks],
        sse_buffer: rem_buffer
    }

    Enum.reduce(complete_lines, state_with_raw, fn line, acc ->
      process_sse_line(String.trim_trailing(line, "\r"), acc, kitt, tts_enabled?)
    end)
  end

  defp process_sse_line("data: " <> data_str, state, %Kitt{} = kitt, tts_enabled?) do
    trimmed = String.trim(data_str)

    if trimmed == "" or trimmed == "[DONE]" do
      state
    else
      case Jason.decode(trimmed) do
        {:ok, %{"choices" => [%{"delta" => %{"content" => delta}} | _]}}
        when is_binary(delta) and delta != "" ->
          {next_protocol, mood, ready_chunks} = DialogueProtocol.feed_chunk(state.protocol, delta)
          next_state = %{state | protocol: next_protocol}
          maybe_trigger_tts_prefetch(next_state, kitt, mood, ready_chunks, tts_enabled?)

        _ ->
          state
      end
    end
  end

  defp process_sse_line(_line, state, _kitt, _tts_enabled?), do: state

  defp maybe_trigger_tts_prefetch(state, %Kitt{} = kitt, mood, ready_chunks, true)
       when is_binary(mood) and is_list(ready_chunks) and
              length(ready_chunks) > state.prefetched_count do
    OpenAITTS.prefetch_chunks_async(kitt, mood, ready_chunks, state[:speech_opts] || [])
    %{state | prefetched_count: length(ready_chunks)}
  end

  defp maybe_trigger_tts_prefetch(state, _kitt, _mood, _ready_chunks, _tts_enabled?), do: state

  defp extract_final_response(resp, initial_stream_state, %Kitt{} = kitt, tts_enabled?) do
    state =
      resp.private
      |> Map.get(:openrouter_stream, initial_stream_state)
      |> then(fn s ->
        if s.sse_buffer != "" do
          process_sse_line(
            String.trim_trailing(s.sse_buffer, "\r"),
            %{s | sse_buffer: ""},
            kitt,
            tts_enabled?
          )
        else
          s
        end
      end)

    cond do
      state.protocol.raw_acc != "" ->
        DialogueProtocol.finalize(state.protocol)

      is_map(resp.body) and is_list(resp.body["choices"]) ->
        with [choice | _] <- resp.body["choices"],
             content when is_binary(content) <- get_in(choice, ["message", "content"]) do
          DialogueProtocol.decode_string(content)
        end

      true ->
        raw_body = state.raw_chunks |> Enum.reverse() |> IO.iodata_to_binary()

        with {:ok, decoded} <- Jason.decode(raw_body),
             [choice | _] <- decoded["choices"],
             content when is_binary(content) <- get_in(choice, ["message", "content"]) do
          DialogueProtocol.decode_string(content)
        end
    end
  end

  def summary(%Kitt{} = kitt, [_ | _] = events) do
    chat_completion(Prompts.summary(kitt, events))
  end

  @doc """
  Executes a non-streaming OpenRouter chat completion request (used by `Hippocampus` consolidation).
  """
  def chat_completion(payload) when is_map(payload) do
    api_key =
      KittAgent.Configs.get_config("api_key") ||
        Application.get_env(:kitt_agent, :keys)[:openrouter]

    api_url =
      KittAgent.Configs.get_config("api_url") ||
        Application.get_env(:kitt_agent, :api_urls)[:openrouter]

    case Req.post(api_url,
           json: payload,
           receive_timeout: @receive_timeout,
           headers: [
             {"Authorization", "Bearer #{api_key}"},
             {"HTTP-Referer", "https://www.kandj.org"},
             {"X-Title", "KJSD"}
           ]
         ) do
      {:ok, %{status: 200, body: resp_body}} ->
        with [choice | _] <- resp_body["choices"],
             res when is_binary(res) <- choice["message"]["content"] do
          {:ok, res}
        else
          e ->
            {:error, e}
        end

      {:ok, e} ->
        Logger.error("OpenRouter chat_completion unexpected response: #{inspect(e)}")
        {:error, e}

      {:error, e} ->
        Logger.error("OpenRouter chat_completion transport error: #{inspect(e)}")
        {:error, e}
    end
  end

  def check_connection(url, api_key) do
    headers = [{"Authorization", "Bearer #{api_key}"}]

    # Send an empty JSON object. 
    # If the endpoint is chat/completions, it will likely return 400 (Bad Request) or 422 
    # because "messages" field is missing. This confirms the server is reachable and the endpoint exists.
    # If we get 401, it means the endpoint is reached but key is wrong.
    case Req.post(url, json: %{}, headers: headers) do
      {:ok, %{status: status}} when status in [200, 400, 422] ->
        {:ok, "Connection successful (Status: #{status})"}

      {:ok, %{status: 401}} ->
        {:error, "Connection successful, but Unauthorized (401). Check API Key."}

      {:ok, %{status: status}} ->
        {:error, "Connection failed. Status: #{status}"}

      {:error, exception} ->
        {:error, "Connection failed. Error: #{inspect(exception)}"}
    end
  end
end
