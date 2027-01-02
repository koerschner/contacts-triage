"""A stand-in for the Mac app's triage:// API, so index.html can be tested in a headless browser.
    python3 mock_app.py PORT MODE      MODE: normal | nohistory | empty | error | huge
Made-up contacts only. Apply is simulated: it walks the plan slowly and honours /api/cancel."""
import json, sys, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path

PORT, MODE = int(sys.argv[1]), sys.argv[2]
HTML = (Path(__file__).resolve().parents[2] / 'index.html').read_text().replace('<body>', '<body data-runner data-app>', 1)
N = {'normal': 30, 'small': 3, 'dups': 6, 'undelivered': 3, 'nohistory': 30, 'empty': 0, 'error': 0, 'huge': 20000}[MODE]
CLS = ['live', 'warm', 'stale', 'dead']
now = time.time()
cards = [dict(id='C%d:ABPerson' % i, name='Person %05d' % i, org='', first_name='Person', last_name='%05d' % i, job='', company=False,
              phones=[dict(number='+1 408 555 %04d' % (i % 10000), label='mobile')], emails=[], note='', birthday=None,
              cls=None if MODE == 'nohistory' else CLS[i % 4], kind='person', summary='' if MODE == 'nohistory' else 'Last talked %d days ago on iMessage' % i,
              to=dict(handle='+1408555%04d' % (i % 10000), service='auto'), last=None if MODE == 'nohistory' else dict(ts=now - i * 86400, channel='iMessage'),
              threads={}, calls=None) for i in range(N)]
data = dict(generated='2026-12-29T00:00:00', message='Happy holidays, {first name}!', history=MODE != 'nohistory', cards=cards)
dec, prog, lock = {}, dict(running=False, text='', cancel=False, done=0, total=0), threading.Lock()
groups = []
if MODE == 'undelivered':   # one text sent, one not delivered by Messages
    dec.update({cards[0]['id']: dict(action='message', name='a', message='hi', ts=1, done='sent 2026-12-30 12:29:01 via iMessage'),
                cards[1]['id']: dict(action='message', name='b', message='hi', ts=2, done='not delivered 2026-12-30 12:29:02 (Messages error 22)')})
if MODE == 'dups':   # two duplicate pairs: 0+1 (decisions agree), 2+3 (keep vs delete: a conflict)
    for a, b in ((0, 1), (2, 3)): cards[b]['phones'] = cards[a]['phones']; groups.append([cards[a]['id'], cards[b]['id']])
    dec.update({cards[0]['id']: dict(action='keep', name='a', message='', ts=1), cards[1]['id']: dict(action='keep', name='b', message='', ts=2),
                cards[2]['id']: dict(action='keep', name='c', message='', ts=3), cards[3]['id']: dict(action='delete', name='d', message='', ts=4)})
def proposals():
    byid = {c['id']: c for c in cards}; out = []
    for ids in groups:
        ds = {dec[i]['action'] for i in ids if i in dec}
        out.append(dict(ids=sorted(ids), cards=[dict(id=i, name=byid[i]['name'], phones=byid[i]['phones'], emails=[]) for i in ids],
                        merged=dict(name=byid[ids[0]]['name'], phones=[byid[ids[0]]['phones'][0]['number']], emails=[]),
                        decision=dec.get(ids[0]) if len(ds) == 1 else None))
    return out

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, body, ctype='application/json', code=200):
        b = body if isinstance(body, bytes) else (body.encode() if isinstance(body, str) else json.dumps(body).encode())
        self.send_response(code); self.send_header('Content-Type', ctype); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        p = self.path.split('?')[0]
        if p == '/': return self.out(HTML, 'text/html')
        if MODE == 'error': return self.out({'error': "Couldn't read Contacts: test error"}, code=500)
        if p == '/api/cards': return self.out(data)
        if p == '/api/decisions': return self.out(dec)
        if p == '/api/progress': return self.out(dict(running=prog['running'], text=prog['text'], done=prog.get('done', 0), total=prog.get('total', 0)))
        if p == '/api/merges': return self.out(proposals())
        if p == '/api/dry-run': return self.out('DRY RUN: %d decided' % len(dec), 'text/plain')
        self.out({'error': 'not found'}, code=404)
    def do_POST(self):
        b = json.loads(self.rfile.read(int(self.headers.get('Content-Length') or 0)) or b'{}')
        p = self.path
        if p == '/api/decision':
            with lock:
                if b.get('action') is None: dec.pop(b['id'], None)
                else: dec[b['id']] = dict(action=b['action'], name=b.get('name', ''), message=b.get('message', ''), ts=time.time())
            return self.out({'decisions': dec})
        if p == '/api/undo':
            with lock:
                if not dec: return self.out({'decisions': dec})
                k = max(dec, key=lambda k: dec[k]['ts']); dec.pop(k)
            return self.out({'undone': k, 'decisions': dec})
        if p in ('/api/merge', '/api/merge-skip'):
            ids = sorted(b['ids']); g = next(x for x in groups if sorted(x) == ids); groups.remove(g)
            if p == '/api/merge':
                ds = {dec[i]['action'] for i in ids if i in dec}
                gone = ids[1]; cards[:] = [c for c in cards if c['id'] != gone]; dec.pop(gone, None)
                if len(ds) > 1: dec.pop(ids[0], None)   # disagreeing decisions: the merged card goes back to the queue
            return self.out({'ok': True})
        if p == '/api/confirm-merge-all': return self.out({'ok': True})
        if p == '/api/cancel': prog['cancel'] = True; return self.out({'ok': True})
        if p in ('/api/open-settings', '/api/log'): return self.out({'ok': True})
        if p == '/api/export-deletes': return self.out('Saved %d contacts to delete in ~/Documents/Closer Circle/contacts-to-delete.csv.' % sum(d['action'] == 'delete' for d in dec.values()), 'text/plain')
        if p == '/api/apply' and b.get('what') == 'retry':
            ks = [k for k, d in dec.items() if d.get('done', '').startswith('not delivered')]
            for k in ks: dec[k]['done'] = 'sent %s via SMS' % time.strftime('%F %T')
            return self.out('Resent %d of %d as SMS.' % (len(ks), len(ks)), 'text/plain')
        if p == '/api/apply' and not [k for k, d in dec.items() if d['action'] == ('delete' if b.get('what') == 'delete' else 'message') and not d.get('done')]:
            return self.out('No texts left to send.' if b.get('what') != 'delete' else 'No contacts left to delete.', 'text/plain')
        if p == '/api/apply':
            want = 'delete' if b.get('what') == 'delete' else 'message'
            todo = [k for k, d in dec.items() if d['action'] == want and not d.get('done')]
            prog.update(running=True, cancel=False, done=0, total=len(todo)); verb = 'Deleting' if want == 'delete' else 'Sending'
            for i, k in enumerate(todo):
                prog.update(text='%s %d of %d' % (verb, i + 1, len(todo)), done=i); time.sleep(1.0)
                dec[k]['done'] = ('sent ' if want == 'message' else 'deleted ') + time.strftime('%F %T')
            prog['running'] = False
            return self.out('%s %d of %d.' % ('Deleted' if want == 'delete' else 'Sent', len(todo), len(todo)), 'text/plain')
        self.out({'error': 'not found'}, code=404)

ThreadingHTTPServer(('127.0.0.1', PORT), H).serve_forever()
