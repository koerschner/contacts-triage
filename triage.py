#!/usr/bin/env python3
"""Contacts triage for macOS: swipe through your contacts, keep the live ones (and text them), delete the dead ones.

  python3 triage.py                      scan your Mac and open the swipe app at http://127.0.0.1:4191
  python3 triage.py --message "Hi!"      same, with a different default text
  python3 triage.py --demo               try it on made-up contacts (nothing on your Mac is read or changed)
  python3 triage.py apply                dry run: print every text it would send and every contact it would delete
  python3 triage.py apply --execute --confirm "SEND 12 DELETE 340"   really do it (the counts must match the dry run)

Everything stays on your Mac. The scan only reads Contacts, Messages (iMessage/SMS), WhatsApp for Mac and
call history. Swiping only records decisions. Nothing is sent or deleted until you run `apply --execute`,
which first saves a vCard backup of every contact. No dependencies beyond the Python that ships with macOS.
"""
import collections, datetime, glob, json, os, re, shutil, sqlite3, subprocess, sys, tempfile, threading, time, webbrowser
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser('~')
STATE = os.environ.get('TRIAGE_DIR') or os.path.join(HOME, '.contacts-triage')
PORT = int(os.environ.get('TRIAGE_PORT') or 4191)   # 4190 is on the browsers' blocked-port list
APPLE = 978307200    # seconds from 1970 to Apple's 2001 epoch
YEAR = 365.25 * 86400
ARGS = sys.argv[1:]

def opt(name, default=None):
    return ARGS[ARGS.index(name) + 1] if name in ARGS and ARGS.index(name) + 1 < len(ARGS) else default

def ro(path):
    c = sqlite3.connect('file:%s?mode=ro' % path, uri=True); c.row_factory = sqlite3.Row; return c

def nphone(s):
    d = re.sub(r'\D', '', s or '')
    if len(d) == 11 and d[0] == '1': d = d[1:]
    return d[-10:] if len(d) >= 10 else d

def iso(ts): return datetime.datetime.fromtimestamp(ts).strftime('%Y-%m-%d') if ts else None
def clean(t): return re.sub(r'\s+', ' ', (t or '').replace('\ufffc', '[attachment]')).strip()
def label(l):
    m = re.match(r'_\$!<(.*)>!\$_', l or ''); return (m.group(1) if m else (l or '')).lower()

def body(text, blob):
    """Newer Messages rows keep the text only inside attributedBody (a typedstream); pull the string out."""
    if text: return text
    if not blob: return ''
    i = blob.find(b'NSString')
    if i < 0: return ''
    r = blob[i + 8:]; j = r.find(b'+')
    if j < 0 or j + 1 >= len(r): return ''
    r = r[j + 1:]
    if r[0] == 0x81: n = int.from_bytes(r[1:3], 'little'); r = r[3:]
    elif r[0] == 0x82: n = int.from_bytes(r[1:5], 'little'); r = r[5:]
    else: n = r[0]; r = r[1:]
    return r[:n].decode('utf8', 'replace')

def ago(ts):
    d = (time.time() - ts) / 86400
    if d < 1: return 'today'
    if d < 2: return 'yesterday'
    if d < 45: return '%d days ago' % round(d)
    if d < 330: return '%d months ago' % round(d / 30.4)
    y = d / 365.25
    return ('%.1f years ago' % y) if y < 2 else ('%d years ago' % round(y))

def need_access(what, err):
    sys.exit("\nCan't read %s (%s).\nGive your terminal app Full Disk Access: System Settings > Privacy & Security > "
             "Full Disk Access, turn on Terminal (or iTerm, Ghostty...), then quit and reopen it and run this again.\n" % (what, err))

