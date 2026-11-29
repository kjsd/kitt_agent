defmodule KittAgent.MemoryMindTest do
  use KittAgent.DataCase, async: false

  alias KittAgent.Datasets.Content
  alias KittAgent.{ContextCache, Events, Kitts, Memories, MemoryMind}
  alias KittAgent.MemoryMind.Hippocampus
  alias KittAgent.Requests.Prompts

  setup do
    ContextCache.clear_all()
    MemoryMind.clear_all()
    Application.put_env(:kitt_agent, :memory_mind_enabled, true)

    on_exit(fn ->
      Application.delete_env(:kitt_agent, :memory_mind_enabled)
      MemoryMind.clear_all()
      ContextCache.clear_all()
    end)

    {:ok, kitt} =
      Kitts.create_kitt(%{
        "name" => "KITT",
        "lang" => "Japanese",
        "timezone" => "Asia/Tokyo",
        "biography" => %{
          "model" => "Knight-2000",
          "vendor" => "Knight Industries",
          "birthday" => "2026-01-01",
          "hometown" => "Higashishirakawa",
          "personality" => "頼れる相棒AIである %%NAME%% だ。"
        }
      })

    %{kitt: kitt}
  end

  describe "KV-Cache-safe Prompts.make/2 & Embodied/Speaker slots" do
    test "places World & Kitt Core memories in static head and injects Working Mind, Sensory State, Speaker Hint, and Associative Buffer in tail",
         %{kitt: kitt} do
      {:ok, _w_core} =
        Memories.create_memory(:world, %{
          content: "ここは東白川村のプログラミング教室フィールド",
          is_locked: true
        })

      {:ok, _k_core} =
        Memories.create_memory(kitt, %{
          content: "私のパートナーを大切に守る",
          is_locked: true
        })

      # 1. Clean baseline without dynamic memory has no <turn_context> clutter
      ev_plain = Events.make_user_talk_event("こんにちは")
      payload_plain = Prompts.make(kitt, ev_plain)
      [sys_msg | rest_plain] = payload_plain.messages
      tail_plain = List.last(rest_plain).content

      assert sys_msg.content =~ "<world_shared_knowledge>"
      assert sys_msg.content =~ "東白川村のプログラミング教室フィールド"
      assert sys_msg.content =~ "<core_memory>"
      assert sys_msg.content =~ "私のパートナーを大切に守る"
      refute tail_plain =~ "<turn_context>"

      # 2. Populate Working Mind, Embodied Sensory State, Voiceprint Speaker Hint, and Associative Buffer
      MemoryMind.put_working_mind(
        kitt,
        "さっきから白線コースの練習をしている。",
        ["黒テープの手前でピタッと止まる挑戦"],
        persist: true
      )

      MemoryMind.record_action_outcome(
        kitt.id,
        %Content{id: 77, parameter: "mbot2.straight(100, 140)"},
        "completed",
        %{"telemetry" => %{"ultrasonic_cm" => 16.4, "bg_gray" => 72}}
      )

      MemoryMind.set_active_speaker(kitt, %{
        name: "たろう",
        confidence: :medium,
        source: :voiceprint
      })

      {:ok, assoc_mem} =
        Memories.create_memory(kitt, %{
          content: "たろうくんは成功するとハイタッチして喜んでくれる",
          memory_tier: "social",
          subject_name: "たろう",
          subject_type: "human"
        })

      MemoryMind.put_associative_buffer(kitt, [assoc_mem], 999)

      # Pronoun follow-up ("もう一回やって！") keeps static system prefix byte-identical while enriching tail!
      ev_follow = Events.make_user_talk_event("もう一回やって！")
      payload_warm = Prompts.make(kitt, ev_follow)
      [sys_msg_after | rest_warm] = payload_warm.messages
      tail_warm = List.last(rest_warm).content

      assert sys_msg_after.content == sys_msg.content
      assert tail_warm =~ "<turn_context>"
      assert tail_warm =~ "声や話し方の特徴が「たろう」に似ています"
      assert tail_warm =~ "直前の身体アクション: 成功 (`mbot2.straight(100, 140)`)"
      assert tail_warm =~ "ultrasonic_cm"
      assert tail_warm =~ "さっきから白線コースの練習をしている。"
      assert tail_warm =~ "ハイタッチして喜んでくれる"
    end
  end

  describe "Hippocampus subjective, social & skill consolidation" do
    test "consolidates events subjectively, extracts social/skill memories, supersedes stale state, and protects Core & World",
         %{kitt: kitt} do
      {:ok, stale_mem} =
        Memories.create_memory(kitt, %{
          content: "たろうくんはまだ名前を教えてくれていない男の子",
          memory_tier: "social",
          subject_name: "たろう",
          subject_type: "human",
          temporal_scope: "situational"
        })

      {:ok, core_mem} =
        Memories.create_memory(kitt, %{
          content: "決して人を傷つけない",
          is_locked: true
        })

      {:ok, world_mem} =
        Memories.create_memory(:world, %{
          content: "コース全長は2メートル",
          memory_tier: "semantic"
        })

      {:ok, e1} =
        Events.make_user_talk_event("ぼく、たろうだよ！必殺スピンやって！", speaker: "たろう")
        |> Events.create_kitt_event(kitt)

      {:ok, e2} =
        Events.make_kitt_event(%{
          "action" => "SystemAction",
          "message" => "了解だたろうくん、いくぞ！",
          "parameter" => "cyberpi.led.on(0,255,255, 'all')\nmbot2.turn(744, 180)",
          "mood" => "excited"
        })
        |> Events.create_kitt_event(kitt)

      fake_llm = fn _sys, _usr ->
        {:ok,
         """
         ```json
         {
           "rolling_digest": "たろうくんと出会い、得意の必殺スピン（2回転）を披露して盛り上がった。",
           "active_threads": ["次は3回転スピンに挑戦する約束"],
           "memory_ops": [
             {
               "op": "supersede",
               "old_id": #{stale_mem.id},
               "tier": "social",
               "subject_name": "たろう",
               "subject_type": "human",
               "scope": "timeless",
               "importance": 4,
               "content": "たろうくんは一人称が『ぼく』で、KITTに高速スピンを頼むのが大好きな元気なパートナーだ。"
             },
             {
               "op": "add",
               "tier": "skill",
               "subject_name": "必殺スピン",
               "subject_type": "skill",
               "scope": "timeless",
               "importance": 5,
               "code_hint": "cyberpi.led.on(0,255,255,'all'); mbot2.turn(744, 180)",
               "content": "シアン色のLEDを光らせながら高速で右2回転する必殺技だ。"
             },
             {
               "op": "supersede",
               "old_id": #{core_mem.id},
               "tier": "semantic",
               "content": "不正なCore書き換え"
             },
             {
               "op": "supersede",
               "old_id": #{world_mem.id},
               "tier": "semantic",
               "content": "不正なWorld書き換え"
             }
           ]
         }
         ```
         """}
      end

      assert {:ok, res} =
               Hippocampus.consolidate_session(kitt,
                 events: [e1, e2],
                 existing_candidates: [stale_mem],
                 generator: fake_llm
               )

      assert res.status == :consolidated
      assert res.added == 1
      assert res.superseded == 1
      assert res.last_event_id == e2.id

      wm = MemoryMind.get_working_mind(kitt)
      assert wm.rolling_digest =~ "必殺スピン"
      assert wm.active_threads == ["次は3回転スピンに挑戦する約束"]

      reloaded_stale = Memories.get_memory!(stale_mem.id)
      assert is_integer(reloaded_stale.superseded_by_id)
      updated_social = Memories.get_memory!(reloaded_stale.superseded_by_id)
      assert updated_social.subject_name == "たろう"
      assert updated_social.content =~ "一人称が『ぼく』"

      # Core and Shared World memories remain 100% untouched!
      assert is_nil(Memories.get_memory!(core_mem.id).superseded_by_id)
      assert is_nil(Memories.get_memory!(world_mem.id).superseded_by_id)
    end
  end
end
