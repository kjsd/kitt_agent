defmodule KittAgent.Requests.DialogueProtocol do
  @moduledoc """
  Zero-JSON-blocking streaming dialogue protocol for `KittAgent`:

      [mood:assisting] マイケル、了解です、1メートル前進します！
      ---META---
      {"action":"SystemAction","parameter":"mbot2.straight(100, 120)","listener":"user"}

  Features:
  - Immediate token-0 streaming without `json_schema` grammar compilation overhead.
  - Byte-safe `---META---` delimiter holdback so metadata never leaks into TTS chunks.
  - First-clause micro-chunking on Chunk 0 (`、` / `…` once `>= 8` speakable chars accumulate),
    joined with `\\n` in the final `message` so `OpenAITTS.prepare_chunks/1` hits 100% of
    prefetched ETS keys!
  - Automatic 100% fallback decoder when an OpenRouter model or test mock (`FakeOpenRouter`)
    outputs legacy JSON (`{"mood":...,"message":...,"action":...}`).
  """

  alias KittAgent.Datasets.Content
  alias KittAgent.Requests.OpenAITTS

  require Content

  @delimiter "---META---"
  @min_first_clause_chars 8

  defstruct mode: :undecided,
            raw_acc: "",
            mood: nil,
            header_buf: "",
            dialogue_buf: "",
            meta_buf: "",
            in_meta: false,
            emitted_chunks: []

  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{}

  @doc """
  Feeds a streaming text `delta` into the parser state, returning `{updated_state, mood_or_nil, all_ready_chunks}`.
  """
  def feed_chunk(%__MODULE__{} = state, delta) when is_binary(delta) and delta != "" do
    raw_acc = state.raw_acc <> delta
    state = %{state | raw_acc: raw_acc}

    case state.mode do
      :undecided ->
        trimmed = String.trim_leading(raw_acc)

        cond do
          trimmed == "" ->
            {state, nil, []}

          String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "```") ->
            legacy_state = %{state | mode: :legacy_json}
            feed_legacy_json(legacy_state)

          true ->
            dialogue_state =
              %{state | mode: :dialogue, header_buf: "", dialogue_buf: ""}
              |> consume_dialogue_delta(raw_acc)

            {dialogue_state, dialogue_state.mood, dialogue_state.emitted_chunks}
        end

      :legacy_json ->
        feed_legacy_json(state)

      :dialogue ->
        next_state = consume_dialogue_delta(state, delta)
        {next_state, next_state.mood, next_state.emitted_chunks}
    end
  end

  def feed_chunk(%__MODULE__{} = state, _), do: {state, state.mood, state.emitted_chunks}

  defp feed_legacy_json(%__MODULE__{} = state) do
    case OpenAITTS.extract_ready_tts_chunks(state.raw_acc) do
      {:ok, mood, chunks} ->
        {%{state | mood: mood, emitted_chunks: chunks}, mood, chunks}

      :incomplete ->
        {state, state.mood, state.emitted_chunks}
    end
  end

  @doc """
  Finalizes a completed LLM response (or full non-streamed string) into a normalized map:
  `{:ok, %{"mood" => ..., "message" => ..., "action" => ..., "parameter" => ..., "listener" => ...}}`.
  """
  def finalize(%__MODULE__{raw_acc: raw_acc} = state) do
    trimmed = String.trim(raw_acc)

    cond do
      trimmed == "" ->
        {:error, :empty_response}

      state.mode == :legacy_json or String.starts_with?(trimmed, "{") or
          String.starts_with?(trimmed, "```json") ->
        decode_legacy_json(trimmed)

      true ->
        state =
          if state.mode == :undecided do
            %{state | mode: :dialogue} |> consume_dialogue_delta("")
          else
            state
          end

        finalize_dialogue_state(state)
    end
  end

  def decode_string(raw) when is_binary(raw) do
    new()
    |> feed_chunk(raw)
    |> elem(0)
    |> finalize()
  end

  # -- Internal Streaming Parser --

  defp consume_dialogue_delta(%__MODULE__{mode: :dialogue} = state, delta) do
    state
    |> append_to_dialogue_or_header(delta)
    |> extract_streaming_chunks()
  end

  defp append_to_dialogue_or_header(%__MODULE__{in_meta: true} = state, delta) do
    %{state | meta_buf: state.meta_buf <> delta}
  end

  defp append_to_dialogue_or_header(%__MODULE__{mood: nil} = state, delta) do
    buf = state.header_buf <> delta
    trimmed = String.trim_leading(buf)

    cond do
      trimmed == "" ->
        %{state | header_buf: buf}

      not String.starts_with?(trimmed, "[") ->
        %{state | mood: "neutral", header_buf: "", dialogue_buf: trimmed}
        |> split_if_delimiter_present()

      match = Regex.run(~r/^\[(?:mood\s*:\s*)?([^\]]*)\]\s*(.*)$/s, trimmed) ->
        [_, raw_mood, rest] = match
        mood = normalize_mood(raw_mood)

        %{state | mood: mood, header_buf: "", dialogue_buf: rest}
        |> split_if_delimiter_present()

      String.length(trimmed) > 32 ->
        # Malformed unclosed bracket fallback
        %{state | mood: "neutral", header_buf: "", dialogue_buf: trimmed}
        |> split_if_delimiter_present()

      true ->
        %{state | header_buf: buf}
    end
  end

  defp append_to_dialogue_or_header(%__MODULE__{} = state, delta) do
    %{state | dialogue_buf: state.dialogue_buf <> delta}
    |> split_if_delimiter_present()
  end

  defp split_if_delimiter_present(%__MODULE__{in_meta: true} = state), do: state

  defp split_if_delimiter_present(%__MODULE__{dialogue_buf: buf} = state) do
    case :binary.match(buf, @delimiter) do
      {pos, len} ->
        before_delim = binary_part(buf, 0, pos) |> String.trim_trailing()
        after_delim = binary_part(buf, pos + len, byte_size(buf) - pos - len)
        %{state | dialogue_buf: before_delim, meta_buf: after_delim, in_meta: true}

      :nomatch ->
        state
    end
  end

  defp extract_streaming_chunks(%__MODULE__{mood: nil} = state), do: state

  defp extract_streaming_chunks(%__MODULE__{in_meta: true} = state) do
    # Delimiter already reached: flush all remaining speakable dialogue!
    flush_remaining_dialogue(state)
  end

  defp extract_streaming_chunks(%__MODULE__{dialogue_buf: buf} = state) do
    {safe_text, held_suffix} = hold_back_delimiter_prefix(buf)
    {emitted, rem_safe} = pop_ready_segments(safe_text, state.emitted_chunks == [])

    if emitted == [] do
      state
    else
      %{
        state
        | emitted_chunks: state.emitted_chunks ++ emitted,
          dialogue_buf: rem_safe <> held_suffix
      }
    end
  end

  defp pop_ready_segments(safe_text, is_first_chunk?) do
    do_pop_segments(safe_text, is_first_chunk?, [])
  end

  defp do_pop_segments(text, true, acc) do
    cond do
      # 1. Complete sentence boundary followed by at least 1 character (avoids splitting `！？`)
      match = Regex.run(~r/^(.*?[。！？!?]+|\S.*?\r?\n+)(?=[^\r\n。！？!?])/us, text) ->
        [full_seg, _] = match
        rest = binary_part(text, byte_size(full_seg), byte_size(text) - byte_size(full_seg))
        cleaned = OpenAITTS.clean_text_for_tts(full_seg)

        if speakable?(cleaned) do
          do_pop_segments(String.trim_leading(rest), false, [cleaned | acc])
        else
          do_pop_segments(String.trim_leading(rest), true, acc)
        end

      # 2. First-clause micro-chunking on `、` or `…` once >= 8 speakable chars accumulate!
      clause_split = find_first_speakable_clause(text) ->
        {cleaned, rest} = clause_split
        do_pop_segments(String.trim_leading(rest), false, [cleaned | acc])

      true ->
        {Enum.reverse(acc), text}
    end
  end

  defp do_pop_segments(text, false, acc) do
    case Regex.run(~r/^(.*?[。！？!?]+|\S.*?\r?\n+)(?=[^\r\n。！？!?])/us, text) do
      [full_seg, _] ->
        rest = binary_part(text, byte_size(full_seg), byte_size(text) - byte_size(full_seg))
        cleaned = OpenAITTS.clean_text_for_tts(full_seg)
        next_acc = if speakable?(cleaned), do: [cleaned | acc], else: acc
        do_pop_segments(String.trim_leading(rest), false, next_acc)

      nil ->
        {Enum.reverse(acc), text}
    end
  end

  defp find_first_speakable_clause(text) do
    Regex.scan(~r/[、…]+(?=[^\s、…。！？!?])/u, text, return: :index)
    |> Enum.find_value(fn [{pos, len} | _] ->
      end_bytes = pos + len
      candidate = binary_part(text, 0, end_bytes)
      cleaned = OpenAITTS.clean_text_for_tts(candidate)

      if speakable_char_count(cleaned) >= @min_first_clause_chars do
        rest = binary_part(text, end_bytes, byte_size(text) - end_bytes)
        {cleaned, rest}
      else
        nil
      end
    end)
  end

  defp flush_remaining_dialogue(%__MODULE__{dialogue_buf: ""} = state), do: state

  defp flush_remaining_dialogue(%__MODULE__{dialogue_buf: rem_text} = state) do
    tail_chunks = OpenAITTS.prepare_chunks(rem_text)

    %{
      state
      | emitted_chunks: state.emitted_chunks ++ tail_chunks,
        dialogue_buf: ""
    }
  end

  defp finalize_dialogue_state(%__MODULE__{} = state) do
    state =
      if state.mood == nil and state.header_buf != "" do
        %{state | mood: "neutral", dialogue_buf: String.trim(state.header_buf), header_buf: ""}
        |> split_if_delimiter_present()
      else
        state
      end

    state = flush_remaining_dialogue(state)
    mood = state.mood || "neutral"
    meta = parse_meta_json(state.meta_buf)

    action = normalize_action(meta["action"])
    parameter = to_string(meta["parameter"] || "")
    listener = non_empty(meta["listener"], "user")

    # Join emitted chunks with `\n` so `OpenAITTS.prepare_chunks(message)` produces the
    # exact same chunk boundaries (including Chunk 0's micro-clause split!) for 100% ETS hit!
    message =
      case state.emitted_chunks do
        [_ | _] = chunks ->
          Enum.join(chunks, "\n")

        [] ->
          if action == Content.action_system(), do: "了解しました。", else: "..."
      end

    {:ok,
     %{
       "mood" => mood,
       "message" => message,
       "action" => action,
       "parameter" => parameter,
       "listener" => listener
     }}
  end

  defp parse_meta_json(raw_meta) when is_binary(raw_meta) do
    cleaned =
      raw_meta
      |> String.trim()
      |> String.replace(~r/^```(?:json)?\s*/i, "")
      |> String.replace(~r/\s*```$/, "")
      |> String.trim()

    case Jason.decode(cleaned) do
      {:ok, map} when is_map(map) ->
        map

      _ ->
        case Regex.run(~r/\{.*\}/s, cleaned) do
          [json_sub] ->
            case Jason.decode(json_sub) do
              {:ok, map} when is_map(map) -> map
              _ -> %{}
            end

          _ ->
            %{}
        end
    end
  end

  defp decode_legacy_json(raw) do
    cleaned =
      raw
      |> String.trim()
      |> String.replace(~r/^```(?:json)?\s*/i, "")
      |> String.replace(~r/\s*```$/, "")
      |> String.trim()

    case Jason.decode(cleaned) do
      {:ok, map} when is_map(map) ->
        action = normalize_action(map["action"] || map[:action])

        {:ok,
         %{
           "mood" => normalize_mood(map["mood"] || map[:mood]),
           "message" => to_string(map["message"] || map[:message] || ""),
           "action" => action,
           "parameter" => to_string(map["parameter"] || map[:parameter] || ""),
           "listener" => non_empty(map["listener"] || map[:listener], "user")
         }}

      error ->
        error
    end
  end

  @doc false
  def hold_back_delimiter_prefix(text) when is_binary(text) do
    candidates = ["\r\n" <> @delimiter, "\n" <> @delimiter, @delimiter]
    max_check = 12
    tail_len = min(byte_size(text), max_check)
    prefix_offset = byte_size(text) - tail_len
    tail = binary_part(text, prefix_offset, tail_len)

    case find_delimiter_prefix_offset(tail, candidates, 0, tail_len) do
      nil ->
        {text, ""}

      rel_idx ->
        split_at = prefix_offset + rel_idx
        {binary_part(text, 0, split_at), binary_part(text, split_at, byte_size(text) - split_at)}
    end
  end

  defp find_delimiter_prefix_offset(_tail, _candidates, idx, len) when idx >= len, do: nil

  defp find_delimiter_prefix_offset(tail, candidates, idx, len) do
    suffix = binary_part(tail, idx, len - idx)

    if Enum.any?(candidates, &String.starts_with?(&1, suffix)) do
      idx
    else
      find_delimiter_prefix_offset(tail, candidates, idx + 1, len)
    end
  end

  defp normalize_mood(nil), do: "neutral"

  defp normalize_mood(m) do
    cleaned =
      m
      |> to_string()
      |> String.trim()
      |> String.downcase()

    if cleaned == "", do: "neutral", else: cleaned
  end

  defp normalize_action(a) do
    case to_string(a || "") |> String.trim() do
      "SystemAction" -> Content.action_system()
      _ -> Content.action_talk()
    end
  end

  defp non_empty(val, fallback) do
    s = to_string(val || "") |> String.trim()
    if s == "", do: fallback, else: s
  end

  defp speakable?(text) when is_binary(text) do
    speakable_char_count(text) > 0
  end

  defp speakable_char_count(text) when is_binary(text) do
    Regex.scan(~r/[\p{Hiragana}\p{Katakana}\p{Han}a-zA-Z0-9]/u, text)
    |> length()
  end
end
