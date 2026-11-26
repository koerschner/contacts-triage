Claude (anthropic-primary/claude-opus-5-5), assisting Nathan:
> # Contacts triage
>
> Swipe through every contact on your Mac and decide who stays. Each card shows when you last talked, what was said and on which app (iMessage, SMS, WhatsApp, calls). Keep the live ones and send them a text in the same keystroke, delete the dead ones, and fix names and numbers as you go.
>
> https://github.com/koerschner/contacts-triage/raw/main/demo.mp4
>
> ## Run it
>
> **On an iPhone (or any browser):** open https://contacts-triage.vercel.app, export your contacts from the Contacts app (Lists, press and hold All Contacts, Export, Save to Files) and pick the file. It's parsed in your browser and never uploaded. There's also a demo deck.
>
> **On a Mac, with your message history:**
>
> ```sh
> mkdir contacts-triage && cd contacts-triage && curl -fsSLO https://contacts-triage.vercel.app/triage.py -O https://contacts-triage.vercel.app/index.html && python3 triage.py
> ```
>
> It needs nothing beyond the Python that ships with macOS. Give your terminal Full Disk Access first (System Settings > Privacy & Security > Full Disk Access), because Messages and Contacts are protected. Add `--phone` to swipe from your phone over the same Wi-Fi, and `--message "Hi!"` to change the default text.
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
>

