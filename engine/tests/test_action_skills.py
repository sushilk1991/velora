"""Action Mode skills: fixed plans for commands whose steps are known."""

# ruff: noqa: F811

from __future__ import annotations

import json

import pytest
from test_actions import FakePlanner
from test_actions import send_start
from test_server import connect, engine  # noqa: F401 — fixture reuse

from velora_engine import action_skills, actions


def session_for(transcript: str, *apps: str) -> actions.ActionSession:
    return actions.ActionSession(transcript, actions.ActionContext.from_dict({
        "frontmost_app": "Sublime Text",
        "running_apps": [*apps, "Sublime Text"],
    }))

LOFI = "Can you open YouTube and play Bollywood Lo-Fi music for me?"
LOFI_URL = ("https://www.youtube.com/results"
            "?search_query=Bollywood+Lo-Fi+music")


# ---- which commands are "play X on YouTube" -------------------------------

@pytest.mark.parametrize(("transcript", "query"), [
    (LOFI, "Bollywood Lo-Fi music"),
    ("Can you play some Bollywood music on YouTube music for me?", "some Bollywood music"),
    ("open YouTube Music and play lofi", "lofi"),
    ("YouTube Music, play Arijit Singh", "Arijit Singh"),
    ("play Despacito on YouTube Music", "Despacito"),
    ("Play Arijit Singh songs on YouTube", "Arijit Singh songs"),
    ("play lofi beats on youtube please", "lofi beats"),
    ("YouTube, play Despacito", "Despacito"),
    ("Open YouTube and play some jazz", "some jazz"),
    ("please play Kishore Kumar hits on YouTube.", "Kishore Kumar hits"),
    ("Go to YouTube and play Coke Studio", "Coke Studio"),
    # "then" between the two halves: the 2026-09-28 17:13 live failure.
    ("Can you open YouTube and then play any pop song latest 2026 pop songs?",
     "any pop song latest 2026 pop songs"),
    ("Open YouTube, then play Despacito", "Despacito"),
    ("open YouTube then play lofi", "lofi"),
    # A hyphen inside a word is not a clause break.
    ("play Lo-Fi beats on YouTube", "Lo-Fi beats"),
])
def test_a_youtube_play_command_yields_its_query(transcript, query):
    assert action_skills.youtube_play_query(transcript) == query


@pytest.mark.parametrize("transcript", [
    "Open YouTube",
    # A search is one open_url and done: the controller's rule 1.
    "search YouTube for cat videos",
    # Compound commands deliver something: the controller's.
    "play Despacito on YouTube and send it to Priya",
    "open YouTube and play Despacito and share it with Rahul",
    "play lofi on YouTube Music and send it to Priya",
    # Another app.
    "play Despacito",
    "pause YouTube",
    # Deictic: the user means what is already on screen.
    "play this video on YouTube",
    "play it on YouTube",
    "open YouTube and play the first video",
    "open YouTube and then play it",
    # A comma-joined second task is still a compound command (review, 0.28).
    "YouTube, play lofi, text it to Priya",
    "Open YouTube and play lofi, WhatsApp it to Priya",
    "play lofi on YouTube; delete my watch history",
    "YouTube, play lofi, subscribe to the channel",
    "play lofi then subscribe on YouTube",
    # So is one after a sentence break or a spaced dash (review, 0.28).
    "Open YouTube and play lofi. Text it to Priya.",
    "YouTube, play lofi. Delete my watch history.",
    "YouTube, play lofi? Text it to Priya",
    "YouTube, play lofi - text it to Priya",
    "YouTube, play lofi — text it to Priya",
])
def test_anything_else_is_left_to_the_planner(transcript):
    assert action_skills.youtube_play_query(transcript) is None


# ---- the skill's turn ------------------------------------------------------

@pytest.mark.parametrize("transcript,expected_url", [
    (LOFI, LOFI_URL),
    ("Can you play some Bollywood music on YouTube music for me?",
     "https://www.youtube.com/results?search_query=some+Bollywood+music"),
])
def test_the_skill_opens_the_results_and_plays_the_first_video(transcript, expected_url):
    session = session_for(transcript, "Google Chrome")

    reply = action_skills.reply_for(session)
    accepted = session.accept_reply(json.dumps(reply))

    assert accepted == {"steps": [
        {"do": "open_url", "url": expected_url},
        {"do": "play_first_video"},
    ], "done": True}
    assert session.sends is False


