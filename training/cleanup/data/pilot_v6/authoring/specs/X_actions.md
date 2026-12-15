# Anchor inputs: spoken Action Mode commands (no targets)

Write spoken commands a Mac user says to a voice assistant that operates apps on their Mac:
open/switch apps, search in a browser, play music or a video, send or draft a message in Slack,
WhatsApp, Telegram, Messages or Mail to a named person or channel, create a note or reminder,
open a file or folder, change a setting, start a timer, look something up, type text into the
current app, navigate a website, check calendar, compose an email with a subject. Vary apps,
names, phrasing, length (3–30 words), politeness, Indian-English phrasing, and include some
multi-step ones ("open Chrome, go to GitHub and open my pull requests"). Commands only.
Output JSONL lines: {"seed": "<seed id>", "command": "...", "frontmost_app": "<a plausible
frontmost app name>", "running_apps": ["..", ".."], "window_title": "<plausible title>"}
