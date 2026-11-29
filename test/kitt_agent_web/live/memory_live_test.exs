defmodule KittAgentWeb.MemoryLiveTest do
  use KittAgentWeb.ConnCase

  import Phoenix.LiveViewTest
  alias KittAgent.{Kitts, Memories}

  setup do
    {:ok, kitt} =
      Kitts.create_kitt(%{
        "name" => "KITT-Alpha",
        "biography" => %{
          "model" => "M2",
          "vendor" => "KI",
          "birthday" => "2026-01-01",
          "hometown" => "Tokyo",
          "personality" => "Brave robot"
        }
      })

    %{kitt: kitt}
  end

  test "switches between Shared World and individual Kitt scopes, creates memories, and toggles superseded history",
       %{conn: conn, kitt: kitt} do
    {:ok, view, html} = live(conn, ~p"/kitt-web/memories")
    assert html =~ "Cognitive Memories"
    assert html =~ "Shared World"
    assert html =~ "KITT-Alpha"

    # Create Shared World memory via UI form
    view |> element("button", "+ New Memory") |> render_click()

    view
    |> form("#memory-form", %{
      "memory" => %{
        "content" => "今日のコースは白い模造紙に黒ライン",
        "memory_tier" => "core",
        "is_locked" => "true"
      }
    })
    |> render_submit()

    assert render(view) =~ "今日のコースは白い模造紙に黒ライン"

    # Prepare individual Kitt memories with superseded history
    {:ok, old_m} = Memories.create_memory(kitt, %{content: "古い状態メモ", memory_tier: "episodic"})

    {:ok, _new_m} =
      Memories.supersede_memory(old_m, %{content: "最新の状態メモ", memory_tier: "episodic"})

    {:ok, _wm} = Memories.upsert_working_memory(kitt.id, "コース試走中", ["ゴール確認"])

    {:ok, _kitt_view, kitt_html} = live(conn, ~p"/kitt-web/memories?scope=#{kitt.id}")
    assert kitt_html =~ "WORKING MIND"
    assert kitt_html =~ "コース試走中"
    assert kitt_html =~ "最新の状態メモ"
    refute kitt_html =~ "古い状態メモ"

    {:ok, _arch_view, arch_html} =
      live(conn, ~p"/kitt-web/memories?scope=#{kitt.id}&show_archived=true")

    assert arch_html =~ "古い状態メモ"
    assert arch_html =~ "Superseded →"
  end

  test "renders multi-page pagination cleanly across >10 memories", %{conn: conn, kitt: kitt} do
    for idx <- 1..12 do
      {:ok, _} = Memories.create_memory(kitt, %{content: "Episode ##{idx}"})
    end

    {:ok, _v1, html_p1} = live(conn, ~p"/kitt-web/memories?scope=#{kitt.id}")
    assert html_p1 =~ "Page 1 of 2"
    assert html_p1 =~ "Next »"

    {:ok, _v2, html_p2} = live(conn, ~p"/kitt-web/memories?scope=#{kitt.id}&page=2")
    assert html_p2 =~ "Page 2 of 2"
    assert html_p2 =~ "« Prev"
  end

  test "HomeLive and MemoryLive render cleanly even when zero Kitts are registered", %{
    conn: conn,
    kitt: kitt
  } do
    {:ok, _} = Kitts.delete(kitt)
    assert Kitts.all_kitts() == []

    {:ok, _home_view, home_html} = live(conn, ~p"/kitt-web")
    assert home_html =~ "No KITT registered yet"

    {:ok, _mem_view, mem_html} = live(conn, ~p"/kitt-web/memories")
    assert mem_html =~ "Shared World"
  end
end
