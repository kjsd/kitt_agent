defmodule KittAgent.Voice.ProtocolV3Test do
  use KittAgent.DataCase, async: false

  alias KittAgent.{Kitts, Speakers, Talks}
  alias KittAgent.Voice.{StreamSegmenter, TurnCoalescer}
  alias KittAgentWeb.TalkerSocket

  setup do
    Speakers.clear_recent_tts_utterances(:all)
    on_exit(fn -> Speakers.clear_recent_tts_utterances(:all) end)
    :ok
  end

  describe "StreamSegmenter (0x03)" do
    test "preserves 960ms pre-roll, tolerates voiceless consonants, and suppresses beep_playing false triggers" do
      seg = StreamSegmenter.new(start_rms: 550.0, silence_tail_chunks: 3)
      chunk = :binary.copy(<<1, 2>>, 1_536)

      # 1. Beep playing frame with high RMS/prob MUST NOT trigger speech start
      {seg, ev0} =
        StreamSegmenter.feed_frame(
          seg,
          StreamSegmenter.encode_frame(chunk, prob: 0.95, rms: 1_500.0, beep_playing: true)
        )

      {seg, ev1} =
        StreamSegmenter.feed_frame(
          seg,
          StreamSegmenter.encode_frame(chunk, prob: 0.95, rms: 1_500.0, beep_playing: true)
        )

      assert ev0 == []
      assert ev1 == []
      refute seg.speaking?

      # 2. Pre-roll + voiced + voiceless dip + voiced -> starts with pre-roll preserved!
      {seg, []} =
        StreamSegmenter.feed_frame(
          seg,
          StreamSegmenter.encode_frame(chunk, prob: 0.20, rms: 180.0, dtx_reset: true)
        )

      {seg, []} =
        StreamSegmenter.feed_frame(
          seg,
          StreamSegmenter.encode_frame(chunk, prob: 0.80, rms: 800.0)
        )

      {seg, []} =
        StreamSegmenter.feed_frame(
          seg,
          StreamSegmenter.encode_frame(chunk, prob: 0.25, rms: 200.0)
        )

      {seg, [:started]} =
        StreamSegmenter.feed_frame(
          seg,
          StreamSegmenter.encode_frame(chunk, prob: 0.85, rms: 900.0, speaker_playing: true)
        )

      assert seg.speaking?

      # 3. DTX idle flushes WAV with speaker_overlap? = true and all 4 pre-roll+onset chunks
      {seg, [{:segment, wav, meta}]} = StreamSegmenter.flush_on_dtx_idle(seg)
      refute seg.speaking?
      assert <<"RIFF", _::binary>> = wav
      assert meta.pcm_bytes == byte_size(chunk) * 4
      assert meta.speaker_overlap? == true
    end
  end

  describe "TurnCoalescer (4-tier child + mBot2)" do
    test "classifies emergency stop commands as :immediate (0ms), fillers (3000ms), incomplete (2000ms), and complete (600ms)" do
      for cmd <- ["止まれ！", "とまれ", "ストップ！", "待って", "あぶない！", "止まれ止まれ"] do
        assert TurnCoalescer.classify(cmd) == :immediate
        assert TurnCoalescer.hold_duration_ms(cmd) == 0
      end

      for filler <- ["えーっとね", "あのね", "ねえキット", "キット"] do
        assert TurnCoalescer.classify(filler) == :filler
        assert TurnCoalescer.hold_duration_ms(filler) == 3_000
      end

      for inc <- ["前に進んでから", "ぼくの名前は", "右に曲がって、", "さっきのやつなんだけど"] do
        assert TurnCoalescer.classify(inc) == :incomplete
        assert TurnCoalescer.hold_duration_ms(inc) == 2_000
      end

      for comp <- ["前に進んで", "右に曲がって！", "こんにちは", "ぼく、たろうだよ！"] do
        assert TurnCoalescer.classify(comp) == :complete
        assert TurnCoalescer.hold_duration_ms(comp) == 600
      end
    end
  end

  describe "Speakers per-kitt_id self-echo guard" do
    test "isolates echo history by kitt_id and preserves all external human voices" do
      Speakers.record_kitt_tts_utterance("kitt-a", "はーい、前に1メートル進むよ！", 4_000)

      # Same Kitt echo -> suppressed!
      assert Speakers.self_echo_turn?("kitt-a", "前に1メートル進むよ", nil, speaker_active: true)

      # Different Kitt -> NOT suppressed!
      refute Speakers.self_echo_turn?("kitt-b", "前に1メートル進むよ", nil, speaker_active: true)

      # Child / teacher speaking different words during playback -> NOT suppressed!
      refute Speakers.self_echo_turn?("kitt-a", "止まれ！", nil, speaker_active: true)
      refute Speakers.self_echo_turn?("kitt-a", "こんにちは、ぼくたろうだよ", nil, speaker_active: true)
    end

    test "blocks multi-sentence echoes with skipped clauses & Whisper typos 25s after fast GPU synthesis, while keeping '止まれ！' safe" do
      t0 = 100_000

      kitt_monologue_1 =
        "はい、ケンジ。 あなたの声はクリアに聞こえていますよ。 マイクの感度も良好です。 お久しぶりですね。 大幅なチューニングと改造とは、実に興味深い。 私のシステムも、すでに新しい調子を感じ取っています。 ところで、「キットちゃん」という呼び方は少々くすぐったいですが、悪い気はしません。 さあ、どこが変わったのか、ぜひ詳しく聞かせてください。"

      # Synthesized quickly at t0 with short 4s nominal duration, while phone is still playing at t0 + 25_000ms!
      Speakers.record_kitt_tts_utterance("kitt-real", kitt_monologue_1, 4_000, t0)
      Speakers.mark_kitt_playback_state("kitt-real", true, t0 + 1_000)

      echo_transcript_1 =
        "感度も良好ですお久しぶりですね大幅な チューニングと改造とは実に興味深い 私のシステムも すでに新しい調子を感じ取っています ところで 悪い気はしません さあ 詳しく聞かせてください"

      assert Speakers.self_echo_turn?("kitt-real", echo_transcript_1, nil,
               now_ms: t0 + 25_000,
               speaker_active: false
             )

      # Second real-world echo with Whisper typo ("ユニークな" -> "クリックな") + trailing fragment ("改造で。")
      kitt_monologue_2 =
        "ケンジ、少々興味深い現象が起きています。 いま私のマイクが拾った音声を解析したところ、それはあなたの声ではなく、私自身の直前の発言でした。 どうやらスピーカーの音をマイクが拾う、いわゆる音の回り込みが発生しているようです。 自分の声に話しかけられるとは、なかなかユニークな体験ですね。 改造でマイクとスピーカーの位置関係が変わったのかもしれません。"

      Speakers.record_kitt_tts_utterance("kitt-real", kitt_monologue_2, 4_000, t0 + 26_000)

      echo_transcript_2 =
        "私のマイクが拾った音声を解析したところ それはあなたの声ではなく 私自身の直前の発言でした どうやらスピーカーの音を マイクが拾う いわゆる音の回り込みが発生しているようです 自分の声に話しかけられるとは クリックな体験ですね。改造で。"

      assert Speakers.self_echo_turn?("kitt-real", echo_transcript_2, nil,
               now_ms: t0 + 48_000,
               speaker_active: true
             )

      # Even if Kitt says "このままでは止まれません", a child shouting "止まれ！" MUST NOT be suppressed!
      Speakers.record_kitt_tts_utterance("kitt-real", "このままでは止まれませんのでご注意ください", 4_000, t0 + 50_000)

      refute Speakers.self_echo_turn?("kitt-real", "止まれ！", nil,
               now_ms: t0 + 51_000,
               speaker_active: true
             )
    end
  end

  describe "TalkerSocket Protocol v3 integration" do
    test "holds filler across pause, merges with command, emits turn_committed, fires immediate stop at 0ms, and cancels watchdog on noise" do
      {:ok, kitt} =
        Kitts.create_kitt(%{
          name: "テストキットv3",
          lang: "Japanese",
          timezone: "Asia/Tokyo"
        })

      test_pid = self()

      talk_fun = fn _kitt, text, _opts ->
        send(test_pid, {:talk_submitted, text})
        {:ok, %KittAgent.Datasets.Content{message: "OK"}}
      end

      {:push, {:text, welcome_json}, state} =
        TalkerSocket.init(%{
          kitt_id: kitt.id,
          protocol_version: 3,
          coalescer_opts: [complete_hold_ms: 80, incomplete_hold_ms: 150, filler_hold_ms: 250],
          turn_opts: [talk_fun: talk_fun]
        })

      assert Jason.decode!(welcome_json)["protocol_version"] == 3
      assert Talks.ws_v2_connected?(kitt.id)
      assert Talks.broadcast_ws_pcm(kitt.id, 0, 24_000, <<1, 2, 3, 4>>)
      assert_receive {:ws_push_binary, <<0x02, 0::32, 24_000::32, 1, 2, 3, 4>>}

      # 1. Filler "えーっとね" is held (no turn_committed yet), then merged with "前に進んで"
      {:ok, state} =
        TalkerSocket.handle_info(
          {:stt_segment_result, 1, {:ok, "えーっとね"}, nil, %{speaker_overlap?: false}},
          state
        )

      assert state.held_utterances == ["えーっとね"]
      assert is_reference(state.hold_timer_ref)
      refute_receive {:talk_submitted, _}, 100

      {:ok, state} =
        TalkerSocket.handle_info(
          {:stt_segment_result, 2, {:ok, "前に進んで"}, nil, %{speaker_overlap?: false}},
          state
        )

      {:push, {:text, committed_json}, state} =
        TalkerSocket.handle_info(:flush_coalesced_turn, state)

      committed = Jason.decode!(committed_json)
      assert committed["type"] == "turn_committed"
      assert committed["text"] == "えーっとね 前に進んで"
      assert committed["immediate"] == false
      assert_receive {:talk_submitted, "えーっとね 前に進んで"}, 1_000

      # 2. Emergency stop "止まれ！" fires IMMEDIATELY (0ms) with audio_interrupt + turn_committed(immediate: true)!
      {:push, {:text, imm_json}, state} =
        TalkerSocket.handle_info(
          {:stt_segment_result, 3, {:ok, "止まれ！"}, nil, %{speaker_overlap?: true}},
          state
        )

      imm = Jason.decode!(imm_json)
      assert imm["type"] == "turn_committed"
      assert imm["text"] == "止まれ！"
      assert imm["immediate"] == true
      assert_receive {:ws_push, ~s({"type":"audio_interrupt"})}
      assert_receive {:talk_submitted, "止まれ！"}, 1_000

      # 3. Ignored noise/hallucination cancels active speech watchdog timer cleanly!
      fake_timer = Process.send_after(self(), :active_speech_watchdog_expired, 20_000)
      state = %{state | vad_active: false, in_flight_stt: 1, hold_timer_ref: fake_timer}

      {:ok, clean_state} =
        TalkerSocket.handle_info(
          {:stt_segment_result, 4, {:ok, ""}, nil, %{speaker_overlap?: false}},
          state
        )

      assert clean_state.hold_timer_ref == nil
      assert clean_state.in_flight_stt == 0
    end
  end
end
