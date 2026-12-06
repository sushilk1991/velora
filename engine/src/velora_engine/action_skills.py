"""Action Mode skills: fixed plans for commands whose steps are known.

The controller plans every command from the screen, one model turn at a time.
"Play X on YouTube" defeated it: the results page's first video sits ~940
nodes deep in Chrome's AX tree, past the 500-node snapshot, so the model
could never see or press it (and typed into the page instead, which the
foreground host cannot do). Owner decision, 2026-09-28: skills for the
everyday commands, the agent loop for the rest, and "play X on YouTube" ends
with the first result playing.

A skill is a rule, not a model call. It turns the command into the reply the
controller would have written; that reply takes the controller's own path
(`ActionSession.accept_reply` → `validate_plan`, then the app's independent
re-validation). Swift runs the steps and proves the result::

    "open YouTube and play lofi"
        │ youtube_play_query → "lofi"
        ▼
    open_url https://www.youtube.com/results?search_query=lofi
    play_first_video          ← Swift presses the first /watch link,
                                 then proves the watch page loaded

"Open github.com" and "search Google for X" defeated it too: with a browser
in front it typed into the address bar, which the foreground host cannot do,
until the turn budget ran out (live audit, 2026-10-28). One open_url is the
whole command::

    "open github.com in Chrome"          → open_url https://github.com
    "search Google for speech models"    → open_url https://www.google.com/search?q=speech+models
"""

from __future__ import annotations

import re
from typing import TYPE_CHECKING
from urllib.parse import parse_qs, urlencode, urlsplit

if TYPE_CHECKING:
    from .actions import ActionSession

PLAY_FIRST_VIDEO = "play_first_video"
YOUTUBE_RESULTS_URL = "https://www.youtube.com/results"
_YOUTUBE_HOSTS = frozenset(("youtube.com", "www.youtube.com", "m.youtube.com"))
_YOUTUBE_RESULTS_PATH = "/results"
_YOUTUBE_QUERY_KEY = "search_query"

# A spoken search is a few words; a paragraph is not a video title.
MAX_QUERY_WORDS = 12
MAX_QUERY_CHARS = 100

# The whole command must be one of three shapes, politeness aside:
#   "open YouTube and play X"   "play X on YouTube"   "YouTube, play X"
# "and", "then", or "and then" may join the first shape's halves.
# Anything after the query other than "for me" / "please" leaves the shape,
# so "play X on YouTube and send it to Priya" is the controller's.
_YOUTUBE_PLAY = re.compile(
    r"""^(?:(?:hey|ok|okay)\s+)?
        (?:(?:can|could|would|will)\s+you\s+)?
        (?:please\s+)?
        (?:
            (?:open|launch|start|go\s+to)\s+youtube(?:\s+music)?\s*,?\s+
                (?:and\s+)?(?:then\s+)?play\s+(?P<after_open>.+?)
          | play\s+(?P<before_site>.+?)\s+(?:on|in|from)\s+youtube(?:\s+music)?
          | youtube(?:\s+music)?\s*,?\s+play\s+(?P<after_site>.+?)
        )
        (?:\s+for\s+me)?(?:\s+please)?$""",
    re.IGNORECASE | re.VERBOSE)
_WORD_RE = re.compile(r"[^\W_]+")

# A clause break left inside the query joins a second task: a comma or
# semicolon, a sentence end followed by more words, or a spaced dash.
#   "YouTube, play lofi, text it to Priya"   "… play lofi. Text it to Priya"
# A hyphen inside a word ("Lo-Fi") is not a break. The controller's.
_CLAUSE_BREAK = re.compile(r"[,;]|[.?!]\s+\S|\s[-\u2013\u2014]+\s")
# A conjunction or a delivery verb inside the query means a compound command
# ("open YouTube and play X and share it with Rahul"): the controller's.
_COMPOUND_WORDS = frozenset((
    "also", "and", "email", "forward", "message", "post", "reply", "send",
    "share", "then",
))
# "play this video on YouTube" means the video already on screen, not a
# search for the words "this video".
_REFERENCE_WORDS = frozenset((
    "current", "first", "it", "last", "my", "next", "previous", "same",
    "that", "the", "these", "this", "those",
))
_GENERIC_WORDS = frozenset((
    "clip", "music", "one", "song", "songs", "track", "video", "videos",
))