# ---------------------------------------------------------------- scan
def scan():
    # Contacts: every account (iCloud, Google, On My Mac) has its own database under Sources/.
    ab_dir = os.path.join(HOME, 'Library/Application Support/AddressBook')
    dbs = glob.glob(os.path.join(ab_dir, 'Sources/*/AddressBook-v22.abcddb')) or [os.path.join(ab_dir, 'AddressBook-v22.abcddb')]
    people, seen = [], set()
    for db in dbs:
        try: ab = ro(db); rows = ab.execute("select * from ZABCDRECORD where ZUNIQUEID like '%:ABPerson'").fetchall()
        except sqlite3.Error as e: need_access('Contacts', e)
        local = {}
        for r in rows:
            if r['ZUNIQUEID'] in seen: continue
            seen.add(r['ZUNIQUEID'])
            name = ' '.join(x for x in [r['ZFIRSTNAME'], r['ZMIDDLENAME'], r['ZLASTNAME']] if x).strip()
            c = dict(id=r['ZUNIQUEID'], name=name or r['ZORGANIZATION'] or r['ZNICKNAME'] or '(no name)', org=r['ZORGANIZATION'] or '',
                     first_name=r['ZFIRSTNAME'] or '', last_name=r['ZLASTNAME'] or '',
                     job=r['ZJOBTITLE'] or '', company=bool(r['ZDISPLAYFLAGS'] and r['ZDISPLAYFLAGS'] & 1) if 'ZDISPLAYFLAGS' in r.keys() else not name, phones=[], emails=[], note='',
                     birthday=iso(r['ZBIRTHDAY'] + APPLE) if r['ZBIRTHDAY'] is not None else None)
            local[r['Z_PK']] = c; people.append(c)
        def each(q):
            for r in ab.execute(q):
                if r['ZOWNER'] in local: yield local[r['ZOWNER']], r
        for c, r in each("select * from ZABCDPHONENUMBER order by ZORDERINGINDEX"):
            if r['ZFULLNUMBER']: c['phones'].append(dict(number=r['ZFULLNUMBER'], label=label(r['ZLABEL'])))
        for c, r in each("select * from ZABCDEMAILADDRESS order by ZORDERINGINDEX"):
            if r['ZADDRESS']: c['emails'].append(r['ZADDRESS'].strip())
        for r in ab.execute("select ZCONTACT, ZTEXT from ZABCDNOTE where ZTEXT is not null"):
            if r['ZCONTACT'] in local: local[r['ZCONTACT']]['note'] = clean(re.sub(r'<HTCData>.*?</HTCData>', '', r['ZTEXT'], flags=re.S))[:300]
    by_phone, by_email = collections.defaultdict(list), collections.defaultdict(list)
    for c in people:
        for p in c['phones']:
            if nphone(p['number']): by_phone[nphone(p['number'])].append(c)
        for e in c['emails']: by_email[e.lower()].append(c)
    def owners(h):
        h = (h or '').strip()
        return by_email.get(h.lower(), []) if '@' in h else by_phone.get(nphone(h), [])
    threads = {k: collections.defaultdict(list) for k in ('im', 'wa')}   # channel -> contact id -> [(ts, from_me, text, handle)]
    group_last = collections.defaultdict(float)                          # contact id -> their last message in any group chat

    # iMessage / SMS
    try:
        im = ro(os.path.join(HOME, 'Library/Messages/chat.db'))
        chats = {r['ROWID']: r for r in im.execute("select ROWID, chat_identifier, style from chat")}
        handles = {r['ROWID']: r['id'] for r in im.execute("select ROWID, id from handle")}
        svc = {}
        for r in im.execute("""select m.date, m.is_from_me, m.text, m.attributedBody, m.service, m.associated_message_type amt,
                m.handle_id, m.cache_has_attachments att, j.chat_id from message m join chat_message_join j on j.message_id=m.ROWID
                where m.item_type=0"""):
            ch = chats.get(r['chat_id'])
            if not ch: continue
            ts = (r['date'] / 1e9 if r['date'] > 1e12 else r['date']) + APPLE
            if ch['style'] == 45:   # 1:1 chat
                t = '' if r['amt'] else (clean(body(r['text'], r['attributedBody'])) or ('[attachment]' if r['att'] else ''))
                for o in owners(ch['chat_identifier']):
                    threads['im'][o['id']].append((ts, bool(r['is_from_me']), t, ch['chat_identifier'])); svc[o['id']] = r['service']
            elif not r['is_from_me']:
                for o in owners(handles.get(r['handle_id'])): group_last[o['id']] = max(group_last[o['id']], ts)
    except sqlite3.Error as e:
        need_access('Messages', e)

    # WhatsApp for Mac (optional)
    wa_db = os.path.join(HOME, 'Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite')
    if os.path.exists(wa_db):
        try:
            wa = ro(wa_db)
            by_name = collections.defaultdict(list)
            for c in people: by_name[c['name'].lower()].append(c)
            def wa_owners(jid, name=None):
                o = owners(jid.split('@')[0]) if jid and jid.endswith('@s.whatsapp.net') else []
                return o or (by_name[name.lower()] if name and len(by_name.get(name.lower(), [])) == 1 else [])
            media = {1: '[photo]', 2: '[video]', 3: '[voice message]', 4: '[contact]', 5: '[location]', 7: '[link]', 8: '[file]', 15: '[sticker]'}
            sess = {r['Z_PK']: r for r in wa.execute("select Z_PK, ZCONTACTJID, ZPARTNERNAME, ZSESSIONTYPE from ZWACHATSESSION")}
            members = {r['Z_PK']: (r['ZMEMBERJID'], r['ZCONTACTNAME']) for r in wa.execute("select Z_PK, ZMEMBERJID, ZCONTACTNAME from ZWAGROUPMEMBER")}
            for r in wa.execute("select ZCHATSESSION, ZTEXT, ZISFROMME, ZMESSAGEDATE, ZMESSAGETYPE, ZGROUPMEMBER from ZWAMESSAGE where ZMESSAGEDATE is not null"):
                se = sess.get(r['ZCHATSESSION'])
                if not se: continue
                ts = r['ZMESSAGEDATE'] + APPLE
                if se['ZSESSIONTYPE'] == 0:
                    t = clean(r['ZTEXT']) or media.get(r['ZMESSAGETYPE'], '')
                    if t:
                        for o in wa_owners(se['ZCONTACTJID'], se['ZPARTNERNAME']): threads['wa'][o['id']].append((ts, bool(r['ZISFROMME']), t, se['ZCONTACTJID']))
                elif se['ZSESSIONTYPE'] == 1 and not r['ZISFROMME'] and r['ZGROUPMEMBER'] in members:
                    for o in wa_owners(*members[r['ZGROUPMEMBER']]): group_last[o['id']] = max(group_last[o['id']], ts)
        except sqlite3.Error as e:
            print('WhatsApp skipped:', e)

    # Call history (macOS keeps only recent calls)
    calls = collections.defaultdict(list)
    try:
        ch = ro(os.path.join(HOME, 'Library/Application Support/CallHistoryDB/CallHistory.storedata'))
        for r in ch.execute("select ZADDRESS, ZDATE, ZDURATION, ZORIGINATED from ZCALLRECORD"):
            a = r['ZADDRESS']; a = a.decode('utf8', 'ignore') if isinstance(a, bytes) else a
            for o in owners(a): calls[o['id']].append((r['ZDATE'] + APPLE, r['ZDURATION'] or 0, bool(r['ZORIGINATED'])))
    except sqlite3.Error:
        pass

    cards = []
    for c in people:
        t = {}
        for k, name in (('im', svc.get(c['id']) or 'iMessage'), ('wa', 'WhatsApp')):
            ms = sorted(threads[k].get(c['id'], []))
            if not ms: continue
            sent = sum(1 for m in ms if m[1]); real = [m for m in ms if m[2]]
            t[k] = dict(channel='iMessage' if name == 'iMessage' else ('WhatsApp' if k == 'wa' else 'SMS'), handle=ms[-1][3],
                        count=len(ms), sent=sent, received=len(ms) - sent, first=iso(ms[0][0]), last=iso(ms[-1][0]), last_ts=ms[-1][0],
                        last_from_me=ms[-1][1], recent=[dict(d=iso(m[0]), me=m[1], t=m[2][:400]) for m in real[-6:]])
        cl = sorted(calls.get(c['id'], []))
        ev = [(x['last_ts'], x['channel']) for x in t.values()] + ([(cl[-1][0], 'call')] if cl else [])
        last = max(ev) if ev else None
        age = (time.time() - last[0]) / YEAR if last else None
        any_reply = any(x['received'] for x in t.values()) or bool(cl)
        if age is None: cls = 'stale' if group_last.get(c['id']) and (time.time() - group_last[c['id']]) / YEAR < 2 else 'dead'
        else: cls = 'live' if age < .5 else 'warm' if age < 2 else 'stale' if age < 5 else 'dead'
        if cls in ('live', 'warm') and not any_reply and sum(x['count'] for x in t.values()) <= 3: cls = 'stale'
        to = None
        if 'im' in t: to = dict(handle=t['im']['handle'], service=t['im']['channel'])
        elif c['phones']:
            p = sorted(c['phones'], key=lambda p: 0 if p['label'] in ('mobile', 'iphone', 'main', '') else 1)[0]['number']
            d = re.sub(r'\D', '', p)
            to = dict(handle=('+' + d) if p.strip().startswith('+') else ('+1' + d if len(d) == 10 else '+' + d), service='auto')
        # one plain-language line about where things stand
        if last:
            top = max(t.values(), key=lambda x: x['last_ts']) if t else None
            s = 'Last %s %s' % ('talked' if not top or top['last_ts'] < last[0] else ('you wrote' if top['last_from_me'] else 'they wrote'), ago(last[0]))
            s += ' on %s' % last[1]
            if top and top['recent'] and top['last_ts'] >= last[0]: s += ': \u201c%s\u201d' % top['recent'][-1]['t'][:120]
            n = sum(x['count'] for x in t.values())
            if n: s += ' \u00b7 %d messages since %s' % (n, min(x['first'] for x in t.values())[:4])
            if cl: s += ' \u00b7 %d recent calls' % len(cl)
        elif group_last.get(c['id']): s = 'No direct messages; last spoke in a group chat you share %s.' % ago(group_last[c['id']])
        else: s = 'No messages or calls found with this person.'
        cards.append(dict(c, cls=cls, kind='business' if c['company'] else 'person', summary=s, to=to,
                          last=dict(ts=last[0], channel=last[1]) if last else None, threads=t,
                          calls=dict(count=len(cl), last=iso(cl[-1][0]), outgoing=cl[-1][2], minutes=round(cl[-1][1] / 60, 1)) if cl else None))
    order = dict(live=0, warm=1, stale=2, dead=3)
    cards.sort(key=lambda k: (order[k['cls']], -(k['last']['ts'] if k['last'] else 0), k['name'].lower()))
    counts = collections.Counter(k['cls'] for k in cards)
    print('%d contacts: %s' % (len(cards), ', '.join('%d %s' % (counts[k], k) for k in order)))
    return cards

