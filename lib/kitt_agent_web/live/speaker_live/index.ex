defmodule KittAgentWeb.SpeakerLive.Index do
  use KittAgentWeb, :live_view

  alias KittAgent.Datasets.SpeakerProfile
  alias KittAgent.Speakers
  alias KittAgent.Voice.VoiceprintClient

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Speaker Profiles")
     |> assign(:profiles, Speakers.list_profiles())
     |> assign(:voiceprint_url, VoiceprintClient.voiceprint_url())
     |> assign(:modal_profile, nil)
     |> assign(:form, nil)}
  end

  @impl true
  def handle_event("new_profile", _params, socket) do
    profile = %SpeakerProfile{}
    changeset = Speakers.change_profile(profile)

    {:noreply,
     socket
     |> assign(:modal_profile, profile)
     |> assign(:form, to_form(changeset, as: "speaker_profile"))}
  end

  def handle_event("edit_profile", %{"id" => id}, socket) do
    profile = Speakers.get_profile!(String.to_integer(id))
    changeset = Speakers.change_profile(profile)

    {:noreply,
     socket
     |> assign(:modal_profile, profile)
     |> assign(:form, to_form(changeset, as: "speaker_profile"))}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, modal_profile: nil, form: nil)}
  end

  def handle_event("save_profile", %{"speaker_profile" => raw_params}, socket) do
    markers =
      (raw_params["style_markers_csv"] || "")
      |> String.split([",", "、"])
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    attrs =
      raw_params
      |> Map.drop(["style_markers_csv"])
      |> Map.put("style_markers", markers)

    result =
      case socket.assigns.modal_profile do
        %SpeakerProfile{id: nil} -> Speakers.create_profile(attrs)
        %SpeakerProfile{} = existing -> Speakers.update_profile(existing, attrs)
      end

    case result do
      {:ok, _saved} ->
        {:noreply,
         socket
         |> assign(:profiles, Speakers.list_profiles())
         |> assign(:modal_profile, nil)
         |> assign(:form, nil)
         |> put_flash(:info, "Speaker profile saved.")}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset, as: "speaker_profile"))}
    end
  end

  def handle_event("toggle_lock", %{"id" => id}, socket) do
    profile = Speakers.get_profile!(String.to_integer(id))
    {:ok, _} = Speakers.toggle_lock(profile)

    {:noreply,
     socket
     |> assign(:profiles, Speakers.list_profiles())
     |> put_flash(:info, "Updated lock status.")}
  end

  def handle_event("delete_profile", %{"id" => id}, socket) do
    profile = Speakers.get_profile!(String.to_integer(id))
    {:ok, _} = Speakers.delete_profile(profile)

    {:noreply,
     socket
     |> assign(:profiles, Speakers.list_profiles())
     |> put_flash(:info, "Deleted speaker profile.")}
  end

  def pitch_band_label(nil), do: nil
  def pitch_band_label(hz) when hz < 165.0, do: {"Low / Adult Male", "badge-info"}
  def pitch_band_label(hz) when hz < 245.0, do: {"Mid / Adult Female", "badge-secondary"}
  def pitch_band_label(_hz), do: {"High / Child", "badge-accent"}

  def format_markers_csv(nil), do: ""
  def format_markers_csv(list) when is_list(list), do: Enum.join(list, ", ")
end