def youtube_play_query(transcript: str) -> str | None:
    """The search words of a "play X on YouTube" command, as spoken, or None.

    >>> youtube_play_query("Can you open YouTube and play lofi for me?")
    'lofi'
    >>> youtube_play_query("play it on YouTube") is None
    True
    """
    text = " ".join(transcript.split()).rstrip(".!?")
    match = _YOUTUBE_PLAY.match(text)
    if match is None:
        return None

    raw = next(group for group in match.groups() if group)
    query = raw.strip(" ,;:\"'")
    words = [word.casefold() for word in _WORD_RE.findall(query)]
    if not words or len(words) > MAX_QUERY_WORDS or len(query) > MAX_QUERY_CHARS:
        return None
    if _COMPOUND_WORDS.intersection(words) or _CLAUSE_BREAK.search(query):
        return None
    if (all(word in _REFERENCE_WORDS | _GENERIC_WORDS for word in words)
            and _REFERENCE_WORDS.intersection(words)):
        return None
    return query


def youtube_results_url(query: str) -> str:
    """https://www.youtube.com/results?search_query=Bollywood+Lo-Fi+music"""
    return f"{YOUTUBE_RESULTS_URL}?{urlencode({_YOUTUBE_QUERY_KEY: query})}"


def is_youtube_results_url(url: str) -> bool:
    """Whether `url` is a YouTube search results page with a query."""
    parts = urlsplit(url)
    if parts.scheme != "https" or parts.hostname not in _YOUTUBE_HOSTS:
        return False
    if parts.path != _YOUTUBE_RESULTS_PATH:
        return False

    queries = parse_qs(parts.query).get(_YOUTUBE_QUERY_KEY, [])
    return any(value.strip() for value in queries)


def reply_for(session: "ActionSession") -> dict | None:
    """The skill's controller-shaped turn 1 for this command, or None."""
    if session.finished or session.turns_used != 0:
        return None

    direct = _direct_native_reply(session)
    if direct is not None:
        return direct

    query = youtube_play_query(session.transcript)
    if query is None:
        return _web_page_reply(session)

    # YouTube Music requests use the same proven /results -> /watch executor;
    # a music.youtube.com search alone does not prove playback.
    # Playing a video delivers nothing to anyone, and the whole command is
    # this one shape, so `sends: false` and `done` are both right.
    return {
        "goal": session.goal,
        "sends": False,
        "steps": [
            {"do": "open_url", "url": youtube_results_url(query)},
            {"do": PLAY_FIRST_VIDEO},
        ],
        "done": True,
    }


# ---- one web page -----------------------------------------------------------
# The link opens in the default browser, as the planner's own open_url does; a
# browser named in the command ("in Chrome") is accepted and not re-routed.

GOOGLE_SEARCH_URL = "https://www.google.com/search"
_GOOGLE_QUERY_KEY = "q"
# Sites spoken by name alone. A bare name is otherwise an app ("Open GitHub"
# is GitHub Desktop), so only sites with no Mac app of the same name belong.
_NAMED_SITES = {"youtube": "https://www.youtube.com"}
# Common web TLDs only, so a file name ("readme.md", "notes.txt") is no site.
_WEB_TLDS = frozenset((
    "ai", "au", "blog", "ca", "cloud", "co", "com", "de", "design", "dev",
    "edu", "fm", "fr", "gg", "gov", "in", "info", "io", "jp", "live", "ly",
    "me", "net", "news", "online", "org", "page", "shop", "site", "so",
    "store", "studio", "tech", "to", "tv", "uk", "us", "world", "xyz",
))
_HOST_PATH = re.compile(
    r"^(?P<host>[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+)"
    r"(?P<path>/[^\s]*)?$", re.IGNORECASE)

_POLITE_START = r"""(?:(?:hey|ok|okay)\s+)?
        (?:(?:can|could|would|will)\s+you\s+)?
        (?:please\s+)?"""
_IN_BROWSER = r"""(?:\s+(?:in|on|with|using)\s+
            (?:(?:google\s+)?chrome|safari|arc|firefox|brave
              |(?:microsoft\s+)?edge|opera|(?:the|my)\s+browser))?"""
_POLITE_END = r"(?:\s+for\s+me)?(?:\s+please)?$"

