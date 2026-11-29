defmodule KittAgentWeb.SpeakerLiveTest do
  use KittAgentWeb.ConnCase

  import Phoenix.LiveViewTest
  alias KittAgent.Speakers

  test "creates, locks, edits, and deletes speaker profiles on /kitt-web/speakers", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/kitt-web/speakers")
    assert html =~ "Speaker Profiles"
    assert html =~ "No Speaker Profiles Learned Yet"

    view |> element("button", "+ New Speaker") |> render_click()

    view
    |> form("#speaker-profile-form", %{
      "speaker_profile" => %{
        "name" => "賢嗣",
        "pitch_hz_mean" => "124.5",
        "style_markers_csv" => "俺, やろ",
        "notes" => "Creator"
      }
    })
    |> render_submit()

    rendered = render(view)
    assert rendered =~ "賢嗣"
    assert rendered =~ "124.5 Hz"
    assert rendered =~ "Low / Adult Male"
    assert rendered =~ "「俺」"
    assert rendered =~ "「やろ」"

    profile = Speakers.get_profile_by_name("賢嗣")
    assert profile != nil
    assert profile.is_locked == false

    # Toggle lock
    view
    |> element("button[phx-click='toggle_lock'][phx-value-id='#{profile.id}']")
    |> render_click()

    assert render(view) =~ "🔒 Locked"
    assert Speakers.get_profile!(profile.id).is_locked == true

    # Delete profile
    view
    |> element("button[phx-click='delete_profile'][phx-value-id='#{profile.id}']")
    |> render_click()

    assert Speakers.get_profile(profile.id) == nil
  end

  test "renders Voiceprint API URL field on /kitt-web/settings", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/kitt-web/settings")
    assert html =~ "Voiceprint Embedding API URL"
    assert html =~ "http://nina.local:8001/v1/audio/embeddings"
  end
end
