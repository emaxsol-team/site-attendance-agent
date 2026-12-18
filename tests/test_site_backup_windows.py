import base64
import json
from pathlib import Path
import subprocess

REPO = Path(__file__).resolve().parents[1]
SCRIPT = REPO / 'site_backup.ps1'


def _text(data):
    try:
        return data.decode('utf-8')
    except UnicodeDecodeError:
        return data.decode('cp949', errors='replace')


def run_backup(config_dir):
    result = subprocess.run(
        ['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', str(SCRIPT), '-ConfigDir', str(config_dir)],
        cwd=r'C:\Windows', capture_output=True, timeout=120)
    return result.returncode, (config_dir / 'site_backup.log').read_text(encoding='utf-8-sig')


def ps(command):
    encoded = base64.b64encode(command.encode('utf-16le')).decode()
    result = subprocess.run(['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', encoded],
                            capture_output=True, timeout=120)
    assert result.returncode == 0, _text(result.stdout) + _text(result.stderr)
    return _text(result.stdout)


def literal(path):
    return "'" + str(path).replace("'", "''") + "'"


def write_config(config_dir, source, destination):
    config_dir.mkdir()
    # 계정이 없으면 현재 권한으로 복사한다(NAS 연결 없이 복사 동작만 시험).
    config = dict(Source=str(source), Destination=str(destination), User='', Password='')
    (config_dir / 'site_backup.config.json').write_text(json.dumps(config, ensure_ascii=False), encoding='utf-8-sig')


def test_copies_new_and_changed_files_and_keeps_deleted_ones(tmp_path):
    source = tmp_path / '출입 기록'
    (source / '2026-12').mkdir(parents=True)
    (source / 'a.csv').write_bytes(b'20261218,090000,1,kim,1\n')
    (source / '2026-12' / 'b.csv').write_bytes(b'20261218,180000,1,lee,4\n')
    destination = tmp_path / 'nas' / '순천공장'
    config_dir = tmp_path / 'config'
    write_config(config_dir, source, destination)

    code, log = run_backup(config_dir)
    assert code == 0, log
    assert '새 파일 또는 바뀐 파일 복사함' in log
    assert (destination / 'a.csv').read_bytes() == b'20261218,090000,1,kim,1\n'
    assert (destination / '2026-12' / 'b.csv').exists()

    code, log = run_backup(config_dir)
    assert code == 0, log
    assert log.strip().splitlines()[-1].split(' ', 2)[2].startswith('완료: 바뀐 파일 없음')

    (source / 'a.csv').write_bytes(b'20261218,090000,1,kim,1\n20261218,120000,1,kim,4\n')
    (source / '2026-12' / 'b.csv').unlink()
    code, log = run_backup(config_dir)
    assert code == 0, log
    assert (destination / 'a.csv').read_bytes().count(b'\n') == 2
    # 지점에서 지운 파일도 NAS 백업에는 남아야 한다.
    assert (destination / '2026-12' / 'b.csv').exists()


def test_stops_when_records_folder_is_missing(tmp_path):
    config_dir = tmp_path / 'config'
    write_config(config_dir, tmp_path / 'missing', tmp_path / 'nas')
    code, log = run_backup(config_dir)
    assert code == 2
    assert '중단: 출입기록 폴더가 없습니다' in log
    assert not (tmp_path / 'nas').exists()


def test_helpers():
    output = ps(f'''
. {literal(SCRIPT)}
Get-ShareRoot '\\\\192.168.0.10\\출입기록백업\\순천공장'
Get-ShareRoot '\\\\nas\\share'
try {{ Get-ShareRoot 'C:\\backup' }} catch {{ 'bad-unc' }}
try {{ Test-SourceFolder 'C:\\' }} catch {{ 'bad-root' }}
try {{ Test-SourceFolder 'relative' }} catch {{ 'bad-relative' }}
$secret = Protect-Secret 'p@ss word 한글'
if ($secret -match 'p@ss') {{ 'plain' }}
Unprotect-Secret $secret
''')
    assert output.splitlines() == [
        '\\\\192.168.0.10\\출입기록백업', '\\\\nas\\share', 'bad-unc', 'bad-root', 'bad-relative', 'p@ss word 한글']


def test_branch_is_chosen_from_existing_folders(tmp_path):
    base = tmp_path / '지점별 근태'
    for name in ['정읍', '순천', '대전', '.숨김']:
        (base / name).mkdir(parents=True)
    (base / '메모.txt').write_text('x', encoding='utf-8')
    empty = tmp_path / '빈 폴더'
    empty.mkdir()
    output = ps(f'''
. {literal(SCRIPT)}
$names = Get-BranchFolders {literal(base)}
$names -join ','
# 잘못된 번호, 확인 거절, 다시 선택 후 확인 순서로 답한다.
$answers = New-Object System.Collections.Queue
foreach ($a in @('9', 'abc', '3', 'n', '2', 'y')) {{ $answers.Enqueue($a) }}
Select-Branch $names {{ param($text) $answers.Dequeue() }}
"left=$($answers.Count)"
try {{ Get-BranchFolders {literal(empty)} }} catch {{ 'no-branch' }}
try {{ Get-BranchFolders {literal(tmp_path / 'missing')} }} catch {{ 'no-base' }}
''')
    lines = [line for line in output.splitlines() if line and '번호' not in line and '선택' not in line and ')' not in line]
    assert lines == ['대전,순천,정읍', '순천', 'left=0', 'no-branch', 'no-base']