# "open github.com"   "go to github.com in Chrome"   "visit youtube"
_OPEN_SITE = re.compile(
    rf"""^{_POLITE_START}
        (?:open|go\s+to|visit|navigate\s+to)\s+(?P<site>\S+)
        {_IN_BROWSER}{_POLITE_END}""",
    re.IGNORECASE | re.VERBOSE)
# "search Google for X"   "search for X on Google"   "look up X on Google"
_GOOGLE = re.compile(
    rf"""^{_POLITE_START}
        (?:
            search\s+google\s+for\s+(?P<for>.+?)
          | (?:search(?:\s+for)?|look\s+up)\s+(?P<on>.+?)\s+on\s+google
        )
        {_IN_BROWSER}{_POLITE_END}""",
    re.IGNORECASE | re.VERBOSE)


def web_page_url(transcript: str) -> str | None:
    """The one page a "open <site>" or "search Google for X" command opens.

    >>> web_page_url("Open github.com in Chrome")
    'https://github.com'
    >>> web_page_url("Search Google for it") is None
    True
    """
    text = " ".join(transcript.split()).rstrip(".!?")
    site = _OPEN_SITE.match(text)
    if site is not None:
        return _site_url(site.group("site"))

    search = _GOOGLE.match(text)
    if search is None:
        return None
    query = _spoken_query(search.group("for") or search.group("on"))
    if query is None:
        return None
    return f"{GOOGLE_SEARCH_URL}?{urlencode({_GOOGLE_QUERY_KEY: query})}"


def _site_url(site: str) -> str | None:
    """https:// plus a spoken host (and path), or a named site's home page."""
    named = _NAMED_SITES.get(site.casefold())
    if named is not None:
        return named

    match = _HOST_PATH.match(site)
    if match is None:
        return None
    host = match.group("host").lower()
    if host.rsplit(".", 1)[-1] not in _WEB_TLDS:
        return None
    return f"https://{host}{match.group('path') or ''}"


def _spoken_query(raw: str) -> str | None:
    """A search query as spoken, or None when it is not one search.

    Same bounds as the YouTube query: a few words, no second task, and not
    only a reference to the screen ("search Google for it").
    """
    query = raw.strip(" ,;:\"'")
    words = [word.casefold() for word in _WORD_RE.findall(query)]
    if not words or len(words) > MAX_QUERY_WORDS or len(query) > MAX_QUERY_CHARS:
        return None
    if _COMPOUND_WORDS.intersection(words) or _CLAUSE_BREAK.search(query):
        return None
    if all(word in _REFERENCE_WORDS for word in words):
        return None
    return query


def _web_page_reply(session: "ActionSession") -> dict | None:
    """The web page skill's turn 1, or None."""
    url = web_page_url(session.transcript)
    if url is None:
        return None

    # Opening a page delivers nothing to anyone, and the page is the whole
    # command, so `sends: false` and `done` are both right.
    return {
        "goal": session.goal,
        "sends": False,
        "steps": [{"do": "open_url", "url": url}],
        "done": True,
    }


# ---- instant direct native macOS skills (zero LLM latency) ------------------

