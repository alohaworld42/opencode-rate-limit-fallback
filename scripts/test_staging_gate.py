import os, pathlib, subprocess, tempfile, unittest, stat, json
ROOT=pathlib.Path(__file__).parent
GIT='''#!/bin/bash
case "$1" in
rev-parse)
 case "$2" in
 --show-toplevel) printf '%s\\n' "$FIXTURE_ROOT";;
 --abbrev-ref) echo staging;;
 HEAD) echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;;
 origin/staging) if [ "$STALE_STAGE" = 1 ] && [ "$(cat "$FIXTURE_ROOT/fetch-count" 2>/dev/null)" = 2 ]; then echo cccccccccccccccccccccccccccccccccccccccc; else echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; fi;;
 origin/main) if [ "$STALE_MAIN" = 1 ] && [ "$(cat "$FIXTURE_ROOT/fetch-count" 2>/dev/null)" = 2 ]; then echo dddddddddddddddddddddddddddddddddddddddd; else echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; fi;;
 *) exit 99;;
 esac;;
status) [ "${STATUS_FAIL:-0}" = 1 ] && exit 1; if [ "${FINAL_STATUS_FAIL:-0}" = 1 ] && [ "$#" = 3 ]; then exit 1; fi; if [ "$TRACKED_CHANGE" = 1 ] && [ "$#" = 3 ]; then echo ' M fixture.txt'; fi;;
remote) [ "${REMOTE_FAIL:-0}" = 1 ] && exit 1; echo "  HEAD branch: ${DEFAULT_BRANCH:-main}";;
fetch) n=$(cat "$FIXTURE_ROOT/fetch-count" 2>/dev/null || echo 0); echo $((n+1)) > "$FIXTURE_ROOT/fetch-count";;
merge-base) exit 0;;
push) printf '%s\\n' "$*" >> "$FIXTURE_ROOT/push.log"; exit "${PUSH_STATUS:-0}";;
*) echo unexpected-git >&2; exit 99;;
esac
'''
NPM='''#!/bin/bash
printf '%s\\n' "$*" >> "$FIXTURE_ROOT/npm.log"
case "$1" in ci) exit "${CI_STATUS:-0}";; run) if [ "$2" = lint ]; then exit "${LINT_STATUS:-0}"; fi; exit 0;; *) exit 99;; esac
'''
PYTHON='''#!/bin/bash
if [ "$1" = - ] && [ "${DISCOVERY_FAIL:-0}" = 1 ]; then exit 1; fi
if [ "$1" = -m ] && [ "$2" = http.server ]; then printf '%s\\n' "$*" >> "$FIXTURE_ROOT/server.log"; exec /bin/sleep 15; fi
if [ "$1" = -m ] && [ "$2" = venv ]; then
  printf '%s\\n' "$3" >> "$FIXTURE_ROOT/venv.log"
  [ "${VENV_FAIL:-0}" = 1 ] && exit 1
  mkdir -p "$3/bin"
  printf '#!/bin/bash\\nprintf "%%s\\\\n" "$*" >> "$FIXTURE_ROOT/pip.log"\\nexit 0\\n' > "$3/bin/python"
  chmod +x "$3/bin/python"; exit 0
fi
exec /usr/bin/python3 "$@"
'''
CURL='''#!/bin/bash
printf '%s\\n' "$*" >> "$FIXTURE_ROOT/curl.log"
printf 200
'''
class GateTest(unittest.TestCase):
 def run_fixture(self,args=(),node=False,html=False,python=False,**flags):
  with tempfile.TemporaryDirectory(dir=ROOT) as td:
   root=pathlib.Path(td); bin=root/'bin';bin.mkdir()
   for n,code in [('git',GIT),('npm',NPM),('python3',PYTHON),('curl',CURL),('sleep','#!/bin/bash\nexit 0\n')]:
    p=bin/n;p.write_text(code);p.chmod(0o755)
   if node:(root/'package.json').write_text(json.dumps({'scripts':{'build':'fake','test':'fake','lint':'fake'}}))
   if html:(root/'index.html').write_text('<html>fixture</html>')
   if python:(root/'test_fake.py').write_text('pass\n')
   env={'PATH':str(bin)+':'+os.environ['PATH'],'HOME':str(root),'TMPDIR':str(root),'FIXTURE_ROOT':str(root),**{k:str(v) for k,v in flags.items()}}
   r=subprocess.run(['bash',str(ROOT/'staging-pruefen.sh'),*args],cwd=root,env=env,capture_output=True,text=True,timeout=15)
   logs={p.name:p.read_text() for p in root.glob('*.log')}
   if python and 'venv.log' in logs:
    self.assertFalse(pathlib.Path(logs['venv.log'].strip()).exists(), 'temporary venv must be removed after run')
   return r,logs
 def test_git_status_failure_blocks(self):
  r,l=self.run_fixture(('--uebernehmen',),STATUS_FAIL=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_final_git_status_failure_blocks(self):
  r,l=self.run_fixture(('--uebernehmen',),FINAL_STATUS_FAIL=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_python_venv_is_unique_and_cleaned(self):
  r,a=self.run_fixture(python=True);self.assertEqual(r.returncode,0,r.stderr)
  r,b=self.run_fixture(python=True);self.assertEqual(r.returncode,0,r.stderr)
  self.assertNotEqual(a['venv.log'],b['venv.log']);self.assertIn('-m pytest -q',a['pip.log'])
 def test_python_venv_failure_stops_and_cleans(self):
  r,l=self.run_fixture(('--uebernehmen',),python=True,VENV_FAIL=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_no_default_branch_fallback(self):
  for flags in ({'REMOTE_FAIL':1},{'DEFAULT_BRANCH':'other'}):
   r,l=self.run_fixture(('--uebernehmen',),**flags);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_discovery_failure_blocks(self):
  r,l=self.run_fixture(('--uebernehmen',),node=True,DISCOVERY_FAIL=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l);self.assertNotIn('npm.log',l)
 def test_ci_cannot_promote(self):
  r,l=self.run_fixture(('--uebernehmen',),CI='true');self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_unknown_option_rejected(self):
  r,l=self.run_fixture(('--unknown',));self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_failed_install_no_unlocked_fallback_or_build(self):
  r,l=self.run_fixture(node=True,CI_STATUS=1);self.assertNotEqual(r.returncode,0);self.assertEqual(l['npm.log'].splitlines(),['ci --ignore-scripts --no-audit --no-fund'])
 def test_declared_lint_failure_blocks(self):
  r,l=self.run_fixture(node=True,LINT_STATUS=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_ordinary_gate_is_readonly(self):
  r,l=self.run_fixture(node=True);self.assertEqual(r.returncode,0,r.stderr);self.assertNotIn('push.log',l)
 def test_remote_stage_advanced_during_test_blocks(self):
  r,l=self.run_fixture(('--uebernehmen',),STALE_STAGE=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_remote_main_advanced_blocks(self):
  r,l=self.run_fixture(('--uebernehmen',),STALE_MAIN=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_tracked_changes_during_build_block(self):
  r,l=self.run_fixture(('--uebernehmen',),TRACKED_CHANGE=1);self.assertNotEqual(r.returncode,0);self.assertNotIn('push.log',l)
 def test_failed_push_propagates_exitstatus(self):
  r,l=self.run_fixture(('--uebernehmen',),PUSH_STATUS=1);self.assertNotEqual(r.returncode,0);self.assertIn('push.log',l)
 def test_fake_push_exact_sha_only(self):
  r,l=self.run_fixture(('--uebernehmen',));self.assertEqual(r.returncode,0,r.stderr);self.assertEqual(l['push.log'].strip(),'push origin aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:refs/heads/main')
 def test_http_server_loopback_and_curl_no_proxy(self):
  r,l=self.run_fixture(html=True);self.assertEqual(r.returncode,0,r.stderr);self.assertIn('--bind 127.0.0.1',l['server.log']);self.assertIn("--noproxy *",l['curl.log'])
if __name__=='__main__':unittest.main(verbosity=2)