def test_the_skill_takes_only_the_first_turn():
    session = session_for(LOFI, "Google Chrome")
    session.accept_reply(json.dumps(action_skills.reply_for(session)))

    assert action_skills.reply_for(session) is None




# ---- the validator: play_first_video only right after its results page ----

def plan(*steps: dict) -> dict:
    return {"goal": "play", "sends": False, "steps": list(steps)}


def lofi_state() -> actions.SessionState:
    return actions.SessionState(spoken_command=LOFI)


def test_play_first_video_after_its_results_page_validates():
    validated = actions.validate_plan(plan(
        {"do": "open_url", "url": LOFI_URL},
        {"do": "play_first_video"},
    ), lofi_state())

    assert validated["steps"][-1] == {"do": "play_first_video"}


@pytest.mark.parametrize(("steps", "error"), [
    ([{"do": "play_first_video"}], "YouTube results"),
    ([{"do": "open_url", "url": "https://www.google.com/search?q=lofi"},
      {"do": "play_first_video"}], "YouTube results"),
    ([{"do": "open_url", "url": LOFI_URL},
      {"do": "play_first_video"},
      {"do": "pause", "ms": 100}], "last step"),
    ([{"do": "open_url", "url": LOFI_URL},
      {"do": "play_first_video", "index": 3}], "unsupported mechanics"),
])
def test_play_first_video_anywhere_else_is_refused(steps, error):
    with pytest.raises(actions.PlanError, match=error):
        actions.validate_plan(plan(*steps), lofi_state())


def test_play_first_video_needs_a_spoken_youtube_play_command():
    with pytest.raises(actions.PlanError, match="spoken command"):
        actions.validate_plan(plan(
            {"do": "open_url", "url": LOFI_URL},
            {"do": "play_first_video"},
        ), actions.SessionState(spoken_command="search YouTube for lofi"))


# ---- server: the skill needs no model --------------------------------------

async def test_a_youtube_play_command_needs_no_model(engine):
    eng, sock = engine
    eng.cleanup = FakePlanner()
    # Skills are rules, not calibrated probabilities: any tier gets them.
    eng.cleanup.model_id = "mlx-community/Qwen3.5-2B-MLX-4bit"
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(client, transcript=LOFI,
                     context={"frontmost_app": "Orca",
                              "running_apps": ["Google Chrome", "Orca"]})

    event = await client.recv_event("action_turn")

    assert event["steps"] == [
        {"do": "open_url", "url": LOFI_URL},
        {"do": "play_first_video"},
    ]
    assert event["done"] is True
    assert event["sends"] is False
    assert eng.cleanup.calls == []




# ---- which commands open one web page --------------------------------------
# The 2026-10-28 live audit: with Chrome in front, the planner typed the site
# or query into the address bar. The foreground host has no window identity,
# so the validator refused every attempt until the turn budget ran out.

GOOGLE = "https://www.google.com/search"


@pytest.mark.parametrize(("transcript", "url"), [
    ("Open github.com in Chrome", "https://github.com"),
    ("open github.com", "https://github.com"),
    ("Go to news.ycombinator.com", "https://news.ycombinator.com"),
    ("Please open bbc.co.uk in Safari.", "https://bbc.co.uk"),
    ("Visit GitHub.com/sushilk1991/velora", "https://github.com/sushilk1991/velora"),
    ("Open YouTube", "https://www.youtube.com"),
    ("open youtube in google chrome", "https://www.youtube.com"),
    ("Search Google for on-device speech recognition",
     f"{GOOGLE}?q=on-device+speech+recognition"),
    ("Can you search Google for weather in Pune?", f"{GOOGLE}?q=weather+in+Pune"),
    ("search for biryani recipes on Google", f"{GOOGLE}?q=biryani+recipes"),
    ("Look up Velora dictation on Google please", f"{GOOGLE}?q=Velora+dictation"),
])
def test_a_web_page_command_yields_its_url(transcript, url):
    assert action_skills.web_page_url(transcript) == url