# ---------------------------------------------------------------- server
lock = threading.Lock()
def path(name): return os.path.join(STATE, name)
def load_dec(): return json.load(open(path('decisions.json'))) if os.path.exists(path('decisions.json')) else {}
def save_dec(d):
    tmp = path('decisions.json.tmp')
    with open(tmp, 'w') as f: json.dump(d, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path('decisions.json'))

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, body, ctype='application/json', code=200):
        b = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code); self.send_header('Content-Type', ctype + '; charset=utf-8')
        self.send_header('Content-Length', str(len(b))); self.send_header('Cache-Control', 'no-store'); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        p = self.path.split('?')[0]
        if p == '/': self.out(open(os.path.join(HERE, 'index.html'), 'rb').read(), 'text/html')
        elif p == '/api/cards': self.out(open(path('cards.json'), 'rb').read())
        elif p == '/api/decisions':
            with lock: self.out(load_dec())
        elif p == '/api/dry-run':
            r = subprocess.run([sys.executable, os.path.abspath(__file__), 'apply'], capture_output=True, text=True, env=dict(os.environ, TRIAGE_DIR=STATE))
            self.out((r.stdout + r.stderr).encode(), 'text/plain')
        else: self.out({'error': 'not found'}, code=404)
    def do_POST(self):
        b = json.loads(self.rfile.read(int(self.headers.get('Content-Length') or 0)) or b'{}')
        with lock:
            d = load_dec()
            if self.path == '/api/decision':
                a = b.get('action')
                if a is None: d.pop(b['id'], None)
                elif a in ('delete', 'keep', 'message'):
                    e = dict(action=a, name=b.get('name', ''), ts=time.time())
                    msg = (b.get('message') or '').strip()
                    if a == 'message': e = dict(e, message=msg) if msg else dict(e, action='keep')
                    d[b['id']] = e
                else: return self.out({'error': 'bad action'}, code=400)
            elif self.path == '/api/undo':
                if not d: return self.out({'decisions': d})
                cid = max(d, key=lambda k: d[k]['ts']); d.pop(cid); save_dec(d); return self.out({'undone': cid, 'decisions': d})
            elif self.path == '/api/edit':
                data = json.load(open(path('cards.json')))
                card = next((c for c in data['cards'] if c['id'] == b['id']), None)
                if not card: return self.out({'error': 'no such card'}, code=404)
                if not data.get('demo'):
                    ok, err = edit_contact(b['id'], b['changes'])
                    if not ok: return self.out({'error': err[-300:]}, code=500)
                update_card(card, b['changes'])
                json.dump(data, open(path('cards.json'), 'w'), ensure_ascii=False)
                return self.out({'card': card})
            else: return self.out({'error': 'not found'}, code=404)
            save_dec(d); self.out({'decisions': d})

