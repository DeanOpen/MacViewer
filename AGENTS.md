# MacViewer Personal

User instructions take precedence. This checkout keeps DeanOpen/MacViewer as the core and adds personal multi-monitor presentation for the user's Mac.

- Read `personal/README.md` and `personal/upstream.json` before changing the personal layer or syncing upstream.
- Keep new presentation code in `Sources/MacViewer/Personal/`. Keep upstream integration points small, mark them `PERSONAL-HOOK:`, and register modified upstream files in `personal/upstream.json`.
- Preserve byte parity with the pinned upstream for `Sources/UltraViewerProtocol/`, `ThirdParty/`, and `Package.swift`. Do not change the pin to conceal a local core change. Any deliberate new core work must follow the user's requested scope and update the documented maintenance strategy.
- Use a single connection and decoder for multiple windows of one remote desktop. Each monitor needs its own feed and input projection; it must not depend on the main tab's selected monitor.
- Keep monitor windows in fit mode. Invalid monitor geometry must clear the image and disable its input instead of switching silently to another screen.
- Run `python3 personal/check-upstream.py`, relevant Swift tests, and `git diff --check`. Use `personal/build.sh` to package the personal app, preserving its updater protection.
- Do not replace a running app, disconnect a live remote session, publish, or install a periodic updater unless requested. Building in `dist/` is ordinary authorized local work.

The report `personal/RESEARCH-2026-12-01.md` distinguishes verified source behavior from pending validation with a real two-monitor remote peer.

- The session toolbar is one row: monitor segment and Split on the bar, then named menus (View, Actions, Chat & Files), Clipboard, the control switch and Disconnect. Every control has a text label. Do not show a wall of disabled tools before connection. Double-clicking titlebar space fills the current display work area and switches the remote image to fit.
