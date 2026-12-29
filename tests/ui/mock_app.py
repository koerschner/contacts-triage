"""A stand-in for the Mac app's triage:// API, so index.html can be tested in a headless browser.
    python3 mock_app.py PORT MODE      MODE: normal | nohistory | empty | error | huge
Made-up contacts only. Apply is simulated: it walks the plan slowly and honours /api/cancel."""
import json, sys, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path

PORT, MODE = int(sys.argv[1]), sys.argv[2]
HTML = (Path(__file__).resolve().parents[2] / 'index.html').read_text().replace('<body>', '<body data-runner data-app>', 1)
N = {'normal': 30, 'small': 3, 'nohistory': 30, 'empty': 0, 'error': 0, 'huge': 20000}[MODE]
CLS = ['live', 'warm', 'stale', 'dead']
now = time.time()
cards = [dict(id='C%d:ABPerson' % i, name='Person %05d' % i, org='', first_name='Person', last_name='%05d' % i, job='', company=False,
              phones=[dict(number='+1 408 555 %04d' % (i % 10000), label='mobile')], emails=[], note='', birthday=None,
              cls=None if MODE == 'nohistory' else CLS[i % 4], kind='person', summary='' if MODE == 'nohistory' else 'Last talked %d days ago on iMessage' % i,
              to=dict(handle='+1408555%04d' % (i % 10000), service='auto'), last=None if MODE == 'nohistory' else dict(ts=now - i * 86400, channel='iMessage'),
              threads={}, calls=None) for i in range(N)]
data = dict(generated='2026-12-29T00:00:00', message='Happy holidays, {first name}!', history=MODE != 'nohistory', cards=cards)
dec, prog, lock = {}, dict(running=False, text='', cancel=False), threading.Lock()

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
        if p == '/api/progress': return self.out(dict(running=prog['running'], text=prog['text']))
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
        if p == '/api/cancel': prog['cancel'] = True; return self.out({'ok': True})
        if p == '/api/open-settings': return self.out({'ok': True})
        if p == '/api/export-deletes': return self.out('Saved %d contacts to delete in ~/Documents/Contacts Triage/contacts-to-delete.csv.' % sum(d['action'] == 'delete' for d in dec.values()), 'text/plain')
        if p == '/api/apply':
            want = 'delete' if b.get('what') == 'delete' else 'message'
            todo = [k for k, d in dec.items() if d['action'] == want and not d.get('done')]
            prog.update(running=True, cancel=False); log = ''
            for i, k in enumerate(todo):
                if prog['cancel']: log += 'Stopped. %d not done yet; press Apply again to finish them.\n' % (len(todo) - i); break
                prog['text'] = log + 'Working %d of %d…' % (i + 1, len(todo)); time.sleep(1.0); log += 'ok   %s\n' % dec[k]['name']
                dec[k]['done'] = ('sent ' if want == 'message' else 'deleted ') + time.strftime('%F %T')
            prog['running'] = False
            return self.out(log + 'Done.', 'text/plain')
        self.out({'error': 'not found'}, code=404)

ThreadingHTTPServer(('127.0.0.1', PORT), H).serve_forever()