_VOL_SET = re.compile(
    rf"^{_POLITE_START}(?:set|change)\s+(?:the\s+)?volume\s+(?:to\s+)?(\d{{1,3}})\s*%?(?:\s+percent)?{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_VOL_UP = re.compile(
    rf"^{_POLITE_START}(?:(?:turn|raise|increase)\s+(?:the\s+)?volume(?:\s+up)?|volume\s+up|louder){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_VOL_DOWN = re.compile(
    rf"^{_POLITE_START}(?:(?:turn|lower|decrease)\s+(?:the\s+)?volume(?:\s+down)?|volume\s+down|quieter){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_VOL_MUTE = re.compile(
    rf"^{_POLITE_START}mute(?:\s+(?:the\s+)?(?:volume|sound|audio|mac))?{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_VOL_UNMUTE = re.compile(
    rf"^{_POLITE_START}unmute(?:\s+(?:the\s+)?(?:volume|sound|audio|mac))?{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_BRIGHT_UP = re.compile(
    rf"^{_POLITE_START}(?:(?:turn|raise|increase)\s+(?:the\s+)?(?:screen\s+)?brightness(?:\s+up)?|brightness\s+up|brighter){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_BRIGHT_DOWN = re.compile(
    rf"^{_POLITE_START}(?:(?:turn|lower|decrease)\s+(?:the\s+)?(?:screen\s+)?brightness(?:\s+down)?|brightness\s+down|dimmer){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_DARK_ON = re.compile(
    rf"^{_POLITE_START}(?:(?:turn|switch)\s+(?:on\s+)?dark\s+mode(?:\s+on)?|enable\s+dark\s+mode|switch\s+to\s+dark\s+mode){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_DARK_OFF = re.compile(
    rf"^{_POLITE_START}(?:(?:turn|switch)\s+(?:off\s+)?dark\s+mode(?:\s+off)?|disable\s+dark\s+mode|switch\s+to\s+light\s+mode|enable\s+light\s+mode){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_DARK_TOGGLE = re.compile(
    rf"^{_POLITE_START}toggle\s+dark\s+mode{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_AWAKE_ON = re.compile(
    rf"^{_POLITE_START}(?:keep\s+(?:the\s+)?(?:mac|screen|display)\s+awake|stay\s+awake|turn\s+on\s+(?:stay\s+awake|caffeinate)){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_AWAKE_OFF = re.compile(
    rf"^{_POLITE_START}(?:allow\s+(?:the\s+)?(?:mac|screen|display)\s+to\s+sleep|turn\s+off\s+(?:stay\s+awake|caffeinate)|stop\s+staying\s+awake){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_LOCK_SCREEN = re.compile(
    rf"^{_POLITE_START}lock\s+(?:the\s+|my\s+)?(?:screen|mac|computer){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_MEDIA_NEXT = re.compile(
    rf"^{_POLITE_START}(?:(?:play\s+)?next\s+(?:song|track)|skip(?:\s+this)?\s+(?:song|track)){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_MEDIA_PREV = re.compile(
    rf"^{_POLITE_START}(?:(?:play\s+)?previous\s+(?:song|track)|go\s+back\s+a\s+(?:song|track)){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_SPOTIFY_PLAY = re.compile(
    rf"^{_POLITE_START}(?:play|search(?:\s+for)?)\s+(?P<q>.+?)\s+on\s+spotify{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TILE_LEFT = re.compile(
    rf"^{_POLITE_START}(?:tile|snap|move)\s+(?:this\s+|the\s+)?window\s+(?:to\s+(?:the\s+)?)?left{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TILE_RIGHT = re.compile(
    rf"^{_POLITE_START}(?:tile|snap|move)\s+(?:this\s+|the\s+)?window\s+(?:to\s+(?:the\s+)?)?right{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TILE_MAX = re.compile(
    rf"^{_POLITE_START}(?:maximize|fill)\s+(?:this\s+|the\s+)?window{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TILE_CENTER = re.compile(
    rf"^{_POLITE_START}center\s+(?:this\s+|the\s+)?window{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_WIN_MIN = re.compile(
    rf"^{_POLITE_START}minimize\s+(?:this\s+|the\s+)?window{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_BATTERY = re.compile(
    rf"^{_POLITE_START}(?:what(?:'s| is)\s+(?:my\s+)?battery(?:\s+level|\s+percentage)?|battery\s+(?:level|status)|check\s+battery){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_TIME = re.compile(
    rf"^{_POLITE_START}(?:what\s+time\s+is\s+it|what(?:'s| is)\s+the\s+time){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_DISK = re.compile(
    rf"^{_POLITE_START}(?:how\s+much\s+disk\s+space(?:\s+is\s+free|\s+do\s+i\s+have)?|check\s+disk\s+space|disk\s+space){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_MEMORY = re.compile(
    rf"^{_POLITE_START}(?:how\s+much\s+(?:ram|memory)(?:\s+is\s+free)?|check\s+(?:ram|memory)){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_NOW_PLAYING = re.compile(
    rf"^{_POLITE_START}(?:what(?:'s| is)\s+(?:currently\s+)?playing|current\s+(?:song|track)){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_CLIPBOARD = re.compile(
    rf"^{_POLITE_START}(?:what(?:'s| is)\s+(?:in|on)\s+my\s+clipboard|read\s+(?:my\s+)?clipboard){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_NEW = re.compile(
    rf"^{_POLITE_START}(?:open\s+(?:a\s+)?)?new\s+tab{_IN_BROWSER}{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_CLOSE = re.compile(
    rf"^{_POLITE_START}close\s+(?:this\s+|the\s+|current\s+)?tab{_IN_BROWSER}{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_NEXT = re.compile(
    rf"^{_POLITE_START}(?:switch\s+to\s+|go\s+to\s+)?next\s+tab{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_PREV = re.compile(
    rf"^{_POLITE_START}(?:switch\s+to\s+|go\s+to\s+)?previous\s+tab{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_RELOAD = re.compile(
    rf"^{_POLITE_START}(?:reload|refresh)\s+(?:this\s+|the\s+|current\s+)?(?:tab|page){_IN_BROWSER}{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_LIST = re.compile(
    rf"^{_POLITE_START}(?:list|show)\s+(?:my\s+|all\s+)?open\s+tabs{_IN_BROWSER}{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_TAB_SWITCH = re.compile(
    rf"^{_POLITE_START}(?:switch|go)\s+to\s+(?:the\s+)?(?P<q>.+?)\s+tab{_IN_BROWSER}{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_WIN_LIST = re.compile(
    rf"^{_POLITE_START}(?:list|show)\s+(?:my\s+|all\s+)?open\s+windows{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_PAGE_READ = re.compile(
    rf"^{_POLITE_START}(?:read\s+(?:this|the|current)\s+(?:page|tab)|what(?:'s| is)\s+on\s+this\s+(?:page|tab)){_IN_BROWSER}{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_RECENT_DOWNLOADS = re.compile(
    rf"^{_POLITE_START}(?:(?:list|show|check)\s+(?:my\s+)?recent\s+downloads|what\s+did\s+i\s+(?:just\s+)?download){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_BOOKMARKS_FIND = re.compile(
    rf"^{_POLITE_START}(?:search|find)\s+(?:my\s+)?bookmarks?(?:\s+for)?\s+(?P<q>.+?){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_FIND_FILES = re.compile(
    rf"^{_POLITE_START}(?:find|locate|search\s+for)\s+(?:the\s+)?files?(?:\s+(?:named|called|matching|for))?\s+(?P<q>.+?){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_CPU = re.compile(
    rf"^{_POLITE_START}(?:what(?:'s| is)\s+(?:my\s+)?cpu(?:\s+usage|\s+load)?|check\s+cpu(?:\s+usage)?){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_NETWORK = re.compile(
    rf"^{_POLITE_START}(?:what(?:'s| is)\s+(?:my\s+)?(?:ip|ip\s+address|network)(?:\s+status)?|check\s+network){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_INFO_PROFILE = re.compile(
    rf"^{_POLITE_START}(?:show\s+(?:my\s+)?system\s+profile|what(?:'s| is)\s+my\s+default\s+browser|what\s+coding\s+agents?\s+(?:do\s+i\s+have|are\s+installed)){_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)
_AGENTS_LIST = re.compile(
    rf"^{_POLITE_START}(?:list|show)\s+(?:my\s+|running\s+)?coding\s+agents?{_POLITE_END}",
    re.IGNORECASE | re.VERBOSE)


def _direct_native_reply(session: "ActionSession") -> dict | None:
    """Zero-LLM fast skill for unambiguous macOS system, media, window, and
    live system-info commands."""
    text = " ".join(session.transcript.split()).rstrip(".!?")

    def done(step: dict) -> dict:
        return {
            "goal": session.goal,
            "sends": False,
            "steps": [step],
            "done": True,
        }

    if text.casefold().startswith("open "):
        requested = text[5:].casefold()
        matches = {name for name in session.state.app_names
                   if name.casefold() == requested}
        if len(matches) == 1:
            return done({"do": "open_app", "app": matches.pop()})

    if (m := _VOL_SET.match(text)) is not None:
        level = int(m.group(1))
        if 0 <= level <= 100:
            return done({"do": "system_control", "action": "volume_set", "value": str(level)})
    if _VOL_UP.match(text):
        return done({"do": "system_control", "action": "volume_up"})
    if _VOL_DOWN.match(text):
        return done({"do": "system_control", "action": "volume_down"})
    if _VOL_MUTE.match(text):
        return done({"do": "system_control", "action": "volume_mute"})
    if _VOL_UNMUTE.match(text):
        return done({"do": "system_control", "action": "volume_unmute"})
    if _BRIGHT_UP.match(text):
        return done({"do": "system_control", "action": "brightness_up"})
    if _BRIGHT_DOWN.match(text):
        return done({"do": "system_control", "action": "brightness_down"})
    if _DARK_ON.match(text):
        return done({"do": "system_control", "action": "dark_mode_on"})
    if _DARK_OFF.match(text):
        return done({"do": "system_control", "action": "dark_mode_off"})
    if _DARK_TOGGLE.match(text):
        return done({"do": "system_control", "action": "dark_mode_toggle"})
    if _AWAKE_ON.match(text):
        return done({"do": "system_control", "action": "stay_awake_on"})
    if _AWAKE_OFF.match(text):
        return done({"do": "system_control", "action": "stay_awake_off"})
    if _LOCK_SCREEN.match(text):
        return done({"do": "system_control", "action": "lock_screen"})
    if _MEDIA_NEXT.match(text):
        return done({"do": "system_control", "action": "media_next"})
    if _MEDIA_PREV.match(text):
        return done({"do": "system_control", "action": "media_previous"})
    if (m := _SPOTIFY_PLAY.match(text)) is not None:
        query = _spoken_query(m.group("q"))
        if query is not None:
            from urllib.parse import quote
            return done({"do": "open_url", "url": f"spotify:search:{quote(query)}"})
    if _TILE_LEFT.match(text):
        return done({"do": "window_control", "action": "tile_left"})
    if _TILE_RIGHT.match(text):
        return done({"do": "window_control", "action": "tile_right"})
    if _TILE_MAX.match(text):
        return done({"do": "window_control", "action": "tile_maximize"})
    if _TILE_CENTER.match(text):
        return done({"do": "window_control", "action": "tile_center"})
    if _WIN_MIN.match(text):
        return done({"do": "window_control", "action": "minimize"})
    if _INFO_BATTERY.match(text):
        return done({"do": "answer", "info": "battery"})
    if _INFO_TIME.match(text):
        return done({"do": "answer", "info": "time"})
    if _INFO_DISK.match(text):
        return done({"do": "answer", "info": "disk"})
    if _INFO_MEMORY.match(text):
        return done({"do": "answer", "info": "memory"})
    if _INFO_NOW_PLAYING.match(text):
        return done({"do": "answer", "info": "now_playing"})
    if _INFO_CLIPBOARD.match(text):
        return done({"do": "answer", "info": "clipboard"})
    if _TAB_NEW.match(text):
        return done({"do": "browser_control", "action": "new_tab"})
    if _TAB_CLOSE.match(text):
        return done({"do": "browser_control", "action": "close_tab"})
    if _TAB_NEXT.match(text):
        return done({"do": "browser_control", "action": "next_tab"})
    if _TAB_PREV.match(text):
        return done({"do": "browser_control", "action": "previous_tab"})
    if _TAB_RELOAD.match(text):
        return done({"do": "browser_control", "action": "reload"})
    if _TAB_LIST.match(text):
        return done({"do": "browser_control", "action": "list_tabs"})
    if (m := _TAB_SWITCH.match(text)) is not None:
        query = _spoken_query(m.group("q"))
        if query is not None:
            return done({"do": "browser_control", "action": "switch_tab", "target": query})
    if _WIN_LIST.match(text):
        return done({"do": "window_control", "action": "list"})
    if _PAGE_READ.match(text):
        return done({"do": "browser_control", "action": "read_page"})
    if _RECENT_DOWNLOADS.match(text):
        return done({"do": "browser_control", "action": "recent_downloads"})
    if (m := _BOOKMARKS_FIND.match(text)) is not None:
        query = _spoken_query(m.group("q"))
        if query is not None:
            return done({"do": "browser_control", "action": "bookmarks", "target": query})
    if (m := _FIND_FILES.match(text)) is not None:
        query = _spoken_query(m.group("q"))
        if query is not None:
            return done({"do": "find_files", "query": query})
    if _INFO_CPU.match(text):
        return done({"do": "answer", "info": "cpu"})
    if _INFO_NETWORK.match(text):
        return done({"do": "answer", "info": "network"})
    if _INFO_PROFILE.match(text):
        return done({"do": "answer", "info": "profile"})
    if _AGENTS_LIST.match(text) and session.state.shell_access_enabled:
        return done({"do": "coding_agent", "action": "list"})
    return None
