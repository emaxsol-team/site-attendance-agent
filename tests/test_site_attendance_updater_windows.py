"""자동 업데이트 시험. 로컬 가짜 서버만 사용하고 예약 작업은 등록하지 않는다."""
import base64
import http.server
import os
from pathlib import Path
import shutil
import subprocess
import threading

import pytest

REPO = Path(__file__).resolve().parents[1]
AGENT = (REPO / 'site_attendance_agent.ps1').read_bytes()
pytestmark = pytest.mark.skipif(os.name != 'nt' or not shutil.which('powershell'), reason='Windows PowerShell 시험')


def version(tag, inject=''):
    """정상 프로그램에 표시를 붙인 새 버전. inject는 -SelfTest 이후에 실행된다."""
    marker = b'if ($SelfTest) { exit 77 }'
    assert AGENT.count(marker) == 1
    return AGENT.replace(marker, marker + b'\n' + inject.encode()) + f'\n# {tag}\n'.encode()


class Site:
    def __init__(self, root):
        self.remote = AGENT
        self.remote_status = 200
        self.ingest_status = 200
        self.received = []
        site = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, status, body):
                self.send_response(status)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                self.reply(site.remote_status, site.remote)

            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                if site.ingest_status == 200:
                    site.received.append(body)
                self.reply(site.ingest_status, b'{"status":"STORED"}')

        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.url = f'http://127.0.0.1:{self.server.server_port}'
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.watch = root / '출입 기록'
        self.home = root / "설치 (폴더)'"
        self.watch.mkdir()
        self.home.mkdir()
        self.current = self.home / 'site_attendance_agent.ps1'
        self.current.write_bytes(AGENT)
        shutil.copyfile(REPO / 'site_attendance_updater.ps1', self.home / 'site_attendance_updater.ps1')
        (self.home / 'site_token.txt').write_text('local-test-token', encoding='utf-8')
        write_config(self.home, WatchDir=str(self.watch), ServerUrl=self.url)

    def run(self, *args, expected=0):
        result = subprocess.run(
            ['powershell', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
             str(self.home / 'site_attendance_updater.ps1'), '-SourceUrl', self.url + '/agent.ps1', *args],
            cwd=r'C:\Windows', capture_output=True, timeout=180)
        assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)

    def record(self, text):
        (self.watch / f'{text}.csv').write_bytes(text.encode())

    def log(self):
        path = self.home / 'site_attendance_update.log'
        return path.read_text(encoding='utf-8-sig') if path.exists() else ''


def write_config(folder, **values):
    text = ''.join(base64.b64encode(k.encode()).decode() + '\t' + base64.b64encode(v.encode()).decode() + '\n' for k, v in values.items())
    (folder / 'site_attendance_agent.config').write_text(text, encoding='utf-8-sig')


@pytest.fixture
def site(tmp_path):
    site = Site(tmp_path)
    yield site
    site.server.shutdown()
    site.server.server_close()


def test_update_then_send_and_confirm(site):
    site.record('a')
    site.run()
    assert site.received == [b'a'] and site.current.read_bytes() == AGENT
    site.remote = version('v2')
    site.record('b')
    site.run()
    assert site.current.read_bytes() == site.remote
    assert (site.home / 'site_attendance_agent.previous.ps1').read_bytes() == AGENT
    assert site.received == [b'a', b'b']
    assert site.log().count('전송 성공을 확인') == 2
    # 설정과 토큰은 업데이트해도 그대로다.
    assert (site.home / 'site_token.txt').read_text(encoding='utf-8') == 'local-test-token'


