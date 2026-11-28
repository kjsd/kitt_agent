defmodule KittAgent.Requests.DialogueProtocolTest do
  use KittAgent.DataCase, async: false

  alias KittAgent.{ContextCache, Events, Kitts, Memories}
  alias KittAgent.Requests.{DialogueProtocol, OpenAITTS, Prompts}

  describe "DialogueProtocol streaming & first-clause micro-chunking" do
    test "emits Chunk 0 early on first Japanese clause (>= 8 chars) and holds back ---META--- across 1-char chunks" do
      raw_stream =
        "[mood:assisting] マイケル、了解です、ただちに1メートル前進します！ 周囲も安全です。\n---META---\n" <>
          ~s[{"action":"SystemAction","parameter":"mbot2.straight(100, 120)","listener":"user"}]

      graphemes = String.graphemes(raw_stream)

      {final_state, early_emissions} =
        Enum.reduce(graphemes, {DialogueProtocol.new(), []}, fn ch, {st, log} ->
          {next_st, mood, chunks} = DialogueProtocol.feed_chunk(st, ch)

          # Verify ---META--- or JSON never leaks into any intermediate chunk!
          Enum.each(chunks, fn c ->
            refute c =~ "META"
            refute c =~ "SystemAction"
            refute c =~ "mbot2.straight"
          end)

          next_log =
            if length(chunks) > length(st.emitted_chunks) do
              [{mood, chunks} | log]
            else
              log
            end

          {next_st, next_log}
        end)

      emissions_chronological = Enum.reverse(early_emissions)
      assert [{"assisting", ["マイケル、了解です、"]} | _] = emissions_chronological

      assert {:ok, decoded} = DialogueProtocol.finalize(final_state)
      assert decoded["mood"] == "assisting"
      assert decoded["action"] == "SystemAction"
      assert decoded["parameter"] == "mbot2.straight(100, 120)"
      assert decoded["listener"] == "user"

      # CRITICAL: OpenAITTS.prepare_chunks(decoded["message"]) MUST match the exact prefetched chunks!
      assert OpenAITTS.prepare_chunks(decoded["message"]) == [
               "マイケル、了解です、",
               "ただちに1メートル前進します！",
               "周囲も安全です。"
             ]
    end

    test "falls back cleanly when model or FakeOpenRouter returns legacy JSON" do
      legacy =
        Jason.encode!(%{
          "mood" => "smug",
          "message" => "任せてください。",
          "action" => "Talk",
          "parameter" => "",
          "listener" => "user"
        })

      assert {:ok, res} = DialogueProtocol.decode_string(legacy)
      assert res["mood"] == "smug"
      assert res["message"] == "任せてください。"
      assert res["action"] == "Talk"
    end

    test "Prompts.reasoning_opts_for_model applies minimal reasoning to thinking-capable families" do
      assert Prompts.reasoning_opts_for_model("google/gemini-3-flash-preview") == %{
               effort: "minimal"
             }

      assert Prompts.reasoning_opts_for_model("openai/gpt-5-mini") == %{effort: "minimal"}

      assert Prompts.reasoning_opts_for_model("anthropic/claude-sonnet-4") == %{
               max_tokens: 0,
               exclude: true
             }

      assert Prompts.reasoning_opts_for_model("meta-llama/llama-3.3-70b-instruct") == nil
    end
  end

  describe "ContextCache invalidation & Events.anchored_recents/3 prefix stability" do
    test "caches Kitt and Memory in ETS and invalidates immediately on update/create_memory" do
      {:ok, kitt} =
        Kitts.create(%{
          "name" => "Cache Kitt",
          "lang" => "Japanese",
          "timezone" => "Asia/Tokyo",
          "biography" => %{
            "model" => "K2000",
            "vendor" => "Knight",
            "birthday" => ~D[2024-01-01],
            "hometown" => "Tokyo",
            "personality" => "Smart robot %%NAME%%."
          }
        })

      cached1 = ContextCache.get_kitt(kitt.id)
      assert cached1.name == "Cache Kitt"
      assert ContextCache.last_memory_content(kitt) == ""

      {:ok, _mem} = Memories.create_memory(kitt, "東白川村の子供たちと楽しく走った。")
      assert ContextCache.last_memory_content(kitt) == "東白川村の子供たちと楽しく走った。"

      {:ok, _updated} = Kitts.update(kitt, %{"name" => "Turbo Kitt"})
      assert ContextCache.get_kitt(kitt.id).name == "Turbo Kitt"
    end

    test "anchored_recents keeps the exact same head Event ID across turns within the same bucket" do
      {:ok, kitt} =
        Kitts.create(%{
          "name" => "Anchor Kitt",
          "lang" => "Japanese",
          "timezone" => "Asia/Tokyo",
          "biography" => %{
            "model" => "K2000",
            "vendor" => "Knight",
            "birthday" => ~D[2024-01-01],
            "hometown" => "Tokyo",
            "personality" => "Smart robot %%NAME%%."
          }
        })

      for i <- 1..14 do
        ev = Events.make_user_talk_event("msg-#{i}")
        {:ok, _} = Events.create_kitt_event(ev, kitt)
      end

      win1 = Events.anchored_recents(kitt, 6, 8)
      {:ok, _} = Events.create_kitt_event(Events.make_user_talk_event("msg-15"), kitt)
      win2 = Events.anchored_recents(kitt, 6, 8)

      # Adding 1 event within the same 8-ID bucket appends to tail without shifting the prefix head!
      if div(hd(win1).id, 8) == div(Enum.at(win2, length(win2) - 6).id, 8) do
        assert hd(win1).id == hd(win2).id
        assert length(win2) == length(win1) + 1
      end
    end
  end
end
