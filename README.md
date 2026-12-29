Claude Opus, assisting Nathan:
> # Contacts triage
>
> Swipe through every contact on your Mac and decide who stays. Each card shows when you last talked, what was said and on which app (iMessage, SMS, WhatsApp, calls). Keep the live ones and send them a text in the same keystroke, delete the dead ones, and fix names and numbers as you go.
>
> Demo video: https://contacts-triage.vercel.app/demo.mp4
>
> ## Run it
>
> **On an iPhone (or any browser):** open https://contacts-triage.vercel.app, export your contacts from the Contacts app (Lists, press and hold All Contacts, Export, Save to Files) and pick the file. It's parsed in your browser and never uploaded. There's also a demo deck.
>
> **Mac app:** open `Contacts-Triage-<version>.dmg`, drag Contacts Triage to Applications and open it. It asks for Contacts access. For message history, turn it on under System Settings > Privacy & Security > Full Disk Access and reopen it. Review your swipes, then press Apply: a native dialog with the exact counts asks before anything is sent or deleted, and a backup of every contact goes to Documents first. It's signed with a Developer ID and notarized. Build it with `mac/build.sh` (the comments at the top say how to sign and notarize).
>
> **On a Mac, with your message history (Homebrew):**
>
> ```sh
> brew tap koerschner/contacts-triage https://github.com/koerschner/contacts-triage
> brew trust koerschner/contacts-triage
> brew install contacts-triage
> contacts-triage
> ```
>
> Give your terminal Full Disk Access first (System Settings > Privacy & Security > Full Disk Access), because Messages and Contacts are protected. Add `--phone` to swipe from your phone over the same Wi-Fi, and `--message "Hi!"` to change the default text. The commands below say `python3 triage.py`; after a Homebrew install, use `contacts-triage` instead.
>
> **Without Homebrew:** download `triage.py` and `index.html` into one folder and run `python3 triage.py`. It needs only the Python standard library (3.9 or newer). On a Mac without Apple's Command Line Tools, the first `python3` asks to install them.
>
> **Tests:**
>
> - `python3 -m unittest discover -s tests -v` runs the Python version against a fake Contacts and Messages library. If `mac/build/` has the app, it also runs the app's `--scan` and `--self-test`. The self-test adds, edits and deletes one throwaway contact, and runs Apply with simulated sending.
> - `PLAYWRIGHT_FROM=<folder with playwright> node tests/ui/ui_test.mjs` drives the page in headless WebKit against a mock of the app (`tests/ui/mock_app.py`). It covers light and dark mode, keys, Find, undo, Apply progress and Stop, the no-history banner, empty, error, 20,000 contacts and 200% zoom.
> - The "Intel check" GitHub workflow runs a shipped DMG on an Intel Mac.
>
> ## Keys
>
> | Key | Does |
> | --- | --- |
> | ← → | move between cards |
> | Enter | keep, and queue the text in the box |
> | K | keep, no text |
> | D | queue for deletion |
> | E | edit the text for this person |
> | C | edit the contact (saves to Contacts right away) |
> | Z | undo |
> | R | review the lists |
>
> On a phone, swipe the card right to keep and text, left to delete, or use the buttons. "Send now from this phone" opens your Messages app with the text filled in.
>
> ## Nothing happens until you say so
>
> On the Mac, swiping only records decisions in `~/.contacts-triage/`. When you're done, look at the plan and then run it:
>
> ```sh
> python3 triage.py apply                                          # dry run: every text and every deletion
> python3 triage.py apply --execute --confirm "SEND 40 DELETE 310"  # the counts must match the dry run
> ```
>
> Texts go out through Messages (iMessage, falling back to SMS). Before deleting anything it saves a vCard of all your contacts to `~/Documents`; double-click it to restore. macOS asks once for permission to control Messages and Contacts.
>
> ## Privacy
>
> The website is static: your contacts file is read in the browser and never uploaded. The Mac app runs on your Mac. The app listens on 127.0.0.1 only (and on your Wi-Fi with `--phone`), makes no network calls and sends no data anywhere. The scan only reads your databases; the only writes are the edits, texts and deletions you choose.
>
> ## How "live" is decided
>
> Live: a message or call in the last 6 months. Warm: 6 months to 2 years. Stale: 2 to 5 years, or only a shared group chat. Dead: over 5 years, or nothing at all. A thread where they never wrote back counts as stale.