def serve(cards, message):
    os.makedirs(STATE, exist_ok=True)
    json.dump(dict(generated=datetime.datetime.now().isoformat(timespec='seconds'), message=message, demo='--demo' in ARGS, cards=cards),
              open(path('cards.json'), 'w'), ensure_ascii=False)
    url = 'http://127.0.0.1:%d' % PORT
    srv = ThreadingHTTPServer((os.environ.get('TRIAGE_HOST') or '127.0.0.1', PORT), Handler)   # set TRIAGE_HOST to reach it from your phone
    print('Open %s  (Ctrl-C to stop; your swipes are saved in %s)' % (url, STATE), flush=True)
    if '--no-open' not in ARGS: threading.Timer(.5, lambda: webbrowser.open(url)).start()
    try: srv.serve_forever()
    except KeyboardInterrupt: print('\nStopped. Run `python3 triage.py apply` to see the plan.')

# ---------------------------------------------------------------- apply
SEND = '''on run {h, m, svc}
tell application "Messages"
  if svc is "iMessage" then
    set s to 1st account whose service type = iMessage
  else
    set s to 1st account whose service type = SMS
  end if
  send m to participant h of s
end tell
end run'''
DELETE = '''on run {cid}
tell application "Contacts"
  delete person id cid
  save
end tell
end run'''
BACKUP = '''on run {f}
tell application "Contacts" to set v to vcard of every person
set AppleScript's text item delimiters to ""
set fh to open for access (POSIX file f) with write permission
write (v as text) to fh as «class utf8»
close access fh
end run'''

