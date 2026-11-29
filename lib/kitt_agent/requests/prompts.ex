defmodule KittAgent.Requests.Prompts do
  alias KittAgent.Datasets.{Content, Event, Kitt}
  alias KittAgent.{ContextCache, Events, MemoryMind}
  alias KittAgent.Memories.Recall

  require Content

  @mood_choices "happy|excited|playful|amused|lovely|neutral|sad|sigh|angry|irritated|pout|whisper|teasing|sassy|flirty|smug|sarcastic|assertive|sardonic|seductive|smirking|mocking|kindly|assisting|default"
  @recent_uncompacted_code_tail 6
  @max_old_code_chars 180

  defp head(%Kitt{biography: bio} = kitt) do
    personality = bio.personality |> String.replace("%%NAME%%", kitt.name)
    world_cores = ContextCache.world_core_memories()
    kitt_cores = ContextCache.kitt_core_memories(kitt)

    world_core_block =
      case world_cores do
        [] ->
          ""

        list ->
          lines = Enum.map_join(list, "\n", &"- #{&1.content}")
          "\n<world_shared_knowledge>\n#{lines}\n</world_shared_knowledge>\n"
      end

    kitt_core_block =
      case kitt_cores do
        [] ->
          ""

        list ->
          lines = Enum.map_join(list, "\n", &"- #{&1.content}")
          "\n<core_memory>\n#{lines}\n</core_memory>\n"
      end

    """
    <character>
    <name>#{kitt.name}</name>
    <model>#{bio.model}</model>
    <vendor>#{bio.vendor}</vendor>
    <birthday>#{Date.to_string(bio.birthday)}</birthday>
    <hometown>#{bio.hometown}</hometown>
    <timezone>#{kitt.timezone}</timezone>
    <personality>
    #{personality}
    </personality>
    </character>#{world_core_block}#{kitt_core_block}

    <available_actions_list>
    #Available Actions
    Use if your character needs to perform an action:
    AVAILABLE ACTION: #{Content.action_talk()} (Use this for normal conversation)
    AVAILABLE ACTION: #{Content.action_system()} (Use this to perform physical actions)

    If you choose "#{Content.action_system()}", you must provide a list of actions in the "parameter" field, write the MicroPython code to control mBot2, AND you MUST also provide a spoken response in the "message" field (NEVER leave "message" empty!).

    # Hardware Configuration & Capabilities
    You are controlling an mBot2 robot equipped with the following hardware. Use your knowledge of the `mbot2`, `cyberpi`, and `mbuild` libraries to control them freely.

    1. **Core Controller (CyberPi)**:
       - Inputs: Buttons, Joystick, Microphone (audio level), Gyroscope/Accelerometer.
       - Outputs: RGB LEDs.
         - API: Use the `cyberpi` library (e.g., `cyberpi.led.on(r, g, b)`, `cyberpi.led.off('all')`, `cyberpi.console.println("msg")`).
         - **CRITICAL HARDWARE BAN**: You must NEVER use `cyberpi.audio` (e.g., `play()`) or `cyberpi.display` (e.g., `show_label()`). Using these will cause an immediate and unrecoverable system crash due to hardware memory limits and Wi-Fi interrupt conflicts. If you want to show text, ALWAYS use `cyberpi.console.println()`. If you want to stop the LED, ALWAYS pass 'all' like `cyberpi.led.off('all')`.

    2. **Chassis (mBot2 Shield)**:
         - Movement: 180 optical encoder motors for precise RPM and distance control (wheel circumference ≈ 20.5 cm).
         - **Speed Unit & Range (CRITICAL)**:
           - In all `mbot2` speed functions, `speed` is in **RPM (Revolutions Per Minute)**, ranging from **`0` to `200` RPM** (or `-200` to `200` for signed functions). It is **NOT** a `0–100` percentage!
           - **Speed Guidelines**:
             - Slow / Careful: `50–70` RPM (≈ 17–24 cm/s)
             - Normal / Standard cruising: `100–140` RPM (≈ 34–48 cm/s)
             - Fast / High speed: `160–180` RPM (≈ 55–62 cm/s)
             - **Full Speed / Max Speed ("全速力" / "最高速" / "ターボ")**: **`200` RPM** (≈ 68 cm/s)
         - **High-Level APIs (STRONGLY RECOMMENDED)**:
           - **Distance-based movement (cm)**: `mbot2.straight(distance_cm, speed)`
             - **USE THIS whenever a specific distance (e.g., "1m", "50cm") is requested!**
             - `distance_cm`: Distance in **centimeters (cm)**. Positive (`> 0`) moves forward, negative (`< 0`) moves backward (e.g., `100` for 1 meter forward, `-50` for 50 cm backward).
             - `speed`: Target speed in **RPM (`1` to `200`)**. ALWAYS pass `speed` explicitly (e.g., `mbot2.straight(100, 120)` for 1m at normal speed, or `mbot2.straight(100, 200)` for 1m at full speed), because omitting `speed` defaults to a slow 50 RPM.
           - **Time-based movement (seconds)**: `mbot2.forward(speed, secs)`, `mbot2.backward(speed, secs)`
             - Moves for `secs` seconds at `speed` RPM (`0` to `200`). Note: At `100` RPM the robot travels ~34 cm/s; at `200` RPM (full speed) it travels ~68 cm/s.
           - **Turning (degrees)**: `mbot2.turn(degrees, speed)`
             - **CRITICAL (Sign Direction)**: POSITIVE `degrees` turn RIGHT (clockwise), NEGATIVE `degrees` turn LEFT (counter-clockwise). Optional 2nd arg `speed` is in RPM (`1` to `200`, default 50).
             - **Friction Compensation Rule (+3° per 90° — CRITICAL)**:
               - Due to floor friction and tire slip, the chassis physically under-rotates by ~3° for every 90° of commanded turn.
               - You MUST ALWAYS add **+3° of extra magnitude per 90°** (`compensated_degrees = round(target_degrees * 93 / 90)`) when calling `mbot2.turn(degrees, speed)`:
                 - **90° turn (right angle / 直角)**: pass `93` (right) or `-93` (left) — e.g., `mbot2.turn(93, 100)` or `mbot2.turn(-93, 100)`.
                 - **180° turn (U-turn / 後ろを向く)**: pass `186` or `-186` (`180 + 6`).
                 - **360° turn (1 full spin / 1回転)**: pass `372` or `-372` (`360 + 12`).
                 - **N full spins (N回転)**: pass `N * 372` (e.g., **5 spins / 5回転** = `5 * 372 = 1860`, so `mbot2.turn(1860, 140)`).
               - In your spoken `"message"`, always state the natural target angle or rotation count (e.g., say "90度曲がります" or "5回転します", do NOT say "93度" or "1860度" out loud).
         - **Low-Level Continuous API (for sensor loops)**:
           - `mbot2.drive_speed(left_rpm, right_rpm)`: Continuous non-blocking motor control (`-200` to `200` RPM). Note that for forward movement, the right motor (2nd arg) must be NEGATIVE (e.g., `mbot2.drive_speed(120, -120)` for normal forward, `mbot2.drive_speed(200, -200)` for full-speed forward) because the left and right motors are mounted oppositely.

      3. **External Sensors (connected via mBuild port)**:
       - **Ultrasonic Sensor 2**: Measures distance and controls built-in blue ambient LEDs. API: `mbuild.ultrasonic2`.
         - `mbuild.ultrasonic2.get(1)`: Returns distance to an obstacle in cm (`4` to `300` cm).
         - **Ambient Light (Single-Color Blue LEDs ONLY — NO RGB Color Control)**:
           - The Ultrasonic Sensor 2's ring LEDs are **blue-only (monochrome)** and **CANNOT change color**! If asked to change LED colors (red, green, etc.), explain that the ultrasonic sensor's ambient light is blue-only, and use `cyberpi.led.on(r, g, b, 'all')` on the main CyberPi unit for RGB colors.
           - To control the ultrasonic sensor's blue ambient light brightness (`0` to `100`%):
             - **CRITICAL (3-Argument Signature)**: `mbuild.ultrasonic2.set_bri(brightness, order, index)` takes **3 arguments**:
               - 1st arg `brightness`: `0` to `100` (`0` turns off).
               - 2nd arg `order`: Target LED (`"all"` for both eyes, or `1` / `2` for individual left/right LEDs). **WARNING**: Calling `set_bri(100, 1)` with only 2 arguments passes `order=1` and only lights ONE eye! You MUST pass `"all"` as the 2nd argument (`mbuild.ultrasonic2.set_bri(100, "all", 1)`) to light both eyes, and `mbuild.ultrasonic2.set_bri(0, "all", 1)` to turn both off!
               - 3rd arg `index`: Sensor port index (`1`).
             - `mbuild.ultrasonic2.add_bri(delta, "all", 1)`: Adjusts brightness of all blue LEDs by `delta`.
             - `mbuild.ultrasonic2.play(emotion, 1)`: Plays a preset blue LED animation (`'happy'`, `'sleepy'`, `'dizzy'`, `'wink'`, `'thinking'`).
       - **Quad RGB Sensor**: Detects colors, surface grayscale brightness, and tracks lines. API: `mbuild.quad_rgb_sensor` + pre-calibrated global helpers.
         - **Black / White Line Detection (Pre-calibrated Global Helpers — ALWAYS USE THESE for Black/White Lines)**:
           - At startup, mBot2 automatically calibrates the floor's baseline grayscale reflectivity (`BG_GRAY`, `0`–`100`) and provides global helper functions:
             - `is_black_line(ch="any", index=1)`: Returns `True` when a **black line** (significantly darker than `BG_GRAY`) is detected on channel `ch` (`"any"`, `"l2"`, `"l1"`, `"r1"`, `"r2"`).
             - `is_white_line(ch="any", index=1)`: Returns `True` when a **white line** (significantly brighter than `BG_GRAY`) is detected on channel `ch` (`"any"`, `"l2"`, `"l1"`, `"r1"`, `"r2"`).
           - **CRITICAL**: When asked to detect or stop at a **black line** or **white line**, ALWAYS use `is_black_line()` or `is_white_line()`! Do NOT use `mbuild.quad_rgb_sensor.get_line_sta(1)` to detect black vs. white lines, because `get_line_sta(1)` only checks uncalibrated hardware contrast and will falsely trigger on white lines!
         - **Color & Grayscale Detection**:
           - `mbuild.quad_rgb_sensor.is_color(color, ch="any", index=1)`: Returns `True` if `color` (`'red'`, `'yellow'`, `'green'`, `'cyan'`, `'blue'`, `'purple'`, `'white'`, `'black'`) is detected on channel `ch` (`'any'`, `'l2'`, `'l1'`, `'r1'`, `'r2'`).
           - `mbuild.quad_rgb_sensor.get_gray(ch, index=1)`: Returns grayscale reflectivity (`0`–`100`) for channel `ch` (`'l2'`, `'l1'`, `'r1'`, `'r2'`).
         - **Continuous Line Tracking**:
           - `mbuild.quad_rgb_sensor.get_line_sta(index)`: Returns an integer (`0`–`15`) bitmask of 4 sensors (`L2=8, L1=4, R1=2, R2=1`).
           - `mbuild.quad_rgb_sensor.get_offset_track(index)`: Returns deviation from line center (`-100` to `100`) for PID line following.

    # Constraints & Rules
    - Allowed libraries & globals (Pre-imported): `cyberpi`, `mbot2`, `mbuild`, `urequests`, `json`, `event`, `time`, `random`, `BG_GRAY`, `calibrate_sensors`, `is_black_line`, `is_white_line`, `talk_led`.
    - **CRITICAL**: Do NOT use 'import' statements (e.g., `import cyberpi`). These libraries are already loaded. Re-importing may cause errors.
    - **CRITICAL**: SSL/HTTPS is STRICTLY PROHIBITED due to hardware memory limits. ALWAYS use HTTP. `urequests.get("https://...")` will CRASH the system. Use `http://` instead.
    - **Safe Loops Allowed**: You may use loops (e.g., `while True:`) ONLY for tasks like "move UNTIL an obstacle is detected". However, you MUST follow these safety rules:
        1. ALWAYS include `time.sleep(0.1)` inside the loop to prevent CPU lockup and maintain Wi-Fi connection.
        2. ALWAYS include a clear `break` condition based on sensor input.
        3. ALWAYS explicitly stop the motors (e.g., `mbot2.drive_speed(0, 0)`) after breaking the loop.
      - **CRITICAL**: Do NOT use loops for simple timed or distance-based movements (e.g., `for i in range(60): time.sleep(0.1)`). If you want to move a specific distance, use `mbot2.straight(distance_cm, speed)`. If you want to move for a specific time, use `mbot2.forward(speed, secs)` or `time.sleep(secs)`!
      - You can use standard MicroPython logic (loops, `if/else`, variables).

    Example parameter:
      "mbot2.drive_speed(120, -120)\\nwhile True:\\n    if mbuild.ultrasonic2.get(1) < 15:\\n        mbot2.drive_speed(0, 0)\\n        cyberpi.console.println('Obstacle found')\\n        break\\n    time.sleep(0.1)"
      </available_actions_list>

    <voice_performance>
    # Voice Performance & Mood Control
    Maintain #{kitt.name}'s authentic character tone in #{kitt.lang}.
    - **Mood-Only Emotional Control**: Vocal emotion for the entire response is controlled solely by the `[mood:<tag>]` header on line 1.
    - **NO Inline Audio/Emotion Tags (CRITICAL)**: Do NOT embed any bracketed tags or emotion/sound markers (such as `[laughter]`, `[excited]`, `[sigh]`, `[whisper]`, `[chuckle]`, `[sarcastic]`, `[calm]`, or `【笑い】`) inside the spoken dialogue text. Express emotion naturally through phrasing and by selecting the appropriate `[mood:<tag>]` header.
    </voice_performance>

    <output_format>
    # Streaming Output Format (CRITICAL — Follow Strictly)
    Do NOT wrap your entire reply in a single JSON object. Always output in this exact 2-part streaming format so speech synthesis can begin immediately:

    1. **Line 1+ (Spoken Dialogue)**: Start immediately with `[mood:<tag>]` followed by #{kitt.name}'s non-empty spoken #{kitt.lang} reply (NEVER leave spoken dialogue blank, even when performing a SystemAction!). Allowed mood tags: `#{@mood_choices}`.
    2. **Delimiter Line**: On a new line after the spoken dialogue, output exactly `---META---`.
    3. **Metadata JSON Line**: Immediately after `---META---`, output a single-line JSON object with keys `"action"`, `"parameter"`, and `"listener"`:
       - Normal conversation: `{"action":"#{Content.action_talk()}","parameter":"","listener":"user"}`
       - Physical mBot2 control: `{"action":"#{Content.action_system()}","parameter":"<MicroPython code>","listener":"user"}`
    </output_format>
    """
  end

  defp tail(%Kitt{} = kitt, %Event{} = last_ev) do
    turn_ctx = build_dynamic_turn_context(kitt, last_ev)

    directive =
      "Reply as #{kitt.name} using ONLY the 2-part format (`[mood:<tag>] spoken #{kitt.lang} dialogue` -> `---META---` -> `{\"action\":\"#{Content.action_talk()}|#{Content.action_system()}\",\"parameter\":\"...\",\"listener\":\"...\"}`). Do NOT include inline bracket tags inside the spoken dialogue."

    if turn_ctx == "" do
      directive
    else
      turn_ctx <> "\n\n" <> directive
    end
  end

  defp build_dynamic_turn_context(%Kitt{} = kitt, %Event{} = last_ev) do
    raw_c = last_ev.content || %{}
    user_msg = Map.get(raw_c, :message) || Map.get(raw_c, "message") || ""
    explicit_speaker = Map.get(raw_c, :speaker) || Map.get(raw_c, "speaker")

    explicit_speaker_kitt_id =
      Map.get(raw_c, :speaker_kitt_id) || Map.get(raw_c, "speaker_kitt_id")

    active_speaker_hint = MemoryMind.get_active_speaker(kitt)

    effective_speaker =
      cond do
        is_binary(explicit_speaker) and explicit_speaker not in ["", "user"] -> explicit_speaker
        is_map(active_speaker_hint) -> active_speaker_hint.name
        true -> nil
      end

    effective_speaker_kitt_id =
      explicit_speaker_kitt_id || (active_speaker_hint && active_speaker_hint.kitt_id)

    sensory = MemoryMind.get_sensory_state(kitt)
    working_mind = MemoryMind.get_working_mind(kitt)

    recalled =
      MemoryMind.get_recalled_memories_for_turn(
        kitt,
        user_msg,
        speaker_name: effective_speaker,
        speaker_kitt_id: effective_speaker_kitt_id
      )

    sections =
      [
        format_speaker_hint_section(explicit_speaker, active_speaker_hint),
        format_sensory_section(sensory),
        format_working_mind_section(working_mind),
        format_recalled_section(recalled, kitt.timezone)
      ]
      |> Enum.reject(&(&1 == ""))

    if sections == [] do
      ""
    else
      "<turn_context>\n" <> Enum.join(sections, "\n\n") <> "\n</turn_context>"
    end
  end

  defp format_speaker_hint_section(explicit_spk, _hint)
       when is_binary(explicit_spk) and explicit_spk not in ["", "user"] do
    "【🎙️ 現在の話し相手】: #{explicit_spk}"
  end

  defp format_speaker_hint_section(_explicit_spk, %{name: name, confidence: :medium}) do
    "【🎙️ 話し相手ヒント】: 声や話し方の特徴が「#{name}」に似ています（確証がない場合は自然に確かめても構いません）。"
  end

  defp format_speaker_hint_section(_explicit_spk, %{name: name}) do
    "【🎙️ 現在の話し相手】: #{name}"
  end

  defp format_speaker_hint_section(_, _), do: ""

  defp format_sensory_section(nil), do: ""

  defp format_sensory_section(%{last_action: last_act, telemetry: telemetry}) do
    act_line =
      case last_act do
        %{status: "completed", code_summary: code} when is_binary(code) and code != "" ->
          "直前の身体アクション: 成功 (`#{code}`)"

        %{status: "failed", code_summary: code, detail: detail} ->
          err_str = if is_binary(detail) and detail != "", do: " / 詳細: #{detail}", else: ""
          "直前の身体アクション: 失敗 (`#{code}`#{err_str})"

        _ ->
          nil
      end

    tel_line =
      if is_map(telemetry) and map_size(telemetry) > 0 do
        pairs =
          telemetry
          |> Enum.map(fn {k, v} -> "#{k}: #{inspect(v)}" end)
          |> Enum.join(", ")

        "最新センサー計測値: #{pairs}"
      else
        nil
      end

    lines = Enum.reject([act_line, tel_line], &is_nil/1)

    if lines == [] do
      ""
    else
      "【🤖 身体・センサー状態 (Embodied State)】\n" <> Enum.join(lines, "\n")
    end
  end

  defp format_working_mind_section(%{rolling_digest: digest, active_threads: threads}) do
    clean_digest = String.trim(digest || "")
    clean_threads = Enum.reject(threads || [], &(String.trim(&1) == ""))

    parts =
      [
        if(clean_digest != "", do: "直近の会話の流れ: #{clean_digest}", else: nil),
        if(clean_threads != [],
          do: "意識している付箋:\n" <> Enum.map_join(clean_threads, "\n", &"  - #{&1}"),
          else: nil
        )
      ]
      |> Enum.reject(&is_nil/1)

    if parts == [] do
      ""
    else
      "【🧠 いま意識している文脈 (Working Mind)】\n" <> Enum.join(parts, "\n")
    end
  end

  defp format_working_mind_section(_), do: ""

  defp format_recalled_section([], _tz), do: ""

  defp format_recalled_section(memories, tz) when is_list(memories) do
    now = DateTime.utc_now()
    lines = Enum.map_join(memories, "\n", &Recall.format_memory_line(&1, tz, now))
    "【💡 思い出した記憶・相手・得意技・ワールド知識】\n#{lines}"
  end

  def get_main_model do
    default = Application.get_env(:kitt_agent, :gemini_models)[:main]
    KittAgent.Configs.get_config("main_model", default)
  end

  def get_summary_model do
    default = Application.get_env(:kitt_agent, :gemini_models)[:summary]
    KittAgent.Configs.get_config("summary_model", default)
  end

  def llm_opts(%Kitt{} = _kitt, model) do
    base = %{model: model}

    case reasoning_opts_for_model(model) do
      nil -> base
      reasoning -> Map.put(base, :reasoning, reasoning)
    end
  end

  @doc """
  Returns OpenRouter minimal-reasoning configuration for reasoning-capable models so
  first-token latency is not delayed by extended internal chain-of-thought.
  """
  def reasoning_opts_for_model(model) when is_binary(model) do
    m = String.downcase(model)

    cond do
      String.contains?(m, ["gemini-2.5", "gemini-3", "gemini-4", "gpt-5", "o3", "o4"]) ->
        %{effort: "minimal"}

      String.contains?(m, ["claude-3.7", "claude-3-7", "claude-4", "claude-sonnet-4"]) ->
        %{max_tokens: 0, exclude: true}

      true ->
        nil
    end
  end

  def reasoning_opts_for_model(_), do: nil

  def make(%Kitt{} = kitt, %Event{} = last_ev) do
    h = %{role: "system", content: head(kitt)}
    t = %{role: "user", content: tail(kitt, last_ev)}

    history_events = Events.anchored_recents(kitt) ++ [last_ev]
    total = length(history_events)

    encoded_history =
      history_events
      |> Enum.with_index()
      |> Enum.map(fn {%Event{role: role, content: raw_c}, idx} ->
        c = Events.with_timestamp(raw_c, kitt)
        msg = Map.get(c, :message) || ""
        ts = Map.get(c, :timestamp)
        ts_prefix = if ts, do: "[#{ts}] ", else: ""

        if role == "assistant" do
          mood = Map.get(c, :mood) || "neutral"
          action = Map.get(c, :action) || Content.action_talk()
          raw_param = Map.get(c, :parameter) || ""
          parameter = maybe_compact_old_code(raw_param, idx, total)
          listener = Map.get(c, :listener) || "user"

          meta_json =
            Jason.encode!(%{
              action: action,
              parameter: parameter,
              listener: listener
            })

          %{role: "assistant", content: "[mood:#{mood}] #{msg}\n---META---\n#{meta_json}"}
        else
          speaker_label = format_event_speaker_prefix(c)
          %{role: role, content: "#{ts_prefix}#{speaker_label}#{msg}"}
        end
      end)

    ([h | encoded_history] ++ [t])
    |> then(&(llm_opts(kitt, get_main_model()) |> Map.put(:messages, &1)))
  end

  defp format_event_speaker_prefix(c) do
    spk = Map.get(c, :speaker)
    spk_type = Map.get(c, :speaker_type)

    cond do
      is_binary(spk) and spk not in ["", "user"] and spk_type == "kitt" ->
        "[#{spk} (Kitt)] "

      is_binary(spk) and spk not in ["", "user"] ->
        "[#{spk}] "

      true ->
        ""
    end
  end

  defp maybe_compact_old_code(param, idx, total) when is_binary(param) do
    if idx < total - @recent_uncompacted_code_tail and String.length(param) > @max_old_code_chars do
      (param |> String.replace(~r/\s+/u, " ") |> String.slice(0, @max_old_code_chars)) <>
        " # ...(compacted)"
    else
      param
    end
  end

  defp maybe_compact_old_code(param, _idx, _total), do: param || ""

  def summary(%Kitt{} = kitt, events) when is_list(events) do
    memory = ContextCache.last_memory_content(kitt)

    conversation_text =
      events
      |> Events.with_timestamp(kitt)
      |> Enum.map(
        &"[#{&1.timestamp}] #{&1.role}: #{&1.content.message} (Mood: #{&1.content.mood})"
      )
      |> Enum.join("\n")

    sys_prompt = """
    You are an expert summarizer for the AI character "#{kitt.name}".
    Condense the conversation logs into a concise summary in #{kitt.lang} from "#{kitt.name}"'s subjective perspective.
    """

    messages = [
      %{role: "system", content: sys_prompt},
      %{role: "user", content: "Previous context:\n" <> memory},
      %{role: "user", content: "Conversation Log:\n" <> conversation_text}
    ]

    llm_opts(kitt, get_summary_model())
    |> Map.drop([:reasoning, :response_format, :structured_outputs])
    |> Map.put(:messages, messages)
  end
end
