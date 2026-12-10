defmodule KittAgent.Voice.WhisperClientTest do
  use ExUnit.Case, async: true

  alias KittAgent.ContextCache
  alias KittAgent.Voice.WhisperClient

  defp build_pcm16_wav(samples, sample_rate \\ 16_000) do
    pcm_bin = for s <- samples, into: <<>>, do: <<s::little-signed-16>>
    data_size = byte_size(pcm_bin)
    byte_rate = sample_rate * 2
    riff_size = 36 + data_size

    <<"RIFF", riff_size::little-unsigned-32, "WAVE", "fmt ", 16::little-unsigned-32,
      1::little-unsigned-16, 1::little-unsigned-16, sample_rate::little-unsigned-32,
      byte_rate::little-unsigned-32, 2::little-unsigned-16, 16::little-unsigned-16, "data",
      data_size::little-unsigned-32, pcm_bin::binary>>
  end

  describe "Layer 1: in-memory RIFF WAV acoustic gate & .local IPv4 options" do
    test "rejects digital silence and faint room ambience without disk I/O" do
      silent_wav = build_pcm16_wav(List.duplicate(0, 4_000))
      refute WhisperClient.meaningful_audio_binary?(silent_wav)
      assert {:ok, ""} = WhisperClient.transcribe(silent_wav)

      faint_room_wav = build_pcm16_wav(List.duplicate(120, 4_000))
      refute WhisperClient.meaningful_audio_binary?(faint_room_wav)
    end

    test "accepts short near-field robot command surrounded by pre-roll/tail silence" do
      silence = List.duplicate(0, 6_000)
      short_cmd = for i <- 0..3_199, do: round(3_500 * :math.sin(i * 0.25))
      padded_wav = build_pcm16_wav(silence ++ short_cmd ++ silence)

      assert {:ok, %{max_db: max_db, active_rms_db: active_rms_db}} =
               WhisperClient.analyze_wav_levels_db(padded_wav)

      assert max_db > -20.0
      assert active_rms_db > -25.0
      assert WhisperClient.meaningful_audio_binary?(padded_wav)
    end

    test "forces IPv4 on .local mDNS LAN hosts" do
      assert ContextCache.lan_connect_options("http://nina.local:8000/v1/audio/transcriptions") ==
               [transport_opts: [inet6: false]]

      assert ContextCache.lan_connect_options("https://api.openai.com/v1/audio/transcriptions") ==
               []
    end
  end

  describe "Layer 2 & 3: verbose_json confidence, vad_filter=true, and short-command preservation" do
    test "preserves short robot commands while filtering breath noises and hallucinations" do
      for cmd <- ["右！", "左", "止まれ！", "前進", "うん！", "はい", "何？", "1m進んで！"] do
        assert WhisperClient.filter_hallucination(cmd) == cmd
      end

      for noise <- ["", "   ", "・・・", "！？", "♪", "ん", "んー", "あっ…", "ふぅ", "ご視聴ありがとうございました"] do
        assert WhisperClient.filter_hallucination(noise) == ""
      end
    end

    test "extract_confident_text drops low-confidence short noise, 30s Mel-pad jumps, and trailing room chatter" do
      # 1. Confident short command "止まれ！" -> kept!
      confident_cmd = %{
        "duration" => 0.9,
        "text" => "止まれ！",
        "segments" => [
          %{
            "text" => "止まれ！",
            "start" => 0.1,
            "end" => 0.8,
            "avg_logprob" => -0.22,
            "no_speech_prob" => 0.01,
            "compression_ratio" => 1.0
          }
        ]
      }

      assert WhisperClient.extract_confident_text(confident_cmd) == "止まれ！"

      # 2. Desk tap guessed as "ここ" with weak avg_logprob (-0.79 <= -0.60) -> dropped!
      weak_tap = %{
        "duration" => 0.5,
        "text" => "ここ",
        "segments" => [
          %{
            "text" => "ここ",
            "start" => 0.0,
            "end" => 0.5,
            "avg_logprob" => -0.79,
            "no_speech_prob" => 0.28,
            "compression_ratio" => 1.0
          }
        ]
      }

      assert WhisperClient.extract_confident_text(weak_tap) == ""

      # 3. 30-second Mel-pad phantom jump on 0.6s noise clip -> dropped!
      mel_jump = %{
        "duration" => 0.6,
        "text" => "ここ",
        "segments" => [
          %{
            "text" => "ここ",
            "start" => 0.0,
            "end" => 29.98,
            "avg_logprob" => -0.24,
            "no_speech_prob" => 0.0,
            "compression_ratio" => 0.9
          }
        ]
      }

      assert WhisperClient.extract_confident_text(mel_jump) == ""

      # 4. Child command + trailing classroom chatter -> strips noisy tail, keeps child command!
      mixed = %{
        "duration" => 3.5,
        "text" => "前に1メートル進んで 水を",
        "segments" => [
          %{
            "text" => "前に1メートル進んで",
            "start" => 0.2,
            "end" => 2.1,
            "avg_logprob" => -0.29,
            "no_speech_prob" => 0.02,
            "compression_ratio" => 1.2
          },
          %{
            "text" => "水を",
            "start" => 2.5,
            "end" => 3.4,
            "avg_logprob" => -0.81,
            "no_speech_prob" => 0.44,
            "compression_ratio" => 1.0
          }
        ]
      }

      assert WhisperClient.extract_confident_text(mixed) == "前に1メートル進んで"
    end

    test "transcribe/2 sends in-memory multipart with vad_filter=true, temperature=0.0, and verbose_json" do
      speech_samples = for i <- 0..3_999, do: round(4_000 * :math.sin(i * 0.2))
      wav = build_pcm16_wav(speech_samples)

      plug = fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        assert raw_body =~ "name=\"vad_filter\""
        assert raw_body =~ "true"
        assert raw_body =~ "name=\"temperature\""
        assert raw_body =~ "0.0"
        assert raw_body =~ "name=\"response_format\""
        assert raw_body =~ "verbose_json"

        resp = %{
          "duration" => 1.2,
          "text" => "右に90度曲がって！",
          "segments" => [
            %{
              "text" => "右に90度曲がって！",
              "start" => 0.1,
              "end" => 1.1,
              "avg_logprob" => -0.21,
              "no_speech_prob" => 0.01,
              "compression_ratio" => 1.1
            }
          ]
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(resp))
      end

      assert {:ok, "右に90度曲がって！"} =
               WhisperClient.transcribe(wav,
                 url: "http://whisper.test/v1/audio/transcriptions",
                 req_options: [plug: plug]
               )
    end

    test "blocks unvoiced noise hallucinations ('ありがとうございました') while keeping genuine voiced polite speech" do
      alias KittAgent.Voice.AcousticFeatures

      # 1. Real voiced child/adult speech (~240Hz fundamental, 650ms) -> passes!
      voiced_samples =
        for n <- 0..(div(16_000 * 650, 1000) - 1) do
          t = n / 16_000
          round((0.75 * :math.sin(2 * :math.pi() * 240.0 * t) + 0.25 * :math.sin(2 * :math.pi() * 480.0 * t)) * 9_000)
        end

      human_acoustics = AcousticFeatures.analyze_binary(build_pcm16_wav(voiced_samples))
      assert human_acoustics.voiced_duration_ms >= 500
      assert WhisperClient.filter_hallucination("ありがとうございました", human_acoustics) == "ありがとうございました"
      assert WhisperClient.filter_hallucination("おやすみなさい", human_acoustics) == "おやすみなさい"

      # 2. Unvoiced desk friction / motor noise (0ms vocal-cord pitch) -> rejected!
      noise_samples =
        for n <- 0..(div(16_000 * 800, 1000) - 1) do
          sign = if rem(n, 2) == 0, do: 1, else: -1
          sign * (rem(n * 73 + 19, 900) + 300)
        end

      noise_acoustics = AcousticFeatures.analyze_binary(build_pcm16_wav(noise_samples))
      assert noise_acoustics.voiced_duration_ms == 0
      assert WhisperClient.filter_hallucination("ありがとうございました", noise_acoustics) == ""
      assert WhisperClient.filter_hallucination("おやすみなさい。", noise_acoustics) == ""
      assert WhisperClient.filter_hallucination("本日は晴天なり", noise_acoustics) == ""

      # 3. Weak-confidence standalone "ありがとうございました" rejected, while normal child sentence passes
      weak_thanks = %{
        "duration" => 1.2,
        "text" => "ありがとうございました",
        "segments" => [
          %{
            "text" => "ありがとうございました",
            "start" => 0.0,
            "end" => 1.1,
            "avg_logprob" => -0.68,
            "no_speech_prob" => 0.30,
            "compression_ratio" => 1.1
          }
        ]
      }

      assert WhisperClient.extract_confident_text(weak_thanks) == ""
      assert WhisperClient.filter_hallucination("【拍手】") == ""
    end
  end
end
