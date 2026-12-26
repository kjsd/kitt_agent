defmodule KittAgent.SpeakersTest do
  use KittAgent.DataCase, async: false

  alias KittAgent.Datasets.Content
  alias KittAgent.{Events, Kitts, Memories, MemoryMind, Speakers}
  alias KittAgent.Requests.Prompts
  alias KittAgent.Voice.{AcousticFeatures, VoiceprintClient}
  alias KittAgentWeb.TalkerSocket

  setup do
    MemoryMind.clear_all()
    VoiceprintClient.reset_circuit()
    :ok
  end

  defp create_kitt!(name) do
    {:ok, kitt} =
      Kitts.create_kitt(%{
        "name" => name,
        "biography" => %{
          "model" => "Knight-2000",
          "vendor" => "Knight Industries",
          "birthday" => "2026-01-01",
          "hometown" => "Higashishirakawa",
          "personality" => "Friendly partner %%NAME%%."
        }
      })

    kitt
  end

  # Synthesizes a realistic harmonicvoiced PCM16 WAV (fundamental f0 + 2nd & 3rd harmonics)
  defp synth_voiced_wav(f0_hz, duration_ms) do
    sample_rate = 16_000
    total_samples = div(sample_rate * duration_ms, 1000)
    two_pi = 2.0 * :math.pi()

    pcm =
      for i <- 0..(total_samples - 1), into: <<>> do
        t = i / sample_rate

        val =
          6500.0 * :math.sin(two_pi * f0_hz * t) +
            3200.0 * :math.sin(two_pi * (2.0 * f0_hz) * t) +
            1600.0 * :math.sin(two_pi * (3.0 * f0_hz) * t)

        sample = max(-32_000, min(32_000, round(val)))
        <<sample::little-signed-16>>
      end

    {pcm, TalkerSocket.build_pcm16_wav_binary(pcm, sample_rate)}
  end

  defp unit_vec256(axis_a, axis_b \\ nil, weight_b \\ 0.0) do
    raw =
      for i <- 0..255 do
        cond do
          i == axis_a -> 1.0
          not is_nil(axis_b) and i == axis_b -> weight_b
          true -> 0.0
        end
      end

    {:ok, norm} = VoiceprintClient.normalize_and_validate_vector(raw)
    norm
  end

  describe "AcousticFeatures pure-Elixir F0 analyzer" do
    test "accurately measures fundamental pitch F0 for adult male (~125Hz) and child (~285Hz) WAV audio" do
      {_pcm_male, wav_male} = synth_voiced_wav(125.0, 900)
      obs_male = AcousticFeatures.analyze_binary(wav_male)

      assert obs_male.valid_pcm? == true
      assert obs_male.voiced_duration_ms >= 700
      assert_in_delta obs_male.pitch_hz_mean, 125.0, 4.0

      {_pcm_child, wav_child} = synth_voiced_wav(285.0, 900)
      obs_child = AcousticFeatures.analyze_binary(wav_child)

      assert obs_child.valid_pcm? == true
      assert obs_child.voiced_duration_ms >= 700
      assert_in_delta obs_child.pitch_hz_mean, 285.0, 6.0

      {_pcm_long, wav_long} = synth_voiced_wav(135.0, 5_000)
      obs_long = AcousticFeatures.analyze_binary(wav_long)

      assert obs_long.valid_pcm? == true
      assert obs_long.voiced_duration_ms >= 4_500
      assert_in_delta obs_long.pitch_hz_mean, 135.0, 5.0
    end
  end

  describe "Self-introduction & linguistic style extraction" do
    test "extracts genuine self-introductions while rejecting predicates and third-person mentions" do
      assert Speakers.extract_self_intro_name("俺は賢嗣だ！よろしくな", "キット") == "賢嗣"
      assert Speakers.extract_self_intro_name("やっほー！ぼくはたろうだよ！", "キット") == "たろう"
      assert Speakers.extract_self_intro_name("わたしのなまえは花子ちゃんです", "キット") == "花子"
      assert Speakers.extract_self_intro_name("My name is Leo!", "KITT") == "Leo"

      # Must NOT misread states/predicates or third-person mentions as self-introduction
      assert Speakers.extract_self_intro_name("ぼくは元気だよ！", "キット") == nil
      assert Speakers.extract_self_intro_name("俺はお腹すいただ", "キット") == nil
      assert Speakers.extract_self_intro_name("たろうくんは今日来た？", "キット") == nil
      assert Speakers.extract_self_intro_name("ぼくはキットだよ", "キット") == nil
    end

    test "extracts characteristic first-person pronouns and dialect endings" do
      markers = Speakers.extract_style_markers("もうマージしちゃっていいやろ、俺は賛成だぜ！")
      assert "俺" in markers
      assert "やろ" in markers
      assert "だぜ" in markers
    end
  end

  describe "Zero-enrollment neural voiceprint & cross-Kitt recognition" do
    test "auto-enrolls voiceprint on self-intro with Kitt A and recognizes speaker on Kitt B without name" do
      kitt_a = create_kitt!("キット")
      kitt_b = create_kitt!("カール")

      {_pcm, wav_kenji} = synth_voiced_wav(122.0, 900)
      vec_kenji_1 = unit_vec256(0)
      vec_kenji_2 = unit_vec256(0, 1, 0.18)
      vec_other = unit_vec256(10)

      # 1. Kenji introduces himself to Kitt A -> zero-enrollment creates SpeakerProfile
      obs1 = Speakers.observe_audio(wav_kenji, embedder: fn _ -> {:ok, vec_kenji_1} end)
      res1 = Speakers.identify_and_learn(kitt_a, "俺は賢嗣だ、よろしくな！", obs1)

      assert %{name: "賢嗣", confidence: :high, source: :self_intro} = res1
      prof = Speakers.get_profile_by_name("賢嗣")
      assert prof.sample_count == 1
      assert "俺" in prof.style_markers

      # 2. Kenji walks up to Kitt B and speaks WITHOUT saying his name -> recognized via 256d voiceprint!
      obs2 = Speakers.observe_audio(wav_kenji, embedder: fn _ -> {:ok, vec_kenji_2} end)
      res2 = Speakers.identify_and_learn(kitt_b, "今日もいい天気やろ", obs2)

      assert %{name: "賢嗣", confidence: :high, source: :voiceprint} = res2
      assert MemoryMind.get_active_speaker(kitt_b).name == "賢嗣"
      assert Speakers.get_profile_by_name("賢嗣").sample_count == 2

      # 3. Unknown stranger's orthogonal voiceprint -> returns nil (zero false attribution!)
      {_pcm_s, wav_stranger} = synth_voiced_wav(210.0, 900)
      obs_stranger = Speakers.observe_audio(wav_stranger, embedder: fn _ -> {:ok, vec_other} end)
      assert Speakers.identify_and_learn(kitt_b, "こんにちは！", obs_stranger) == nil
    end

    test "falls back to Acoustic F0 + Linguistic Style (:medium hint) when voiceprint server is offline" do
      kitt = create_kitt!("キット")

      {:ok, _social} =
        Memories.create_memory(kitt, %{
          content: "賢嗣は創造主で、関西弁まじりの優しい話し方をする",
          memory_tier: "social",
          subject_name: "賢嗣",
          subject_type: "human",
          importance: 5
        })

      # Enroll two distinct speakers (Kenji @ 122Hz using "俺/やろ", Taro @ 285Hz using "ぼく")
      {_pcm_k, wav_kenji} = synth_voiced_wav(122.0, 900)
      {_pcm_t, wav_taro} = synth_voiced_wav(285.0, 900)

      obs_k_init = Speakers.observe_audio(wav_kenji, enabled: false)
      obs_t_init = Speakers.observe_audio(wav_taro, enabled: false)

      assert %{name: "賢嗣"} =
               Speakers.identify_and_learn(kitt, "俺は賢嗣だ、テストするやろ！", obs_k_init)

      assert %{name: "たろう"} =
               Speakers.identify_and_learn(kitt, "ぼくはたろうだよ！", obs_t_init)

      MemoryMind.clear_all()

      # Fresh uninitialized state and reset_circuit() must both start CLOSED under negative BEAM monotonic_time
      :persistent_term.erase({VoiceprintClient, :circuit_open_until_ms})
      refute VoiceprintClient.circuit_open?()
      VoiceprintClient.reset_circuit()
      refute VoiceprintClient.circuit_open?()

      # Now Kenji speaks with voiceprint server unreachable (circuit breaker test + F0/style fallback)
      failing_opts = [
        url: "http://voiceprint.offline/v1/audio/embeddings",
        req_options: [plug: fn _conn -> raise %Mint.TransportError{reason: :econnrefused} end],
        bypass_circuit: false
      ]

      obs_offline = Speakers.observe_audio(wav_kenji, failing_opts)
      assert obs_offline.voiceprint == nil

      # Subsequent call immediately hits open circuit breaker in 0ms, and reset_circuit() closes it again
      assert VoiceprintClient.circuit_open?()
      assert {:error, :circuit_open} = VoiceprintClient.embed_audio(wav_kenji, enabled: true)
      VoiceprintClient.reset_circuit()
      refute VoiceprintClient.circuit_open?()

      fallback_res = Speakers.identify_and_learn(kitt, "俺もそう思うやろ！", obs_offline)
      assert %{name: "賢嗣", confidence: :medium, source: :acoustic_style} = fallback_res

      # Verify Prompts.make injects both the gentle :medium speaker hint AND Kenji's social memory!
      ev = Events.make_user_talk_event("俺もそう思うやろ！")
      payload = Prompts.make(kitt, ev)
      tail_prompt = payload.messages |> List.last() |> Map.fetch!(:content)

      assert tail_prompt =~ "声や話し方の特徴が「賢嗣」に似ています"
      assert tail_prompt =~ "賢嗣は創造主で"

      # Even after Taro upgrades to a 256d voiceprint, Kenji (still voiceprint: nil) can still match via F0+style fallback
      vec_taro = unit_vec256(77)
      obs_t_256 = Speakers.observe_audio(wav_taro, embedder: fn _ -> {:ok, vec_taro} end)
      assert %{name: "たろう"} = Speakers.identify_and_learn(kitt, "ぼくはたろうだよ！", obs_t_256)
      assert Speakers.get_profile_by_name("たろう").sample_count == 1

      vec_kenji = unit_vec256(12)
      obs_k_256 = Speakers.observe_audio(wav_kenji, embedder: fn _ -> {:ok, vec_kenji} end)

      assert %{name: "賢嗣", confidence: :medium, source: :acoustic_style} =
               Speakers.identify_and_learn(kitt, "俺もそう思うやろ！", obs_k_256)
    end
  end

  describe "TalkerSocket v2 parallel speaker identification" do
    test "identifies enrolled speaker in parallel with Whisper STT and passes speaker to turn" do
      kitt = create_kitt!("SocketKitt")
      test_pid = self()
      vec_taro = unit_vec256(42)
      {pcm_taro, _wav_taro} = synth_voiced_wav(280.0, 800)

      {:ok, _prof} =
        Speakers.create_profile(%{
          name: "たろう",
          voiceprint: vec_taro,
          pitch_hz_mean: 280.0,
          sample_count: 3
        })

      stt_plug = fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)

        resp = %{
          "duration" => 0.8,
          "text" => "全速力で走って！",
          "segments" => [
            %{
              "text" => "全速力で走って！",
              "start" => 0.0,
              "end" => 0.8,
              "avg_logprob" => -0.15,
              "no_speech_prob" => 0.01,
              "compression_ratio" => 1.0
            }
          ]
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(resp))
      end

      talk_fun = fn _kitt, text, opts ->
        send(test_pid, {:turn_with_speaker, text, opts[:speaker]})
        {:ok, %Content{action: "Talk", message: "了解だよ、たろうくん！"}}
      end

      {:push, _welcome, ws_state} =
        TalkerSocket.init(%{
          kitt_id: kitt.id,
          protocol_version: 2,
          stt_opts: [
            url: "http://whisper.test/v1/audio/transcriptions",
            req_options: [plug: stt_plug]
          ],
          voiceprint_opts: [embedder: fn _bin -> {:ok, vec_taro} end],
          turn_opts: [talk_fun: talk_fun]
        })

      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_start", "seq" => 1, "sample_rate" => 16_000}),
           [opcode: :text]},
          ws_state
        )

      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {<<0x01, 1::unsigned-big-32, pcm_taro::binary>>, [opcode: :binary]},
          ws_state
        )

      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_commit", "seq" => 1}), [opcode: :text]},
          ws_state
        )

      assert_receive {:audio_obs_result, 1, audio_obs}, 1_000
      {:ok, ws_state} = TalkerSocket.handle_info({:audio_obs_result, 1, audio_obs}, ws_state)

      assert_receive {:stt_result, 1, {:ok, "全速力で走って！"}}, 1_000

      {:ok, _ws_state} =
        TalkerSocket.handle_info({:stt_result, 1, {:ok, "全速力で走って！"}}, ws_state)

      assert_receive {:turn_with_speaker, "全速力で走って！", "たろう"}, 1_000
    end
  end
end
