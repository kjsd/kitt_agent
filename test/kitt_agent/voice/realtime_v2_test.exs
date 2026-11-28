defmodule KittAgent.Voice.RealtimeV2Test do
  use KittAgent.DataCase, async: false

  alias KittAgent.Datasets.Content
  alias KittAgent.{Kitts, Repo, SystemActions, Talks}
  alias KittAgent.Requests.OpenRouter
  alias KittAgent.Voice.TurnCoordinator
  alias KittAgentWeb.TalkerSocket

  import Ecto.Query

  defp create_test_kitt(name) do
    {:ok, kitt} =
      Kitts.create(%{
        "name" => name,
        "lang" => "Japanese",
        "timezone" => "Asia/Tokyo",
        "biography" => %{
          "model" => "Knight 2000",
          "vendor" => "Knight Industries",
          "birthday" => ~D[1982-09-26],
          "hometown" => "Los Angeles",
          "personality" => "Brave and witty partner %%NAME%%."
        }
      })

    on_exit(fn ->
      File.rm_rf(Kitts.resource(kitt))
      SystemActions.clear_queue(kitt.id)
      Talks.clear_queue(kitt.id)
    end)

    kitt
  end

  defp loud_pcm_s16le(num_samples) do
    for i <- 0..(num_samples - 1), into: <<>> do
      sample = round(5_000 * :math.sin(i * 0.25))
      <<sample::little-signed-16>>
    end
  end

  describe "TalkerSocket v2 upstream binary PCM & Stage 1 hold coalescing" do
    test "holds phrase 1 while vad_active is true and merges with phrase 2 into a single turn" do
      kitt = create_test_kitt("Stage1 Kitt")
      test_pid = self()
      {:ok, stt_counter} = Agent.start_link(fn -> 0 end)

      seq_stt_plug = fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)
        idx = Agent.get_and_update(stt_counter, &{&1 + 1, &1 + 1})
        phrase = if idx == 1, do: "前に1メートル進んで", else: "右に90度曲がって！"

        resp = %{
          "duration" => 1.5,
          "text" => phrase,
          "segments" => [
            %{
              "text" => phrase,
              "start" => 0.1,
              "end" => 1.4,
              "avg_logprob" => -0.18,
              "no_speech_prob" => 0.01,
              "compression_ratio" => 1.0
            }
          ]
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(resp))
      end

      talk_fun = fn _kitt, merged_text, _opts ->
        send(test_pid, {:turn_executed, merged_text})
        {:ok, %Content{action: "SystemAction", message: "了解！"}}
      end

      {:push, {:text, welcome_json}, ws_state} =
        TalkerSocket.init(%{
          kitt_id: kitt.id,
          protocol_version: 2,
          stt_opts: [
            url: "http://whisper.test/v1/audio/transcriptions",
            req_options: [plug: seq_stt_plug]
          ],
          turn_opts: [talk_fun: talk_fun]
        })

      assert %{"type" => "connected", "protocol_version" => 2} = Jason.decode!(welcome_json)

      pcm = loud_pcm_s16le(3_200)

      # 1. Stream seq=1 and commit
      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_start", "seq" => 1, "sample_rate" => 16_000}),
           [opcode: :text]},
          ws_state
        )

      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {<<0x01, 1::unsigned-big-32, pcm::binary>>, [opcode: :binary]},
          ws_state
        )

      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_commit", "seq" => 1}), [opcode: :text]},
          ws_state
        )

      # 2. Immediately start seq=2 BEFORE processing seq=1's STT completion (child continued speaking!)
      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_start", "seq" => 2, "sample_rate" => 16_000}),
           [opcode: :text]},
          ws_state
        )

      assert_receive {:stt_result, 1, {:ok, "前に1メートル進んで"}}, 1_000

      {:ok, ws_state} =
        TalkerSocket.handle_info({:stt_result, 1, {:ok, "前に1メートル進んで"}}, ws_state)

      # Must NOT fire LLM yet while vad_active == true!
      refute_receive {:turn_executed, _}, 50

      # 3. Finish seq=2 and commit
      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {<<0x01, 2::unsigned-big-32, pcm::binary>>, [opcode: :binary]},
          ws_state
        )

      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_commit", "seq" => 2}), [opcode: :text]},
          ws_state
        )

      assert_receive {:stt_result, 2, {:ok, "右に90度曲がって！"}}, 1_000

      {:ok, ws_state} =
        TalkerSocket.handle_info({:stt_result, 2, {:ok, "右に90度曲がって！"}}, ws_state)

      # Exactly ONE combined turn is executed!
      assert_receive {:turn_executed, "前に1メートル進んで 右に90度曲がって！"}, 1_000
      assert ws_state.held_utterances == []
    end

    test "immediately flushes held utterance when subsequent noise burst sends audio_stream_abort" do
      kitt = create_test_kitt("AbortFlush Kitt")
      test_pid = self()

      talk_fun = fn _kitt, text, _opts ->
        send(test_pid, {:turn_executed, text})
        {:ok, %Content{action: "Talk", message: "はい！"}}
      end

      {:push, _welcome, ws_state} =
        TalkerSocket.init(%{
          kitt_id: kitt.id,
          protocol_version: 2,
          turn_opts: [talk_fun: talk_fun]
        })

      # Simulate seq=1 STT arriving while seq=2 (short desk bump) has vad_active == true
      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_start", "seq" => 2}), [opcode: :text]},
          %{ws_state | in_flight_stt: 1}
        )

      {:ok, ws_state} =
        TalkerSocket.handle_info({:stt_result, 1, {:ok, "止まれ！"}}, ws_state)

      refute_receive {:turn_executed, _}, 30

      # Android VAD rejects <320ms bump and sends audio_stream_abort -> held "止まれ！" flushes immediately!
      {:ok, ws_state} =
        TalkerSocket.handle_in(
          {Jason.encode!(%{"type" => "audio_stream_abort", "seq" => 2}), [opcode: :text]},
          ws_state
        )

      assert_receive {:turn_executed, "止まれ！"}, 1_000
      assert ws_state.held_utterances == []

      # Also verify empty/noise STT pushes `stt_ignored` so Android immediately returns to LISTENING
      {:push, {:text, ignored_json}, _ws_state} =
        TalkerSocket.handle_info({:stt_result, 3, {:ok, ""}}, %{ws_state | in_flight_stt: 1})

      assert %{"type" => "stt_ignored", "seq" => 3} = Jason.decode!(ignored_json)
    end
  end

  describe "Stage 2 TurnCoordinator cooperative :atomics cancellation & Postgrex safety" do
    test "cancels in-flight thinking turn without killing DB connection and enqueues only ONE SystemAction" do
      kitt = create_test_kitt("Stage2 Kitt")
      test_pid = self()

      llm_plug = fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(raw_body)

        user_prompt =
          decoded["messages"]
          |> Enum.filter(&(&1["role"] == "user"))
          |> Enum.at(-2)
          |> Map.get("content")

        conn =
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_chunked(200)

        if String.contains?(user_prompt, "そのあと右に曲がって") do
          # Combined turn 2 -> completes cleanly!
          sse1 =
            "data: " <>
              Jason.encode!(%{
                "choices" => [
                  %{
                    "delta" => %{
                      "content" =>
                        "[mood:assisting] 了解です、前進してから右に曲がります！\n---META---\n" <>
                          ~s[{"action":"SystemAction","parameter":"mbot2.straight(100, 120)\\nmbot2.turn(93, 120)","listener":"user"}]
                    }
                  }
                ]
              }) <> "\n\n"

          {:ok, conn} = Plug.Conn.chunk(conn, sse1)
          {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
          conn
        else
          # Turn 1 -> streams slow tokens while thinking (no TTS audio yet!)
          send(test_pid, :turn1_llm_streaming)

          {:ok, conn} =
            Plug.Conn.chunk(
              conn,
              "data: " <>
                Jason.encode!(%{"choices" => [%{"delta" => %{"content" => "[mood:assisting] "}}]}) <>
                "\n\n"
            )

          Process.sleep(160)

          {:ok, conn} =
            Plug.Conn.chunk(
              conn,
              "data: " <>
                Jason.encode!(%{
                  "choices" => [
                    %{
                      "delta" => %{
                        "content" =>
                          "前進します！\n---META---\n" <>
                            ~s[{"action":"SystemAction","parameter":"mbot2.straight(100, 120)","listener":"user"}]
                      }
                    }
                  ]
                }) <> "\n\n"
            )

          {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
          conn
        end
      end

      prev_req_cfg = Application.get_env(:kitt_agent, KittAgent.Requests, [])

      Application.put_env(:kitt_agent, KittAgent.Requests,
        talk: [enable_tts: false, enable_summarizer: false]
      )

      on_exit(fn ->
        Application.put_env(:kitt_agent, KittAgent.Requests, prev_req_cfg)
      end)

      talk_fun = fn k, text, opts ->
        res = OpenRouter.talk(k, text, Keyword.put(opts, :req_options, plug: llm_plug))
        send(test_pid, {:openrouter_finished, text, res})
        res
      end

      assert {:ok, :started} =
               TurnCoordinator.submit_utterance(kitt.id, "前に1メートル進んで", talk_fun: talk_fun)

      assert_receive :turn1_llm_streaming, 1_000

      # Child adds second half while Turn 1 is still thinking!
      assert {:ok, :coalesced} =
               TurnCoordinator.submit_utterance(kitt.id, "そのあと右に曲がって！", talk_fun: talk_fun)

      assert_receive {:openrouter_finished, "前に1メートル進んで", {:error, :cancelled}}, 2_000

      assert_receive {:openrouter_finished, "前に1メートル進んで そのあと右に曲がって！",
                      {:ok, %Content{action: "SystemAction"} = final_content}},
                     2_000

      # CRITICAL: mBot2 queue must contain ONLY the single merged SystemAction!
      action1 = SystemActions.Queue.dequeue(kitt.id)
      assert action1 != nil
      assert action1.id == final_content.id
      assert action1.parameter =~ "mbot2.turn(93, 120)"
      assert SystemActions.Queue.dequeue(kitt.id) == nil

      # Verify DB only persisted the merged assistant response (zero orphan Turn 1 rows!)
      assistant_contents =
        from(c in Content,
          join: e in assoc(c, :event),
          where: e.kitt_id == ^kitt.id and e.role == "assistant"
        )
        |> Repo.all()

      assert length(assistant_contents) == 1
    end
  end

  describe "v2 PCM sub-chunk TTS streaming & mBot2 simultaneous Speech x Action sync barrier" do
    test "streams 0x02 binary PCM without temp chunk files and fires SystemAction simultaneously with Chunk 0 audio" do
      kitt = create_test_kitt("SyncBarrier Kitt")
      test_pid = self()

      # Register current test process as a v=2 WebSocket client!
      {:ok, _} = Talks.register_ws(kitt.id, 2)

      llm_plug = fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)

        conn =
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_chunked(200)

        stream_text =
          "[mood:assisting] マイケル、了解です、ただちに前進します！ 周囲の安全もバッチリです。\n---META---\n" <>
            ~s[{"action":"SystemAction","parameter":"mbot2.straight(100, 150)","listener":"user"}]

        {:ok, conn} =
          Plug.Conn.chunk(
            conn,
            "data: " <>
              Jason.encode!(%{"choices" => [%{"delta" => %{"content" => stream_text}}]}) <> "\n\n"
          )

        {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
        conn
      end

      {:ok, tts_chunk_counter} = Agent.start_link(fn -> 0 end)

      tts_plug = fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(raw_body)
        assert decoded["response_format"] == "pcm"

        call_no = Agent.get_and_update(tts_chunk_counter, &{&1 + 1, &1 + 1})

        # Delay later chunks so we can prove mBot2 SystemAction ALREADY fired on Chunk 0!
        if call_no >= 2 do
          send(test_pid, {:tts_later_chunk_started, call_no})
          Process.sleep(220)
        end

        # 10,000 bytes of 16-bit PCM (> 7,056 bytes -> 2 binary sub-chunks per sentence!)
        pcm_payload = :binary.copy(<<12, 0>>, 5_000)

        conn
        |> Plug.Conn.put_resp_header("x-audio-sample-rate", "44100")
        |> Plug.Conn.put_resp_content_type("audio/pcm")
        |> Plug.Conn.send_resp(200, pcm_payload)
      end

      prev_req_cfg = Application.get_env(:kitt_agent, KittAgent.Requests, [])

      Application.put_env(:kitt_agent, KittAgent.Requests,
        talk: [enable_tts: true, enable_summarizer: false]
      )

      on_exit(fn ->
        Application.put_env(:kitt_agent, KittAgent.Requests, prev_req_cfg)
      end)

      assert {:ok, %Content{action: "SystemAction"} = persisted_content} =
               OpenRouter.talk(kitt, "前に1メートル進んで！",
                 req_options: [plug: llm_plug],
                 speech_opts: [
                   base_url: "http://bridge.test/v1",
                   req_options: [plug: tts_plug]
                 ]
               )

      # 1. `talk_meta` arrives strictly before the first `0x02` PCM frame!
      assert_receive {:ws_push, meta_json}, 1_500
      assert %{"type" => "talk_meta", "mood" => "assisting"} = Jason.decode!(meta_json)

      # 2. First 80ms (`7,056` bytes) `0x02` binary PCM frame arrives immediately!
      assert_receive {:ws_push_binary,
                      <<0x02, 0::unsigned-big-32, 44_100::unsigned-big-32, first_pcm::binary>>},
                     1_500

      assert byte_size(first_pcm) == 7_056
      assert rem(byte_size(first_pcm), 2) == 0
      refute SystemActions.thinking?(kitt.id)

      # 3. Wait until Chunk 2 TTS starts (meaning full TTS is STILL ~220ms away from finishing!)
      #    and verify mBot2's `SystemAction` is ALREADY in `SystemActions.Queue`!
      assert_receive {:tts_later_chunk_started, _}, 1_500
      early_action = SystemActions.Queue.dequeue(kitt.id)
      assert early_action != nil
      assert early_action.id == persisted_content.id
      assert early_action.parameter == "mbot2.straight(100, 150)"

      # 4. Now wait for `talk_complete` after all chunks finish
      assert_receive {:ws_push, complete_json}, 2_000
      complete = Jason.decode!(complete_json)
      assert complete["type"] == "talk_complete"
      assert is_binary(complete["audio_path"])

      # 5. Queue must still be empty (at-most-once guarantee — NO duplicate enqueue at end of TTS!)
      assert SystemActions.Queue.dequeue(kitt.id) == nil

      # 6. Zero temporary `chunk_*.wav` files were written to disk; only the 1 final WAV exists!
      {:ok, files} = File.ls(Kitts.resource(kitt))
      refute Enum.any?(files, &String.starts_with?(&1, "chunk_"))
      assert length(files) == 1
    end
  end
end