def edit_contact(cid, ch):
    """Write the changed fields straight to Contacts.app. ch holds only what changed: first_name, last_name, org, note,
    phones (list of numbers) and emails (list of addresses). Values go in as arguments, never into the script text."""
    args, lines = [cid], ['on run argv', 'tell application "Contacts"', 'set p to person id (item 1 of argv)']
    def arg(v): args.append(v); return '(item %d of argv)' % len(args)
    for k, prop in (('first_name', 'first name'), ('last_name', 'last name'), ('org', 'organization'), ('note', 'note')):
        if k in ch: lines.append('set %s of p to %s' % (prop, arg(ch[k])))
    for k, cls, default in (('phones', 'phone', 'mobile'), ('emails', 'email', 'home')):
        if k not in ch: continue
        lines += ['set old to label of every %s of p' % cls, 'delete every %s of p' % cls]
        for i, v in enumerate(ch[k], 1):
            lines += ['if (count of old) >= %d then' % i, 'set l to item %d of old' % i, 'else', 'set l to "%s"' % default, 'end if',
                      'make new %s at end of %ss of p with properties {label:l, value:%s}' % (cls, cls, arg(v))]
    lines += ['save', 'end tell', 'end run']
    return osa('\n'.join(lines), *args)

def update_card(c, ch):
    for k in ('first_name', 'last_name', 'org', 'note'):
        if k in ch: c[k] = ch[k]
    if 'first_name' in ch and 'first' in c: c['first'] = ch['first_name']
    if 'phones' in ch:
        old = [p.get('label', '') for p in c['phones']]
        c['phones'] = [dict(number=n, label=old[i] if i < len(old) else 'mobile') for i, n in enumerate(ch['phones'])]
        if not c.get('to') or c['to'].get('service') == 'auto':
            n = ch['phones'][0] if ch['phones'] else None; d = re.sub(r'\D', '', n or '')
            c['to'] = dict(handle=('+' + d) if n.strip().startswith('+') else ('+1' + d if len(d) == 10 else '+' + d), service='auto') if d else None
    if 'emails' in ch: c['emails'] = ch['emails']
    name = ' '.join(x for x in [c.get('first_name') or c.get('first'), c.get('last_name')] if x).strip()
    c['name'] = name or c.get('org') or c['name']

