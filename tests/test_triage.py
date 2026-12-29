"""Smoke test: builds a fake Mac home (Contacts + Messages databases, made-up people only), runs the real
triage.py against it, and checks the scan, the local server and the apply dry run. Never touches your own data.

    python3 -m unittest discover -s tests -v
"""
import json, os, socket, sqlite3, subprocess, sys, tempfile, time, unittest, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TRIAGE = os.environ.get('TRIAGE_BIN') or os.path.join(ROOT, 'triage.py')
APPLE = 978307200


def fake_home(home):
    src = os.path.join(home, 'Library/Application Support/AddressBook/Sources/FAKE')
    os.makedirs(src)
    ab = sqlite3.connect(os.path.join(src, 'AddressBook-v22.abcddb'))
    ab.executescript('''
      create table ZABCDRECORD (Z_PK integer primary key, ZUNIQUEID text, ZFIRSTNAME text, ZMIDDLENAME text, ZLASTNAME text,
        ZORGANIZATION text, ZNICKNAME text, ZJOBTITLE text, ZDISPLAYFLAGS integer, ZBIRTHDAY real);
      create table ZABCDPHONENUMBER (ZOWNER integer, ZFULLNUMBER text, ZLABEL text, ZORDERINGINDEX integer);
      create table ZABCDEMAILADDRESS (ZOWNER integer, ZADDRESS text, ZORDERINGINDEX integer);
      create table ZABCDNOTE (ZCONTACT integer, ZTEXT text);
      insert into ZABCDRECORD values (1, 'A:ABPerson', 'Ada', null, 'Live', null, null, null, 0, null);
      insert into ZABCDRECORD values (2, 'B:ABPerson', 'Bo', null, 'Dead', null, null, null, 0, null);
      insert into ZABCDRECORD values (3, 'C:ABPerson', null, null, null, 'Acme Plumbing', null, null, 1, null);
      insert into ZABCDPHONENUMBER values (1, '(408) 555-0101', '_$!<Mobile>!$_', 0);
      insert into ZABCDPHONENUMBER values (2, '+1 408 555 0102', '_$!<Mobile>!$_', 0);
      insert into ZABCDEMAILADDRESS values (3, 'hi@acme.example', 0);
    ''')
    ab.commit(); ab.close()
    os.makedirs(os.path.join(home, 'Library/Messages'))
    im = sqlite3.connect(os.path.join(home, 'Library/Messages/chat.db'))
    im.executescript('''
      create table chat (ROWID integer primary key, chat_identifier text, style integer);
      create table handle (ROWID integer primary key, id text);
      create table message (ROWID integer primary key, date integer, is_from_me integer, text text, attributedBody blob,
        service text, associated_message_type integer, handle_id integer, cache_has_attachments integer, item_type integer);
      create table chat_message_join (chat_id integer, message_id integer);
      insert into chat values (1, '+14085550101', 45);
      insert into handle values (1, '+14085550101');
    ''')
    now = int((time.time() - APPLE - 86400) * 1e9)   # yesterday, in Messages' nanosecond format
    for i, (me, text) in enumerate([(0, 'Dinner Friday?'), (1, 'Yes!')], 1):
        im.execute('insert into message values (?,?,?,?,null,"iMessage",0,1,0,0)', (i, now + i, me, text))
        im.execute('insert into chat_message_join values (1, ?)', (i,))
    im.commit(); im.close()


def free_port():
    s = socket.socket(); s.bind(('127.0.0.1', 0)); p = s.getsockname()[1]; s.close(); return p


def get(url):
    return urllib.request.urlopen(url, timeout=5).read()


