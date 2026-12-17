import base64
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading
import time
from urllib.parse import parse_qs, urlsplit

ROOT = None
REPO = Path(__file__).resolve().parents[1]
RECORDS = []
DELAY = 0
STATUS = 200
REPLY = 'STORED'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        assert urlsplit(self.path).path == '/api/site-attendance/ingest'
        assert self.headers['Authorization'] == 'Bearer local-test-token'
        body = self.rfile.read(int(self.headers['Content-Length']))
        RECORDS.append((parse_qs(urlsplit(self.path).query)['file_name'][0], body))
        time.sleep(DELAY)
        self.send_response(STATUS)
        self.end_headers()
        self.wfile.write(json.dumps(dict(status=REPLY, rows=1, new_punches=1)).encode())


def ps(command, check=True):
    encoded = base64.b64encode(command.encode('utf-16le')).decode()
    result = subprocess.run(['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', encoded], capture_output=True)
    if check:
        assert result.returncode == 0, result.stdout.decode(errors='replace') + result.stderr.decode(errors='replace')
    return result


def literal(path):
    return "'" + str(path).replace("'", "''") + "'"


def _text(data):
    # 한국어 Windows에서 파이프로 받은 PowerShell 출력은 cp949일 수 있다
    try:
        return data.decode('utf-8')
    except UnicodeDecodeError:
        return data.decode('cp949', errors='replace')


