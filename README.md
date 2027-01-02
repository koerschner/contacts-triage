Claude Opus, assisting Nathan:
> # Closer Circle
>
> A Mac app for cleaning out your contacts. It merges duplicates, then shows your contacts one at a time, with when you last talked and what was said (iMessage, SMS, WhatsApp, calls), so you can keep, text or delete each one. When you're done, it sends the texts through Messages and deletes the contacts you dropped, after saving them to a CSV file.
>
> Download: https://koerschner.com/closer-circle/ (signed and notarized, macOS 13 or later, Apple silicon and Intel).
>
> ## Use it
>
> 1. Open the DMG and drag Closer Circle to Applications, then open it and allow Contacts.
> 2. Optional: to see message history, turn on Closer Circle under System Settings › Privacy & Security › Full Disk Access, then reopen it.
> 3. If some people have more than one card (same number, email or name), the app opens on a duplicates page: merge each group (every number, email and detail is kept), skip it, or merge them all. Where the cards already have different decisions, you choose which one the merged card gets.
> 4. Swipe through the cards (keys below), most recent conversation first. Each decision is written as you go to `~/Documents/Closer Circle/contact-decisions-yyyymmdd.csv`, one row per contact (name, next step: text, keep or delete, the message, when, and what happened). The app reads it back when it opens.
> 5. When every contact has a decision, the recap opens: **Send messages**, **Delete contacts** and **Export contacts to delete**. Each asks first, shows progress and can be stopped. Contacts are saved with all their details to `~/Documents/Closer Circle/old-contacts-yyyymmdd.csv` before they're deleted, so you can add them back (Contacts › File › Import).
>
> Those two CSV files are the only files the app writes; each keeps the date it was first written. Texts go out through Messages: iMessage first, SMS if that fails. WhatsApp is never sent automatically; each card has an "open in WhatsApp" link. Settings (⌘,) holds the default text, where `{first name}` becomes each person's first name.
>
> ## Keys
>
> | Key | Does |
> | --- | --- |
> | ← → | move between cards |
> | Enter | keep, and queue the text in the box |
> | K | keep, no text |
> | D | queue for deletion |
> | I | type a message for this person (Esc to leave) |
> | ⌘, | Settings: the default text (`{first name}` works) |
> | C | edit the contact |
> | Z or ⌘Z | undo |
> | ⌘F | find a contact |
> | R | review the lists |
> | ⌘= ⌘− ⌘0 | text size |
>
> ## Build it
>
> Needs macOS 13+ and Apple's Command Line Tools (`xcode-select --install`). From the repo:
>
> ```sh
> mac/build.sh        # mac/build/Closer Circle.app and a DMG, ad-hoc signed for your own Mac
> ```
>
> To sign and notarize for other people, set `DEVELOPER_ID`, `NOTARY_KEY`, `NOTARY_KEY_ID` and `NOTARY_ISSUER` (an App Store Connect API key); the top of `mac/build.sh` shows how. The app is one Swift file (`mac/main.swift`) that shows `index.html` in a window.
>
> ## Without the app
>
> - **Python, on a Mac:** put `triage.py` and `index.html` in one folder, give your terminal Full Disk Access, and run `python3 triage.py`. Standard library only (Python 3.9+). Then `python3 triage.py apply` shows the plan, and `python3 triage.py apply --execute --confirm "SEND 40 DELETE 310"` does it (the counts must match the plan).
> - **In a browser (iPhone too):** open `index.html` and pick a contacts file exported from the Contacts app (Lists › press and hold All Contacts › Export). It's read in the browser and never uploaded, and there's a demo deck. A phone can't read messages, so these cards have no history.
>
> ## Tests
>
> - `python3 -m unittest discover -s tests -v`: the Python version against a fake Contacts and Messages library. If `mac/build/` has the app, also its `--scan` and `--self-test` (adds, edits and deletes one throwaway contact named "Zz Self-Test", sends with simulated sending, and checks both CSV files and merging two throwaway duplicates).
> - `PLAYWRIGHT_FROM=<folder with playwright> node tests/ui/ui_test.mjs`: the page in headless WebKit against `tests/ui/mock_app.py` (light and dark, keys, Find, undo, the duplicates page, the recap, progress and Stop, empty and error states, 20,000 contacts, 200% zoom).
> - The "Intel check" workflow runs a shipped DMG on an Intel Mac.
>
> ## Privacy
>
> Everything stays on your Mac. The app makes no network requests; it reads your Contacts, and with Full Disk Access your Messages, WhatsApp and call history, read-only. The only changes are the edits, texts and deletions you confirm, and the two CSV files.
>
> ## Updates and bugs
>
> For a new version, download the DMG again from https://koerschner.com/closer-circle/ and replace the app in Applications; your decisions stay in `~/Documents/Closer Circle`. Report bugs at https://github.com/koerschner/closer-circle/issues.
>
> ## Licence
>
> MIT. See [LICENSE](LICENSE).