@unittest.skipUnless(sys.platform == 'darwin', 'macOS only')
class Smoke(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); home = self.tmp.name
        fake_home(home)
        self.port = free_port()
        self.env = dict(os.environ, HOME=home, TRIAGE_DIR=os.path.join(home, 'state'), TRIAGE_PORT=str(self.port))

    def tearDown(self):
        self.tmp.cleanup()

    def run_cli(self, *args):
        cmd = [TRIAGE] if os.access(TRIAGE, os.X_OK) and not TRIAGE.endswith('.py') else [sys.executable, TRIAGE]
        return subprocess.run(cmd + list(args), env=self.env, capture_output=True, text=True, timeout=60)

    def test_help_and_version(self):
        self.assertIn('apply --execute', self.run_cli('--help').stdout)
        self.assertRegex(self.run_cli('--version').stdout, r'contacts-triage \d')

    def test_scan_serve_and_dry_run(self):
        cmd = [TRIAGE] if not TRIAGE.endswith('.py') else [sys.executable, TRIAGE]
        p = subprocess.Popen(cmd + ['--no-open'], env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            self.assertIn('3 contacts: 1 live, 0 warm, 0 stale, 2 dead', p.stdout.readline())
            self.assertIn('Open http://127.0.0.1:%d' % self.port, p.stdout.readline())
            base = 'http://127.0.0.1:%d' % self.port
            self.assertIn(b'data-runner', get(base + '/'))
            cards = {c['name']: c for c in json.loads(get(base + '/api/cards'))['cards']}
            self.assertEqual(cards['Ada Live']['cls'], 'live')
            self.assertIn('Last you wrote yesterday on iMessage', cards['Ada Live']['summary'])
            self.assertEqual(cards['Bo Dead']['cls'], 'dead')
            self.assertEqual(cards['Acme Plumbing']['kind'], 'business')
            post = lambda path, body: urllib.request.urlopen(urllib.request.Request(
                base + path, json.dumps(body).encode(), {'Content-Type': 'application/json'}), timeout=5).read()
            post('/api/decision', dict(id='A:ABPerson', action='message', message='Hi Ada', name='Ada Live'))
            post('/api/decision', dict(id='B:ABPerson', action='delete', name='Bo Dead'))
            plan = get(base + '/api/dry-run').decode()
        finally:
            p.terminate(); p.wait(10); p.stdout.close()
        self.assertIn('SEND 1 messages', plan)
        self.assertIn('DELETE 1 contacts', plan)
        self.assertIn('DRY RUN: nothing was sent or deleted', plan)
        # --execute without the exact phrase must refuse and change nothing
        r = self.run_cli('apply', '--execute', '--confirm', 'SEND 9 DELETE 9')
        self.assertIn('Refused', r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.env['TRIAGE_DIR'], 'applied.jsonl')))


if __name__ == '__main__':
    unittest.main()


APP_BIN = os.path.join(ROOT, 'mac/build/Contacts Triage.app/Contents/MacOS/ContactsTriage')


@unittest.skipUnless(os.path.exists(APP_BIN), 'Mac app not built (mac/build.sh)')
class AppSmoke(unittest.TestCase):
    """Runs the built Mac app's --scan mode on this Mac's real contacts (read-only) and checks it reports counts."""
    def test_scan(self):
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run([APP_BIN, '--scan'], env=dict(os.environ, TRIAGE_FILES=d), capture_output=True, text=True, timeout=120)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertRegex(r.stdout, r'^\d+ contacts')
            self.assertIn('contact-decisions-', r.stdout)
            self.assertIn('DELETE 0 contacts', r.stdout)
            self.assertEqual(os.listdir(d), [], 'a scan writes no files')

    def test_self_test(self):
        """Edits and deletes a throwaway contact with the app's own code, and runs Apply with simulated sending
        (re-queue, stop mid-batch, no account, Messages not allowed). Adds and removes one contact named "Zz Self-Test"."""
        with tempfile.TemporaryDirectory() as d:
            env = dict(os.environ, TRIAGE_FILES=os.path.join(d, 'files'), TRIAGE_FAKE_SEND='ok', TRIAGE_AUTO_CONFIRM='1', TRIAGE_TEST_NO_NOTES='1')
            r = subprocess.run([APP_BIN, '--self-test'], env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual([l for l in r.stdout.splitlines() if l.startswith('FAIL')], [], r.stdout)