def osa(script, *a):
    r = subprocess.run(['osascript', '-e', script] + list(a), capture_output=True, text=True, timeout=600)
    return r.returncode == 0, (r.stdout + r.stderr).strip()

def apply():
    if not os.path.exists(path('cards.json')): sys.exit('Nothing to apply yet: run `python3 triage.py` first.')
    data = json.load(open(path('cards.json'))); cards = {c['id']: c for c in data['cards']}
    dec = load_dec(); log = path('applied.jsonl'); done = set()
    if os.path.exists(log):
        for l in open(log):
            e = json.loads(l)
            if e['ok']: done.add((e['step'], e['id']))
    sends, deletes, keeps, seen = [], [], [], set()
    for cid, d in sorted(dec.items(), key=lambda kv: kv[1]['ts']):
        c = cards.get(cid)
        if not c: continue
        if d['action'] == 'delete': deletes.append(c)
        elif d['action'] == 'message' and c['to'] and c['to']['handle'] not in seen: seen.add(c['to']['handle']); sends.append((c, d['message']))
        else: keeps.append(c)
    sends = [(c, m) for c, m in sends if ('send', c['id']) not in done]
    deletes = [c for c in deletes if ('delete', c['id']) not in done]
    print('PLAN  %d contacts: %d decided, %d not reviewed (left alone)\n' % (len(cards), len(dec), len(cards) - len(dec)))
    print('SEND %d messages' % len(sends))
    for c, m in sends: print('  %-30s %-26s %-9s %r' % (c['name'][:30], c['to']['handle'], c['to']['service'], m))
    print('\nDELETE %d contacts' % len(deletes))
    for c in deletes: print('  %-30s %s' % (c['name'][:30], ', '.join(p['number'] for p in c['phones']) or ', '.join(c['emails'])))
    print('\nKEEP silently: %d' % len(keeps))
    phrase = 'SEND %d DELETE %d' % (len(sends), len(deletes))
    if '--execute' not in ARGS:
        print('\nDRY RUN: nothing was sent or deleted.\nTo do it:  python3 triage.py apply --execute --confirm "%s"' % phrase); return
    if opt('--confirm') != phrase: sys.exit('\nRefused: pass --confirm "%s" (the counts must match this plan).' % phrase)
    if data.get('demo'): sys.exit('\nThis is demo data: nothing to send or delete.')
    if deletes:
        f = os.path.join(HOME, 'Documents', 'contacts-backup-%s.vcf' % time.strftime('%Y-%m-%d-%H%M%S'))
        ok, err = osa(BACKUP, f)
        if not ok or not os.path.getsize(f): sys.exit('Backup failed, nothing changed: %s' % err)
        print('\nBackup of every contact: %s (double-click it to restore)' % f)
    def record(step, c, ok, detail):
        with open(log, 'a') as fh: fh.write(json.dumps(dict(t=time.strftime('%F %T'), step=step, id=c['id'], name=c['name'], ok=ok, detail=detail)) + '\n')
        print(('ok   ' if ok else 'FAIL ') + step, c['name'], detail)
    for c, m in sends:
        ok, detail = False, ''
        for s in (['iMessage', 'SMS'] if c['to']['service'] in ('iMessage', 'auto') else ['SMS', 'iMessage']):
            ok, detail = osa(SEND, c['to']['handle'], m, s)
            if ok: detail = 'via %s' % s; break
        record('send', c, ok, detail); time.sleep(1.5)
    for c in deletes:
        ok, detail = osa(DELETE, c['id']); record('delete', c, ok, detail)
    print('\nDone. Log: %s' % log)

