Claude (anthropic-primary/claude-opus-5-5), assisting Nathan:
> # Contacts triage
>
> Swipe through every contact on your Mac and decide who stays. Each card shows when you last talked, what was said and on which app (iMessage, SMS, WhatsApp, calls). Keep the live ones and send them a text in the same keystroke, delete the dead ones, and fix names and numbers as you go.
>
> https://github.com/koerschner/contacts-triage/raw/main/demo.mp4
>
> ## Run it
>
> ```sh
> git clone https://github.com/koerschner/contacts-triage && cd contacts-triage
> python3 triage.py --demo                          # try it on made-up contacts first
> python3 triage.py --message "Happy Thanksgiving!" # your real contacts
> ```
>
> It needs a Mac and nothing else (the Python that ships with macOS is enough). Give your terminal Full Disk Access first (System Settings > Privacy & Security > Full Disk Access), because Messages and Contacts are protected.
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
> On a phone, open the same page (for example over Tailscale, with `TRIAGE_HOST=0.0.0.0` if you trust your network) and swipe the card: right keeps and texts, left deletes, or use the buttons. "Send now from this phone" opens your own Messages app with the text filled in.
>
> ## Nothing happens until you say so
>
> Swiping only records decisions in `~/.contacts-triage/`. When you're done, look at the plan and then run it:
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
> Everything runs on your Mac. The app listens on 127.0.0.1 only (unless you set TRIAGE_HOST), makes no network calls and sends no data anywhere. The scan only reads your databases; the only writes are the edits, texts and deletions you choose.
>
> ## How "live" is decided
>
> Live: a message or call in the last 6 months. Warm: 6 months to 2 years. Stale: 2 to 5 years, or only a shared group chat. Dead: over 5 years, or nothing at all. A thread where they never wrote back counts as stale.
>