@pytest.mark.parametrize('body', [b'', AGENT[:len(AGENT) // 2], b'<html>blocked</html>', b'exit 0'])
def test_broken_download_is_rejected_once(site, body):
    site.remote = body
    site.record('a')
    site.run()
    site.run()
    assert site.current.read_bytes() == AGENT and site.received == [b'a']
    assert site.log().count('시작 시험 실패') == 1


def test_github_unreachable_keeps_sending(site):
    site.remote_status = 503
    site.record('a')
    site.run()
    assert site.received == [b'a'] and site.current.read_bytes() == AGENT


def test_failing_version_is_rolled_back_without_losing_records(site):
    site.record('a')
    site.run()
    bad = site.remote = version('bad', 'exit 2')
    for i, text in enumerate(['b', 'c', 'd'], 1):
        site.record(text)
        site.run()
        assert site.received[-1] == text.encode()
        assert site.current.read_bytes() == (AGENT if i == 3 else bad)
    site.run()
    assert site.current.read_bytes() == AGENT
    # 고친 버전이 올라오면 다시 업데이트한다.
    site.remote = version('fixed')
    site.record('e')
    site.run()
    assert site.current.read_bytes() == site.remote and site.received[-1] == b'e'


def test_unconfirmed_version_does_not_replace_last_good(site):
    site.record('a')
    site.run()
    site.remote = version('bad1', 'exit 2')
    site.run()
    site.remote = version('bad2', 'exit 2')
    site.record('b')
    site.run()
    assert (site.home / 'site_attendance_agent.previous.ps1').read_bytes() == AGENT
    assert site.received[-1] == b'b'


def test_server_outage_does_not_roll_back(site):
    site.record('a')
    site.run()
    site.remote = version('v2')
    site.ingest_status = 500
    site.record('b')
    for _ in range(4):
        site.run(expected=1)
    assert site.current.read_bytes() == site.remote
    site.ingest_status = 200
    site.run()
    assert site.received[-1] == b'b' and '되돌렸습니다' not in site.log()


def test_hanging_version_is_stopped(site):
    site.record('a')
    site.run()
    site.remote = version('hang', 'Start-Sleep -Seconds 600')
    site.record('b')
    site.run('-TimeoutMinutes', '1')
    assert site.received[-1] == b'b' and '끝나지 않아 중지' in site.log()


def test_installed_agent_ignores_user_writable_programdata_config(site, tmp_path, monkeypatch):
    import hashlib
    root = tmp_path / 'programdata'
    key = hashlib.sha256(str(site.home).lower().encode()).hexdigest().upper()[:16]
    (root / key).mkdir(parents=True)
    write_config(root / key, WatchDir=str(site.watch), ServerUrl='http://127.0.0.1:1')
    monkeypatch.setenv('EMAXSOL_SITE_ATTENDANCE_DATA_ROOT', str(root))
    site.record('a')
    site.run()
    assert site.received == [b'a']


def test_check_only_changes_nothing(site):
    site.remote = version('v2')
    before = {p.name: p.read_bytes() for p in site.home.iterdir()}
    site.run('-CheckOnly')
    site.remote_status = 503
    site.run('-CheckOnly', expected=2)
    assert {p.name: p.read_bytes() for p in site.home.iterdir()} == before


def test_install_copies_program_to_protected_folder(site, tmp_path):
    """관리자 확인, 토큰 ACL, 작업 등록만 대체하고 나머지 설치 과정을 실제로 실행한다."""
    source = tmp_path / '내려받은 파일'
    source.mkdir()
    text = AGENT.decode('utf-8-sig')
    for old, new in [
        ('if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))', 'if ($false)'),
        # Windows가 ProgramFiles 환경 변수를 되돌리므로 시험 사본에서 설치 위치만 바꾼다.
        ('$env:ProgramFiles', "'" + str(tmp_path / 'pf') + "'"),
        ('$mutex = $null\n', 'function Protect-Token { }\nfunction Register-AgentTask { }\n$mutex = $null\n'),
    ]:
        text = text.replace('\r\n', '\n')
        assert text.count(old) == 1
        text = text.replace(old, new)
    (source / 'site_attendance_agent.ps1').write_text(text, encoding='utf-8-sig')
    updater = (REPO / 'site_attendance_updater.ps1').read_text(encoding='utf-8-sig')
    official = 'https://raw.githubusercontent.com/emaxsol-team/site-attendance-agent/main/site_attendance_agent.ps1'
    assert updater.count(official) == 1
    (source / 'site_attendance_updater.ps1').write_text(updater.replace(official, site.url + '/agent.ps1'), encoding='utf-8-sig')
    site.record('a')
    result = subprocess.run(
        ['powershell', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', str(source / 'site_attendance_agent.ps1'),
         '-Install', '-WatchDir', str(site.watch), '-ServerUrl', site.url, '-Token', 'local-test-token'],
        capture_output=True, timeout=120)
    assert result.returncode == 0, (result.stdout, result.stderr)
    home = tmp_path / 'pf' / 'EMAXSOL' / 'site_attendance'
    assert {'site_attendance_agent.ps1', 'site_attendance_updater.ps1', 'site_attendance_agent.config', 'site_token.txt'} <= {p.name for p in home.iterdir()}
    assert site.received == [b'a']
    assert {p.name for p in source.iterdir()} == {'site_attendance_agent.ps1', 'site_attendance_updater.ps1'}
    # 설치본을 예약 작업처럼 인자 없이 실행한다.
    site.record('b')
    result = subprocess.run(['powershell', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', str(home / 'site_attendance_updater.ps1')],
                            capture_output=True, timeout=120)
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert site.received == [b'a', b'b']
    assert (home / 'site_attendance_agent.ps1').read_bytes() == AGENT


@pytest.mark.parametrize('script, args, code', [
    ('site_attendance_agent.ps1', ['-SelfTest'], 77),
    ('site_attendance_agent.ps1', ['-Install', '-WhatIf'], 0),
])
def test_open_stdin_does_not_block_start(script, args, code):
    process = subprocess.Popen(['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(REPO / script), *args],
                               stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        assert process.wait(timeout=30) == code
    finally:
        process.kill()
        process.stdin.close()
