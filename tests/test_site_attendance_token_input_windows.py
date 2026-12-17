"""설치 때 토큰 입력을 실제 콘솔 창에 키를 보내 확인한다(클립보드 읽기만 대체)."""
import os
from pathlib import Path
import subprocess
import sys

import pytest

REPO = Path(__file__).resolve().parents[1]
TOKEN = 'site_example_' + 'aB3-_' * 8

# pytest의 콘솔을 건드리지 않도록 별도 프로세스가 새 콘솔을 가지고, 그 콘솔에 키를 넣고 화면을 읽는다.
DRIVER = r'''
import ctypes, subprocess, sys, time
from ctypes import wintypes as w
k = ctypes.WinDLL('kernel32', use_last_error=True)
class Key(ctypes.Structure):
    _fields_ = [('down', w.BOOL), ('repeat', w.WORD), ('vk', w.WORD), ('scan', w.WORD), ('char', w.WCHAR), ('state', w.DWORD)]
class Record(ctypes.Structure):
    _fields_ = [('type', w.WORD), ('key', Key)]
k.CreateFileW.restype = w.HANDLE
k.CreateFileW.argtypes = [w.LPCWSTR, w.DWORD, w.DWORD, w.LPVOID, w.DWORD, w.DWORD, w.HANDLE]
k.WriteConsoleInputW.argtypes = [w.HANDLE, ctypes.POINTER(Record), w.DWORD, ctypes.POINTER(w.DWORD)]
k.ReadConsoleOutputCharacterW.argtypes = [w.HANDLE, w.LPWSTR, w.DWORD, w.DWORD, ctypes.POINTER(w.DWORD)]
conin = k.CreateFileW('CONIN$', 0xC0000000, 3, None, 3, 0, None)
conout = k.CreateFileW('CONOUT$', 0xC0000000, 3, None, 3, 0, None)
script, keys, screen = sys.argv[1], sys.argv[2].encode().decode('unicode_escape'), sys.argv[3]
def read():
    buffer, count = ctypes.create_unicode_buffer(8001), w.DWORD()
    k.ReadConsoleOutputCharacterW(conout, buffer, 8000, 0, ctypes.byref(count))
    return buffer.value
con_in, con_out = open('CONIN$'), open('CONOUT$', 'w')
process = subprocess.Popen(['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script],
                           stdin=con_in, stdout=con_out, stderr=con_out)
deadline = time.time() + 40
while 'Ctrl+V' not in read() and time.time() < deadline:
    time.sleep(0.1)
for char in keys:
    vk = {'\r': 13, '\b': 8, '\x16': 0x56}.get(char, 0)
    for down in (True, False):
        record = Record(1, Key(down, 1, vk, 0, char, 8 if char == '\x16' else 0))
        assert k.WriteConsoleInputW(conin, ctypes.byref(record), 1, ctypes.byref(w.DWORD()))
try:
    code = process.wait(40)
except subprocess.TimeoutExpired:
    process.kill()
    code = 99
open(screen, 'w', encoding='utf-8').write(read())
sys.exit(code)
'''


@pytest.mark.parametrize('keys, clipboard, stars', [
    ('\x16\r', TOKEN, [len(TOKEN)]),                        # Ctrl+V
    ('\x16\r', f' {TOKEN}\r\n', [len(TOKEN)]),              # 앞뒤 공백·줄바꿈까지 복사
    (TOKEN + '\r', '', [len(TOKEN)]),                       # 마우스 오른쪽 클릭(글자가 하나씩 들어온다)
    (TOKEN + 'x\b\r', '', [len(TOKEN)]),                    # 지우기
    ('abc\r' + TOKEN + '\r', '', [3, len(TOKEN)]),          # 짧으면 다시 묻는다
], ids=['ctrl-v', 'ctrl-v-whitespace', 'right-click', 'backspace', 'too-short'])
def test_token_input_shows_one_star_per_character(tmp_path, keys, clipboard, stars):
    source = (REPO / 'site_attendance_agent.ps1').read_text(encoding='utf-8-sig')
    function = source[source.index('function Read-Token {'):source.index('function Task-Plan {')]
    result = tmp_path / 'token.txt'
    script = tmp_path / 'input.ps1'
    clip = clipboard.replace('\r', '`r').replace('\n', '`n')
    script.write_text(
        f'$ErrorActionPreference = "Stop"\n$minTokenLength = 20\nfunction Get-ClipboardText {{ return "{clip}" }}\n{function}\n'
        f"[IO.File]::WriteAllText('{result}', (Read-Token))\n", encoding='utf-8-sig')
    driver, screen = tmp_path / 'driver.py', tmp_path / 'screen.txt'
    driver.write_text(DRIVER, encoding='utf-8')
    startup = subprocess.STARTUPINFO()
    startup.dwFlags, startup.wShowWindow = subprocess.STARTF_USESHOWWINDOW, 0
    done = subprocess.run([sys.executable, str(driver), str(script), keys.encode('unicode_escape').decode(), str(screen)],
                          creationflags=subprocess.CREATE_NEW_CONSOLE, startupinfo=startup, timeout=100, env=os.environ.copy())
    shown = screen.read_text(encoding='utf-8') if screen.exists() else ''
    assert done.returncode == 0, shown
    assert result.read_text(encoding='utf-8') == TOKEN
    assert [len(run) for run in shown.replace('*가', '').split() if set(run) == {'*'}] == stars
    assert TOKEN not in shown