@pytest.mark.parametrize("transcript", [
    # A bare name may be an app ("Open GitHub" is GitHub Desktop).
    "Open GitHub",
    "Open Google",
    # A file name is not a site.
    "open readme.md",
    "Open notes.txt in TextEdit",
    # Compound commands are the controller's.
    "Open github.com and star the repo",
    "open github.com, then message Priya",
    "Search Google for flights and book the cheapest",
    # A reference to the screen is not a query.
    "Search Google for it",
    "search for this on Google",
    # Other sites' searches, and anything after the browser.
    "Search Slack for the invoice",
    "open github.com in a new tab",
    "Open YouTube and play lofi",
])
def test_anything_else_is_not_a_web_page(transcript):
    assert action_skills.web_page_url(transcript) is None


def test_the_skill_opens_the_page_in_one_turn():
    session = session_for("Open github.com in Chrome", "Google Chrome")

    reply = action_skills.reply_for(session)
    accepted = session.accept_reply(json.dumps(reply))

    assert accepted == {"steps": [
        {"do": "open_url", "url": "https://github.com"},
    ], "done": True}
    assert session.sends is False


def test_a_google_search_passes_the_url_data_fence():
    session = session_for(
        "Search Google for on-device speech recognition", "Google Chrome")

    accepted = session.accept_reply(json.dumps(action_skills.reply_for(session)))

    assert accepted["steps"] == [{
        "do": "open_url",
        "url": f"{GOOGLE}?q=on-device+speech+recognition",
    }]


async def test_a_web_page_command_needs_no_model(engine):
    eng, sock = engine
    eng.cleanup = FakePlanner()
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(client, transcript="Open YouTube",
                     context={"frontmost_app": "Google Chrome",
                              "running_apps": ["Google Chrome", "Orca"]})

    event = await client.recv_event("action_turn")

    assert event["steps"] == [{"do": "open_url", "url": "https://www.youtube.com"}]
    assert event["done"] is True
    assert eng.cleanup.calls == []


@pytest.mark.parametrize(("transcript", "expected_step"), [
    ("set volume to 40 percent", {"do": "system_control", "action": "volume_set", "value": "40"}),
    ("mute volume", {"do": "system_control", "action": "volume_mute"}),
    ("unmute", {"do": "system_control", "action": "volume_unmute"}),
    ("volume up", {"do": "system_control", "action": "volume_up"}),
    ("turn volume down", {"do": "system_control", "action": "volume_down"}),
    ("increase brightness", {"do": "system_control", "action": "brightness_up"}),
    ("brightness down", {"do": "system_control", "action": "brightness_down"}),
    ("turn on dark mode", {"do": "system_control", "action": "dark_mode_on"}),
    ("switch to light mode", {"do": "system_control", "action": "dark_mode_off"}),
    ("toggle dark mode", {"do": "system_control", "action": "dark_mode_toggle"}),
    ("keep screen awake", {"do": "system_control", "action": "stay_awake_on"}),
    ("allow screen to sleep", {"do": "system_control", "action": "stay_awake_off"}),
    ("lock my mac", {"do": "system_control", "action": "lock_screen"}),
    ("next track", {"do": "system_control", "action": "media_next"}),
    ("previous song", {"do": "system_control", "action": "media_previous"}),
    ("play jazz on Spotify", {"do": "open_url", "url": "spotify:search:jazz"}),
    ("tile window left", {"do": "window_control", "action": "tile_left"}),
    ("snap window right", {"do": "window_control", "action": "tile_right"}),
    ("maximize window", {"do": "window_control", "action": "tile_maximize"}),
    ("center window", {"do": "window_control", "action": "tile_center"}),
    ("minimize window", {"do": "window_control", "action": "minimize"}),
    ("what's my battery", {"do": "answer", "info": "battery"}),
    ("what time is it", {"do": "answer", "info": "time"}),
    ("how much disk space is free", {"do": "answer", "info": "disk"}),
    ("how much ram is free", {"do": "answer", "info": "memory"}),
    ("what's playing", {"do": "answer", "info": "now_playing"}),
    ("what's in my clipboard", {"do": "answer", "info": "clipboard"}),
    ("open a new tab", {"do": "browser_control", "action": "new_tab"}),
    ("close this tab", {"do": "browser_control", "action": "close_tab"}),
    ("next tab", {"do": "browser_control", "action": "next_tab"}),
    ("previous tab", {"do": "browser_control", "action": "previous_tab"}),
    ("reload page", {"do": "browser_control", "action": "reload"}),
    ("list open tabs", {"do": "browser_control", "action": "list_tabs"}),
    ("switch to github tab", {"do": "browser_control", "action": "switch_tab", "target": "github"}),
    ("list open windows", {"do": "window_control", "action": "list"}),
    ("read this page", {"do": "browser_control", "action": "read_page"}),
    ("show recent downloads", {"do": "browser_control", "action": "recent_downloads"}),
    ("search bookmarks for velora", {"do": "browser_control", "action": "bookmarks", "target": "velora"}),
    ("find file invoice pdf", {"do": "find_files", "query": "invoice pdf"}),
    ("what's my cpu usage", {"do": "answer", "info": "cpu"}),
    ("what's my ip address", {"do": "answer", "info": "network"}),
    ("what's my default browser", {"do": "answer", "info": "profile"}),
])
def test_direct_native_skills_validate_without_llm(transcript, expected_step):
    session = session_for(transcript, "Finder")
    reply = action_skills.reply_for(session)
    assert reply is not None, transcript
    accepted = session.accept_reply(json.dumps(reply))
    assert accepted == {"steps": [expected_step], "done": True}
    assert session.sends is False