# ---------------------------------------------------------------- demo data
def demo():
    now = time.time(); D = 86400
    def th(channel, handle, msgs):
        ms = [dict(d=iso(now - a * D), me=me, t=t) for a, me, t in msgs]
        return dict(channel=channel, handle=handle, count=len(msgs) * 37, sent=len(msgs) * 19, received=len(msgs) * 18,
                    first=iso(now - 2400 * D), last=ms[-1]['d'], last_ts=now - msgs[-1][0] * D, last_from_me=msgs[-1][1], recent=ms)
    P = [  # name, org, phone, cls, days since last, thread
        ('Maya Chen', '', '+14155550123', 'live', 3, th('iMessage', '+14155550123', [(9, False, 'are we still on for pie on thursday?'), (8, True, 'obviously. bringing the pecan one'), (3, False, 'see you there!!')])),
        ('Dev Patel', 'Lattice', '+16505550188', 'live', 21, th('iMessage', '+16505550188', [(40, True, 'congrats on the launch man'), (21, False, 'thank you!! drinks soon')])),
        ('Grandma Rose', '', '+15035550142', 'live', 6, th('SMS', '+15035550142', [(6, False, 'Call me when you land sweetheart')])),
        ('Jordan (Airbnb host)', '', '+13105550177', 'warm', 260, th('iMessage', '+13105550177', [(262, True, 'Checked out, thanks for everything!'), (260, False, 'Safe travels!')])),
        ('Sam Okafor', '', '+12125550164', 'warm', 400, th('WhatsApp', '+12125550164', [(430, False, 'you around for the reunion?'), (400, True, "can't make it, next time for sure")])),
        ('Plumber - Mike', 'Mike\u2019s Plumbing', '+15125550111', 'stale', 1100, th('SMS', '+15125550111', [(1100, False, 'On my way, 15 min')])),
        ('Tinder Alex', '', '+17185550190', 'dead', 2900, th('iMessage', '+17185550190', [(2900, True, 'hey! this is alex from the app')])),
        ('Brian Work', 'Initech', '+14085550102', 'dead', 3300, th('SMS', '+14085550102', [(3300, False, 'Can you cover my shift Saturday?')])),
        ('Dentist', 'Smile Dental', '+15125550199', 'dead', None, None),
        ('Unknown Guy Party', '', '+19175550133', 'dead', None, None),
    ]
    cards = []
    for i, (name, org, phone, cls, days, t) in enumerate(P):
        k = 'wa' if t and t['channel'] == 'WhatsApp' else 'im'
        if days is None: s = 'No messages or calls found with this person.'
        else:
            m = t['recent'][-1]
            s = 'Last %s %s on %s: \u201c%s\u201d \u00b7 %d messages since %s' % ('you wrote' if m['me'] else 'they wrote', ago(now - days * D), t['channel'], m['t'], t['count'], t['first'][:4])
        first, _, last_name = name.partition(' ') if not org or ' ' in name else (name, '', '')
        cards.append(dict(id='demo-%d' % i, name=name, first_name=first, last_name=last_name, org=org, job='', company=False, phones=[dict(number=phone, label='mobile')], emails=[], note='',
                          birthday=None, cls=cls, kind='business' if org and cls != 'live' and 'Plumb' in name or name == 'Dentist' else 'person',
                          summary=s, to=dict(handle=phone, service=t['channel'] if t and k == 'im' else 'auto'),
                          last=dict(ts=now - days * D, channel=t['channel']) if days else None, threads={k: t} if t else {}, calls=None))
    return cards

if __name__ == '__main__':
    if ARGS[:1] == ['apply']: apply()
    elif '--demo' in ARGS:
        STATE = tempfile.mkdtemp(prefix='contacts-triage-demo-'); serve(demo(), opt('--message', 'Happy Thanksgiving!'))
    else:
        if sys.platform != 'darwin': sys.exit('This reads macOS Contacts and Messages, so it only runs on a Mac.')
        serve(scan(), opt('--message', 'Happy holidays!'))
