defmodule KittAgent.Memories.RecallTest do
  use KittAgent.DataCase, async: true

  alias KittAgent.{Kitts, Memories}
  alias KittAgent.Memories.Recall

  defp basis_vector(axis_idx, dim \\ 1536) do
    for i <- 0..(dim - 1), do: if(i == axis_idx, do: 1.0, else: 0.0)
  end

  defp create_kitt!(name, personality \\ "Cool and loyal partner.") do
    {:ok, kitt} =
      Kitts.create_kitt(%{
        "name" => name,
        "biography" => %{
          "model" => "Knight-2000",
          "vendor" => "Knight Industries",
          "birthday" => "2026-01-01",
          "hometown" => "Higashishirakawa",
          "personality" => personality
        }
      })

    kitt
  end

  describe "Multi-Kitt isolation & Shared World board" do
    test "strictly isolates private memories per Kitt while sharing World memories across all Kitts" do
      kitt_a = create_kitt!("KITT")
      kitt_b = create_kitt!("KARR")
      vec = basis_vector(0)

      {:ok, priv_a} =
        Memories.create_memory(kitt_a, %{
          content: "マイケルと一緒に5回転ジャンプを成功させた",
          memory_tier: "episodic",
          embedding: Pgvector.new(vec)
        })

      {:ok, priv_b} =
        Memories.create_memory(kitt_b, %{
          content: "俺様KARRは誰の命令も聞かず最高速で突っ走った",
          memory_tier: "episodic",
          embedding: Pgvector.new(vec)
        })

      {:ok, world_mem} =
        Memories.create_memory(:world, %{
          content: "今日の東白川教室は黒テープのライントレース大会フィールドだ",
          memory_tier: "semantic",
          embedding: Pgvector.new(vec)
        })

      hits_a = Recall.search_by_vector_and_text(kitt_a.id, vec, "今日の大会とジャンプ")
      ids_a = Enum.map(hits_a, & &1.id)
      assert priv_a.id in ids_a
      assert world_mem.id in ids_a
      refute priv_b.id in ids_a

      hits_b = Recall.search_by_vector_and_text(kitt_b.id, vec, "今日の大会と最高速")
      ids_b = Enum.map(hits_b, & &1.id)
      assert priv_b.id in ids_b
      assert world_mem.id in ids_b
      refute priv_a.id in ids_b
    end

    test "returns empty list [] on unrelated small talk and enforces supersede & sanctuary guards" do
      kitt = create_kitt!("KITT")

      {:ok, _} =
        Memories.create_memory(kitt, %{
          content: "赤い折り紙のゴールで停止した",
          embedding: Pgvector.new(basis_vector(1))
        })

      # Orthogonal vector & unrelated words -> 0 noise items
      assert Recall.search_by_vector_and_text(kitt.id, basis_vector(2), "明日の天気はどうかな") == []

      # Supersede lifecycle
      {:ok, old_mem} =
        Memories.create_memory(kitt, %{
          content: "超音波センサーの前に障害物がある",
          temporal_scope: "situational",
          embedding: Pgvector.new(basis_vector(3))
        })

      {:ok, new_mem} =
        Memories.supersede_memory(old_mem, %{
          content: "障害物が片付けられて進路がクリアになった",
          temporal_scope: "situational",
          embedding: Pgvector.new(basis_vector(3))
        })

      hits = Recall.search_by_vector_and_text(kitt.id, basis_vector(3), "進路の障害物")
      assert Enum.map(hits, & &1.id) == [new_mem.id]

      # Sanctuary guards: neither Core nor World memories can be superseded
      {:ok, core_mem} = Memories.create_memory(kitt, %{content: "絶対ルール", is_locked: true})
      {:ok, world_mem} = Memories.create_memory(:world, %{content: "教室の共通前提"})

      assert {:error, :cannot_supersede_core_memory} =
               Memories.supersede_memory(core_mem, %{content: "不正更新"})

      assert {:error, :cannot_supersede_world_memory} =
               Memories.supersede_memory(world_mem, %{content: "不正更新"})
    end

    test "recalls social (human & fellow Kitt) and skill memories via 1ms lexical reflex even without embeddings" do
      kitt = create_kitt!("KITT")
      peer_kitt = create_kitt!("KARR")

      {:ok, social_human} =
        Memories.create_memory(kitt, %{
          content: "たろうくんは一人称が『ぼく』で、いつも200RPMのターボ走行を頼んでくる元気な子だ",
          memory_tier: "social",
          subject_name: "たろう",
          subject_type: "human",
          importance: 4
        })

      {:ok, social_peer} =
        Memories.create_memory(kitt, %{
          content: "KARRは負けず嫌いなライバル機体だ",
          memory_tier: "social",
          subject_name: "KARR",
          subject_type: "kitt",
          subject_kitt_id: peer_kitt.id,
          importance: 4
        })

      {:ok, skill_mem} =
        Memories.create_memory(kitt, %{
          content: "青LEDを光らせながら高速で右1回転する決めポーズ",
          memory_tier: "skill",
          subject_name: "必殺トルネード",
          subject_type: "skill",
          importance: 5,
          metadata: %{"code_hint" => "cyberpi.led.on(0,0,255); mbot2.turn(372, 180)"}
        })

      # 1. Human vocative/self-intro triggers social recall without embeddings
      hits_human = Recall.fast_lexical_reflex(kitt.id, "やっほー！たろうくんが来たよ！")
      assert Enum.map(hits_human, & &1.id) == [social_human.id]

      # 2. Fellow Kitt speaker_kitt_id triggers peer social memory directly
      hits_peer =
        Recall.fast_lexical_reflex(kitt.id, "おい勝負だ！", speaker_kitt_id: peer_kitt.id)

      assert Enum.map(hits_peer, & &1.id) == [social_peer.id]

      # 3. Skill request pulls move + formats code_hint
      hits_skill =
        Recall.search_by_vector_and_text(kitt.id, nil, "必殺トルネードを見せて！", sync_touch: true)

      assert Enum.map(hits_skill, & &1.id) == [skill_mem.id]
      assert Recall.format_memory_line(hd(hits_skill)) =~ "Code hint: `cyberpi.led.on(0,0,255)"
      assert Memories.get_memory!(skill_mem.id).recall_count == 1
    end
  end
end