def run(folder, *args, expected=0, wait=True):
    env = os.environ.copy()
    env['EMAXSOL_SITE_ATTENDANCE_DATA_ROOT'] = str(ROOT / 'programdata')
    command = ['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(folder / 'site_attendance_agent.ps1'), '-ServerUrl', URL, *args]
    process = subprocess.Popen(command, cwd=r'C:\Windows', env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if not wait:
        return process
    out, err = process.communicate(timeout=90)
    assert process.returncode == expected, (process.returncode, out.decode(errors='replace'), err.decode(errors='replace'))
    return _text(out) + _text(err)


def make_folder(name):
    folder = ROOT / name
    folder.mkdir(parents=True)
    for file in ['site_attendance_agent.ps1', 'site_attendance_updater.ps1', 'site_attendance_install.bat', 'site_attendance_uninstall.bat']:
        shutil.copyfile(REPO / file, folder / file)
    (folder / 'site_token.txt').write_text('local-test-token', encoding='utf-8')
    return folder


def run_checks():
    global URL, DELAY, STATUS, REPLY
    ROOT.mkdir(parents=True, exist_ok=True)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    URL = f'http://127.0.0.1:{server.server_port}'
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    results = []
    try:
        folder = make_folder("한글 공장 (시험)'폴더")
        (folder / '출입.csv').write_bytes(b'id,time\n1,08:00\n')
        run(folder)
        assert len(RECORDS) == 1 and RECORDS[-1][0] == '출입.csv'
        run(folder)
        assert len(RECORDS) == 1
        (folder / '출입.csv').write_bytes(b'id,time\n1,09:00\n')
        run(folder)
        assert len(RECORDS) == 2
        results.append('특수문자 경로/다른 CWD/기본 폴더/해시 중복 방지/수정 재전송')

        (folder / 'site_attendance_agent.log').write_bytes(b'x' * (1024 * 1024))
        run(folder)
        assert (folder / 'site_attendance_agent.log.1').exists()
        results.append('로그 1MiB 회전')

        # 잠긴 파일은 실패 코드 없이 건너뛰고 해제 후 다시 보낸다.
        locked = folder / 'locked.csv'
        locked.write_bytes(b'locked')
        lock_cmd = f"$s=[IO.File]::Open({literal(locked)},'Open','ReadWrite','None'); [IO.File]::WriteAllText({literal(ROOT / 'lock.ready')},'ready'); Start-Sleep -Seconds 20; $s.Dispose()"
        encoded = base64.b64encode(lock_cmd.encode('utf-16le')).decode()
        locker = subprocess.Popen(['powershell', '-NoProfile', '-EncodedCommand', encoded])
        try:
            deadline = time.monotonic() + 10
            while not (ROOT / 'lock.ready').exists():
                assert time.monotonic() < deadline
                time.sleep(.05)
            before = len(RECORDS)
            run(folder)
            assert len(RECORDS) == before
        finally:
            locker.terminate()
            locker.wait()
        run(folder)
        assert RECORDS[-1][0] == 'locked.csv'
        results.append('잠금 파일 건너뜀/해제 후 재시도')

        child = folder / '2026-12-11'
        child.mkdir()
        (child / '출입.csv').write_bytes(b'child')
        run(folder, '-Recurse')
        before = len(RECORDS)
        run(folder, '-Recurse')
        assert len(RECORDS) == before and RECORDS[-1][1] == b'child'
        results.append('Recurse 및 동일 파일명 상대 경로 상태')

        # Pattern=*여도 실행 파일/토큰/상태/로그는 제외한다.
        before = len(RECORDS)
        run(folder, '-Pattern', '*')
        assert len(RECORDS) == before
        custom = folder / 'secret.csv'
        custom.write_text('local-test-token')
        before = len(RECORDS)
        run(folder, '-TokenFile', str(custom), '-Pattern', '*')
        assert len(RECORDS) == before
        results.append('광범위 패턴과 CSV 확장자 토큰 명시 제외')
        custom.unlink()

        (folder / 'concurrent.csv').write_bytes(b'concurrent')
        DELAY = 3
        before = len(RECORDS)
        p1 = run(folder, wait=False)
        deadline = time.monotonic() + 15
        while len(RECORDS) == before:
            assert time.monotonic() < deadline
            time.sleep(.05)
        p2 = run(folder, wait=False)
        for process in [p1, p2]:
            out, err = process.communicate(timeout=30)
            assert process.returncode == 0, (out, err)
        assert len(RECORDS) == before + 1
        DELAY = 0
        results.append('동시 프로세스 mutex 중복 전송 방지')

        dry_folder = make_folder("설치 미리보기 (공장)'경로")
        before_files = set(dry_folder.iterdir())
        before = len(RECORDS)
        output = run(dry_folder, '-Install', '-WhatIf')
        assert str(dry_folder) in output and '-File "' in output
        assert set(dry_folder.iterdir()) == before_files and len(RECORDS) == before
        # 짧은 기본 배포 경로는 schtasks의 261자 제한 안에 들어간다.
        short = make_folder('short')
        output = run(short, '-Install', '-WhatIf', '-UseSchtasks')
        command = next(line.split(': ', 1)[1] for line in output.splitlines() if 'powershell.exe" -NoProfile' in line)
        assert len(command) <= 261
        # Windows가 ProgramFiles 환경 변수를 되돌리므로 시험 사본에서 설치 위치만 바꾼다.
        agent = short / 'site_attendance_agent.ps1'
        text = agent.read_text(encoding='utf-8-sig')
        assert text.count('$env:ProgramFiles') == 1
        agent.write_text(text.replace('$env:ProgramFiles', literal('C:\\' + 'x' * 200)), encoding='utf-8-sig')
        run(short, '-Install', '-WhatIf', '-UseSchtasks', expected=2)
        results.append('설치 WhatIf 무변경/특수문자 인용/schtasks 길이 검증')

        readonly = make_folder('readonly')
        (readonly / 'read.csv').write_bytes(b'readonly')
        acl_path = ROOT / 'acl.txt'
        ps(f"$p={literal(readonly)}; $a=[IO.Directory]::GetAccessControl($p); [IO.File]::WriteAllText({literal(acl_path)},$a.GetSecurityDescriptorSddlForm('Access')); $id=[Security.Principal.WindowsIdentity]::GetCurrent().User; $r=New-Object Security.AccessControl.FileSystemAccessRule($id,'WriteData,AppendData','Deny'); $a.AddAccessRule($r); [IO.Directory]::SetAccessControl($p,$a)")
        try:
            run(readonly)
            assert not (readonly / 'site_attendance_sent.state').exists()
            assert list((ROOT / 'programdata').glob('*/site_attendance_sent.state'))
        finally:
            ps(f"$a=New-Object Security.AccessControl.DirectorySecurity; $a.SetSecurityDescriptorSddlForm([IO.File]::ReadAllText({literal(acl_path)}),[Security.AccessControl.AccessControlSections]::Access); [IO.Directory]::SetAccessControl({literal(readonly)},$a)")
        results.append('실제 폴더 쓰기 거부 ACL/ProgramData 시험 루트 대체')

        # HTTP 실패는 상태에 남기지 않고 다음 실행에 재시도한다.
        failure = make_folder('failure')
        (failure / 'retry.csv').write_bytes(b'retry')
        STATUS = 500
        run(failure, expected=1)
        assert not (failure / 'site_attendance_sent.state').exists()
        STATUS = 200
        REPLY = 'UNCHANGED'
        run(failure)
        before = len(RECORDS)
        run(failure)
        assert len(RECORDS) == before
        results.append('HTTP 실패 종료 코드1/재시도/UNCHANGED 성공 응답')

        configured = make_folder('configured')
        incoming = configured / 'incoming'
        incoming.mkdir()
        (incoming / 'configured.csv').write_bytes(b'configured')
        values = {'WatchDir': str(incoming), 'ServerUrl': URL, 'Recurse': 'True', 'Days': '3'}
        config = ''.join(base64.b64encode(k.encode()).decode() + '\t' + base64.b64encode(v.encode()).decode() + '\n' for k, v in values.items())
        (configured / 'site_attendance_agent.config').write_text(config, encoding='utf-8-sig')
        process = subprocess.run(['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(configured / 'site_attendance_agent.ps1')], cwd=r'C:\Windows', capture_output=True, timeout=30)
        assert process.returncode == 0, (process.stdout, process.stderr)
        assert RECORDS[-1] == ('configured.csv', b'configured')
        results.append('예약 실행의 저장 설정 자동 로드')

        # 로그 경로가 쓰기 불가여도 정상 처리 및 종료 코드를 유지한다.
        run(configured, '-LogFile', str(configured / 'missing' / 'agent.log'))
        results.append('로그 쓰기 실패의 실행 지속')
        # 260자 초과 데이터 경로도 .NET 확장 경로로 읽는다.
        deep = folder
        for i in range(7):
            deep /= ('dated_' + str(i) + '_' + 'x' * 30)
        deep.mkdir(parents=True)
        (deep / 'deep.csv').write_bytes(b'deep')
        run(folder, '-Recurse')
        assert RECORDS[-1] == ('deep.csv', b'deep')
        results.append('260자 초과 하위 폴더 파일 전송')
    finally:
        server.shutdown()
        server.server_close()
        thread.join()
    report = dict(passed=results, uploads=len(RECORDS), scheduled_tasks_created=0, external_requests=0)
    (ROOT / 'results.json').write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
    print(json.dumps(report, ensure_ascii=False, indent=2))
    # 결과만 보존하고 토큰/테스트 데이터/ProgramData 대체 폴더를 정리한다.
    for child in ROOT.iterdir():
        if child.name not in {'results.json', 'fake_server_test.py'}:
            if child.is_dir():
                shutil.rmtree(child)
            else:
                child.unlink()


# 로컬 가짜 서버만 사용하며 예약 작업은 WhatIf로만 검증한다.
def test_windows_agent(tmp_path):
    import pytest
    global ROOT, RECORDS
    if os.name != 'nt' or not shutil.which('powershell'):
        pytest.skip('Windows PowerShell 시험')
    ROOT = tmp_path / 'agent_test'
    RECORDS = []
    run_checks()

def test_install_task_xml_without_registration(tmp_path):
    import pytest
    if os.name != 'nt' or not shutil.which('powershell'):
        pytest.skip('Windows PowerShell 시험')
    agent = REPO / 'site_attendance_agent.ps1'
    xml = tmp_path / 'task.xml'
    script_path = tmp_path / "한글 공장 (시험)'경로" / "site_attendance_updater.ps1"
    # schtasks 명령을 가로채 XML만 저장한다. 실제 작업은 등록하지 않는다.
    command = (
        "$ErrorActionPreference='Stop'; "
        f"$s=[IO.File]::ReadAllText({literal(agent)}); "
        "$a=$s.IndexOf('function Full-Path'); $b=$s.IndexOf('$mutex = $null'); "
        ". ([scriptblock]::Create($s.Substring($a,$b-$a))); "
        "$taskName='test-only'; $utf8=New-Object Text.UTF8Encoding($true); "
        f"$updaterPath={literal(script_path)}; "
        f"$configPath={literal(tmp_path / 'site_attendance_agent.config')}; "
        "$UseSchtasks=$false; $plan=Task-Plan; "
        "if ($plan.Arguments -ne ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"'+$updaterPath+'\"')) { throw 'bad quoting' }; "
        f"$capture={literal(xml)}; "
        "function schtasks.exe { $ix=[array]::IndexOf($args,'/XML'); Copy-Item -LiteralPath $args[$ix+1] -Destination $capture; $global:LASTEXITCODE=0 }; "
        "$plan.Modern=$false; Register-AgentTask $plan"
    )
    ps(command)
    import xml.etree.ElementTree as ET
    tree = ET.parse(xml)
    ns = {'t': 'http://schemas.microsoft.com/windows/2004/02/mit/task'}
    assert tree.findtext('.//t:Interval', namespaces=ns) == 'PT10M'
    assert tree.findtext('.//t:MultipleInstancesPolicy', namespaces=ns) == 'IgnoreNew'
    assert tree.findtext('.//t:StartWhenAvailable', namespaces=ns) == 'true'
    assert tree.findtext('.//t:UserId', namespaces=ns) == 'S-1-5-18'
    assert tree.findtext('.//t:Arguments', namespaces=ns).endswith('site_attendance_updater.ps1"')


def test_server_url_is_required_and_not_hardcoded(tmp_path):
    import pytest
    if os.name != 'nt' or not shutil.which('powershell'):
        pytest.skip('Windows PowerShell 시험')
    agent = tmp_path / 'site_attendance_agent.ps1'
    shutil.copyfile(REPO / 'site_attendance_agent.ps1', agent)
    shutil.copyfile(REPO / 'site_attendance_updater.ps1', tmp_path / 'site_attendance_updater.ps1')
    (tmp_path / 'site_token.txt').write_text('local-test-token', encoding='utf-8')
    env = dict(os.environ, EMAXSOL_SITE_ATTENDANCE_DATA_ROOT=str(tmp_path / 'programdata'))
    base = ['powershell', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', str(agent)]
    result = subprocess.run(base, env=env, capture_output=True, timeout=60)
    assert result.returncode == 2 and '서버 주소가 없습니다' in _text(result.stdout)
    result = subprocess.run(base + ['-Install', '-WhatIf'], env=env, capture_output=True, timeout=60)
    assert result.returncode == 0, _text(result.stdout)
