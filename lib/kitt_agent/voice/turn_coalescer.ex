defmodule KittAgent.Voice.TurnCoalescer do
  @moduledoc """
  4-tier Semantic Turn-Taking & Multi-Segment Coalescing Engine for `kitt_agent` (children + mBot2).

    - `:immediate` (`0ms` default):
      Emergency robot stop / safety commands (`"止まれ"`, `"ストップ"`, `"待って"`, `"あぶない"`, `"ダメ"`).
      Fires immediately with zero coalescing delay and triggers `audio_interrupt`.
    - `:complete` (`600ms` default):
      Complete commands, questions, and greetings (`"前に進んで"`, `"右に曲がって"`, `"こんにちは"`),
      giving a brief breath window for immediate follow-up clauses.
    - `:incomplete` (`2,000ms` default):
      Mid-sentence conjunctive / particle endings (`"前に進んでから"`, `"〜なんだけど"`, `"ぼくの名前は"`).
    - `:filler` (`3,000ms` default):
      Standalone fillers and call-outs (`"えーっと"`, `"えーっとね"`, `"あのね"`, `"ねえキット"`, `"キット"`),
      giving children natural time to think before stating their main command.
  """

  @default_immediate_hold_ms 0
  @default_complete_hold_ms 600
  @default_incomplete_hold_ms 2_000
  @default_filler_hold_ms 3_000
  @default_active_speech_watchdog_ms 20_000

  @immediate_commands MapSet.new([
                        "止まれ",
                        "とまれ",
                        "止まって",
                        "とまって",
                        "ストップ",
                        "ストップして",
                        "待って",
                        "まって",
                        "ちょっと待って",
                        "やめて",
                        "やめろ",
                        "あぶない",
                        "危ない",
                        "ダメ",
                        "だめ",
                        "ブレーキ",
                        "停止",
                        "緊急停止",
                        "stop"
                      ])

  @filler_tokens MapSet.new([
                   "えーっと",
                   "えっと",
                   "えーと",
                   "えと",
                   "えーっとね",
                   "えっとね",
                   "えーとね",
                   "えとね",
                   "あの",
                   "あのー",
                   "あのね",
                   "あのさ",
                   "あのさー",
                   "うーん",
                   "うーんと",
                   "うーんっと",
                   "んー",
                   "んーと",
                   "んーっと",
                   "あ",
                   "あっ",
                   "あー",
                   "えー",
                   "まあ",
                   "なんか",
                   "なんかさ",
                   "なんかね",
                   "ていうか",
                   "というか",
                   "ちょっと",
                   "そうだ",
                   "あーそうだ",
                   "あそうだ",
                   "そういえば",
                   "実は",
                   "実はさ",
                   "実はね",
                   "それで",
                   "それでさ",
                   "それでね",
                   "あと",
                   "あとさ",
                   "あとね",
                   "でも",
                   "でもさ",
                   "だけど",
                   "ただ",
                   "いや",
                   "いやー",
                   "ねえ",
                   "ねぇ",
                   "ねえねえ",
                   "キット",
                   "ねえキット",
                   "ねぇキット",
                   "キットくん",
                   "キットちゃん",
                   "きっと",
                   "ねえきっと"
                 ])

  @complete_request_suffixes [
    "進んで",
    "すすんで",
    "下がって",
    "さがって",
    "戻って",
    "もどって",
    "曲がって",
    "まがって",
    "回って",
    "まわって",
    "光って",
    "ひかって",
    "鳴らして",
    "ならして",
    "教えて",
    "見せて",
    "聞いて",
    "聴いて",
    "待って",
    "止めて",
    "止まって",
    "やめて",
    "つけて",
    "消して",
    "調べて",
    "作って",
    "歌って",
    "喋って",
    "話して",
    "やって",
    "がんばって",
    "頑張って",
    "ください",
    "ちょうだい",
    "てくれ"
  ]

  @greeting_topic_exceptions ["こんにちは", "こんばんは"]

  @conjunctive_suffixes [
    "なんやけどさ",
    "なんだけどさ",
    "んやけどさ",
    "んだけどさ",
    "なんやけど",
    "なんだけど",
    "んやけど",
    "んだけど",
    "やけどさ",
    "だけどさ",
    "けれどさ",
    "けれども",
    "やけどね",
    "だけどね",
    "けどね",
    "やけど",
    "だけど",
    "けれど",
    "けどさ",
    "けど",
    "てから",
    "でから",
    "からさ",
    "からね",
    "から",
    "ので",
    "んで",
    "のに",
    "ものの",
    "てさ",
    "でさ",
    "たり",
    "ながら",
    "つつ",
    "とかさ",
    "とか",
    "というのは",
    "っていうのは",
    "っていうか",
    "ていうのは",
    "に関して",
    "について",
    "だし",
    "やし",
    "ますし",
    "ですし",
    "たし",
    "てて",
    "でいて"
  ]

  @type turn_completeness :: :immediate | :filler | :incomplete | :complete

  @spec classify(String.t()) :: turn_completeness()
  def classify(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" ->
        :complete

      immediate_emergency_command?(trimmed) ->
        :immediate

      ends_with_terminal_question_or_bang?(trimmed) ->
        :complete

      pure_filler_phrase?(trimmed) ->
        :filler

      ends_with_explicit_continuation_mark?(trimmed) ->
        :incomplete

      incomplete_clause?(trimmed) ->
        :incomplete

      true ->
        :complete
    end
  end

  def classify(_), do: :complete

  @spec immediate_command?(String.t()) :: boolean()
  def immediate_command?(text), do: classify(text) == :immediate

  @spec hold_duration_ms(String.t(), keyword()) :: non_neg_integer()
  def hold_duration_ms(text, opts \\ []) do
    cfg = Keyword.merge(Application.get_env(:kitt_agent, :turn_coalescer, []), opts)

    case classify(text) do
      :immediate ->
        Keyword.get(cfg, :immediate_hold_ms, @default_immediate_hold_ms)

      :filler ->
        Keyword.get(cfg, :filler_hold_ms, @default_filler_hold_ms)

      :incomplete ->
        Keyword.get(cfg, :incomplete_hold_ms, @default_incomplete_hold_ms)

      :complete ->
        Keyword.get(cfg, :complete_hold_ms, @default_complete_hold_ms)
    end
  end

  @spec active_speech_watchdog_ms(keyword()) :: pos_integer()
  def active_speech_watchdog_ms(opts \\ []) do
    cfg = Keyword.merge(Application.get_env(:kitt_agent, :turn_coalescer, []), opts)
    Keyword.get(cfg, :active_speech_watchdog_ms, @default_active_speech_watchdog_ms)
  end

  # -- Heuristics --

  defp immediate_emergency_command?(trimmed) do
    core =
      trimmed
      |> String.replace(~r/[\p{P}\p{S}\s、。．？！!\?…・ー〜～]/u, "")
      |> String.downcase()

    # Exact emergency command or short repeat like "止まれ止まれ" / "ストップストップ"
    MapSet.member?(@immediate_commands, core) or
      (String.length(core) in 4..12 and
         Enum.any?(@immediate_commands, fn cmd -> core == cmd <> cmd end))
  end

  defp ends_with_terminal_question_or_bang?(trimmed) do
    Regex.match?(~r/[？\?！!]\s*\z/u, trimmed)
  end

  defp ends_with_explicit_continuation_mark?(trimmed) do
    Regex.match?(~r/[、，,…]\s*\z/u, trimmed) or
      Regex.match?(~r/(?:けど|から|て|で|てさ|でさ|あの|えーと|えっと)[ー〜～]+\s*\z/u, trimmed)
  end

  defp pure_filler_phrase?(trimmed) do
    parts =
      trimmed
      |> String.split(~r/[\s、，,。．…・！!？\?]+/u, trim: true)

    parts != [] and length(parts) <= 3 and
      Enum.all?(parts, fn token -> MapSet.member?(@filler_tokens, token) end)
  end

  defp incomplete_clause?(trimmed) do
    core = strip_trailing_punctuation(trimmed)
    len = String.length(core)

    cond do
      len < 2 ->
        false

      Enum.any?(@greeting_topic_exceptions, &String.ends_with?(core, &1)) ->
        false

      Enum.any?(@complete_request_suffixes, &String.ends_with?(core, &1)) ->
        false

      Enum.any?(@conjunctive_suffixes, &String.ends_with?(core, &1)) ->
        true

      len >= 3 and String.ends_with?(core, ["を", "は", "へ"]) ->
        true

      len >= 4 and Regex.match?(~r/(?:です|ます|だ|や|た|い|ない|の|ん)が\z/u, core) ->
        true

      len in 2..8 and
        Regex.match?(~r/\A(?:今日|昨日|明日|さっき|今|実は|それ|これ|あれ|うち|ここ|そこ)(?:は|も|で|に)?(?:さ|ね)\z/u, core) ->
        true

      true ->
        false
    end
  end

  defp strip_trailing_punctuation(text) do
    String.replace(text, ~r/[\s。．、，,…・]+\z/u, "")
  end
end