def test_new_native_verbs_validate_cleanly():
    for step in (
        {"do": "system_control", "action": "notify", "value": "Build done"},
        {"do": "window_control", "action": "focus", "target": "Safari"},
        {"do": "window_control", "action": "list"},
        {"do": "scroll", "direction": "down", "amount": 8},
        {"do": "clipboard", "action": "write", "text": "hello\nworld"},
        {"do": "clipboard", "action": "read"},
        {"do": "answer", "text": "All tests passed"},
        {"do": "browser_control", "action": "switch_tab", "target": "GitHub", "browser": "Arc"},
        {"do": "browser_control", "action": "read_page"},
        {"do": "find_files", "query": "Makefile", "directory": "~/Code/Velora"},
    ):
        session = session_for("do task", "Finder")
        accepted = session.accept_reply(json.dumps({
            "goal": "do task", "sends": False, "steps": [step], "done": True,
        }))
        assert accepted["steps"] == [step]
        assert accepted["done"] is True


def test_browser_control_switch_tab_requires_target():
    with pytest.raises(actions.PlanError, match="target"):
        actions.validate_plan(plan({"do": "browser_control", "action": "switch_tab"}))


def test_action_context_includes_default_browser_profile_and_recent_history():
    ctx = actions.ActionContext.from_dict({
        "frontmost_app": "Notes",
        "running_apps": ["Notes", "Arc"],
        "default_browser": "Arc",
        "system_profile": "browser=Arc; terminal=Ghostty; coding_agents=claude,pi",
        "shell_access_enabled": True,
        "brain_backend": "pi",
        "recent_history": ["mute volume -> Mute volume", "open github.com -> Open github.com"],
    })
    assert ctx.default_browser == "Arc"
    assert ctx.shell_access_enabled is True
    assert ctx.brain_backend == "pi"
    assert ctx.recent_history == ["mute volume -> Mute volume", "open github.com -> Open github.com"]
    prompt = actions.build_action_prompt(ctx)
    assert "Default browser: Arc" in prompt
    assert "System profile: browser=Arc; terminal=Ghostty; coding_agents=claude,pi" in prompt
    assert "Shell access: enabled" in prompt
    assert "Recent actions: mute volume -> Mute volume | open github.com -> Open github.com" in prompt

@pytest.mark.parametrize("key", ["running_apps", "known_apps"])
def test_exact_app_open_uses_observed_app_name(key):
    session = actions.ActionSession("open Calculator", actions.ActionContext.from_dict({key: ["Calculator"]}))
    accepted = session.accept_reply(json.dumps(action_skills.reply_for(session)))
    assert accepted == {"steps": [{"do": "open_app", "app": "Calculator"}], "done": True}
    assert session.sends is False


@pytest.mark.parametrize("raw", ["open Unknown", "open Calculator and send hello", "open Calculator for my meeting"])
def test_non_exact_app_open_defers_to_controller(raw):
    assert action_skills.reply_for(session_for(raw, "Calculator")) is None


@pytest.mark.parametrize("absent", [False, True])
async def test_exact_app_open_needs_no_model(engine, absent):
    eng, sock = engine
    planner = FakePlanner()
    eng.cleanup = None if absent else planner
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(client, transcript="open Calculator", context={"known_apps": ["Calculator"]})
    event = await client.recv_event("action_turn")
    assert event["steps"] == [{"do": "open_app", "app": "Calculator"}]
    assert event["done"] and not event["sends"] and not planner.calls
    client.close()
