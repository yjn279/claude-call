#!/usr/bin/env python3
"""テスト用の claude セッションを、使い捨てのディレクトリで起動する（README の alias と同じ引数）。

使い方: test-session.py <停止ファイル>
起動できると「ready <ディレクトリ>」を出力する。停止ファイルができたら claude を終えてディレクトリを消す。
"""
import fcntl, os, pty, re, select, shutil, signal, struct, sys, tempfile, termios, time

config = os.path.expanduser('~/.config/claude-call')
args = ['claude', '--mcp-config', config + '/mcp.json', '--settings', config + '/settings.json',
        '--dangerously-load-development-channels', 'server:claude-call']
workdir = tempfile.mkdtemp(prefix='cc-e2e-')
pid, fd = pty.fork()
if pid == 0:
    os.chdir(workdir)
    os.execvp('claude', args)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 50, 160, 0, 0))
buf = b''


def pump(seconds):
    global buf
    end = time.time() + seconds
    while time.time() < end:
        ready, _, _ = select.select([fd], [], [], 0.3)
        if ready:
            try:
                buf += os.read(fd, 65536)
            except OSError:
                return


def text():
    return re.sub(r'\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07', '', buf.decode('utf8', 'ignore'))


def send(s):
    os.write(fd, s.encode())


pump(5)
if 'development' in text().lower():  # 開発用チャネルの確認ダイアログ
    send('1'); pump(1); send('\r'); pump(1)
pump(6)
if 'trust' in text().lower():  # フォルダーの信頼の確認
    send('\r'); pump(5)
print('ready', workdir, flush=True)
while not os.path.exists(sys.argv[1]):
    pump(1)
send('/exit'); pump(0.5); send('\r'); pump(4)
try:
    os.kill(pid, signal.SIGTERM)
except ProcessLookupError:
    pass
shutil.rmtree(workdir, ignore_errors=True)
