#!/bin/bash
# A new worktree of a generated project, v0.64.14 and the commit below this branch's own one, the same machine, one after
# the other. A first look at whether the project and the disk limit fit the question. Part 1: slowed-down disk. Part 2: no limit.
set -uo pipefail
before=$(git rev-parse HEAD^)
[ "$PART" = 2 ] && PART=5
W=/mnt/cmp
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/cmp
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -h $W | tail -1; nproc; free -m | sed -n 2p
build() { # name, commit
  git worktree add -q --detach "$W/src" "$2" && (cd "$W/src" && git log -1 --format="$1: %h %s" && go build -o "$W/gortex-$1" ./cmd/gortex) || { echo "RESULT BAD build of $1"; exit 1; }
  git worktree remove --force "$W/src"
}
build old v0.64.14; build before "$before"; go clean -cache
# The daemon runs in a control group of its own, whose writes to this disk are limited for the worktree step.
G=/sys/fs/cgroup/slowdisk
echo '+io +memory' | sudo tee /sys/fs/cgroup/cgroup.subtree_control > /dev/null
sudo mkdir -p $G; grep -q io $G/cgroup.controllers || { echo "RESULT BAD no limit for the disk on this machine"; exit 1; }
disk=$(readlink -f "/sys/dev/block/$(findmnt -no MAJ:MIN -T $W)"); [ -e "$disk/partition" ] && disk=$(dirname "$disk")
dev=$(cat "$disk/dev") || { echo "RESULT BAD the disk of $W was not found"; exit 1; }
# Little unwritten data in memory, so that a writer feels the disk soon.
sudo sysctl -q vm.dirty_bytes=33554432 vm.dirty_background_bytes=16777216
echo "disk $(basename "$disk") ($dev)"
speed() { bash -c "echo \$\$ | sudo tee $G/cgroup.procs > /dev/null; dd if=/dev/zero of=$W/speed bs=1M count=$1 conv=fdatasync 2>&1 | tail -1"; rm -f $W/speed; }
echo "speed without a limit: $(speed 1024)"
echo "$dev wbps=8388608" | sudo tee $G/io.max > /dev/null; echo "speed with a limit of 8 MiB/s: $(speed 96)"; echo "$dev wbps=max" | sudo tee $G/io.max > /dev/null
cat > $W/compare.py <<'PY'
import json, os, pathlib, queue, shutil, socket, statistics, struct, subprocess, sys, threading, time
P, QUIET = pathlib.Path, 20
GROUP, DEV = '/sys/fs/cgroup/slowdisk', sys.argv[3]
FOLDERS, FILES = 120, 50
def say(*a):
    print(*a, flush=True)
def disk(limit):
    subprocess.run(['sudo', 'tee', f'{GROUP}/io.max'], input=f'{DEV} wbps={limit}', text=True, stdout=subprocess.DEVNULL, check=True)
class Session:
    """One agent: its own `gortex mcp` process, started in its checkout."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'compare', 'version': '1'}}, 300)
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)

    def send(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def rpc(self, method, params, limit):
        self.n += 1
        start = time.perf_counter()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, limit - (time.perf_counter() - start)))
            except queue.Empty:
                return {'error': {'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return m

    def finds(self, name):
        m = self.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': name, 'output': {'format': 'json'}}, '_meta': {'cwd': self.cwd}}, 90)
        return 'result' in m and not m['result'].get('isError') and name in json.dumps(m['result'])

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary, name):
        self.root, self.binary, self.name = root, binary, name
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[advice]\n\tdetachedHead = false\n')
        self.store, self.out = root / 'store.sqlite', open(root / f'{name}.txt', 'a')
        self.log, self.rss, self.calls, self.logs = 0, 0, [], []
        start = time.time()
        self.p = subprocess.Popen(['bash', '-c', f'echo $$ | sudo tee {GROUP}/cgroup.procs > /dev/null; exec "$0" "$@"', binary, 'daemon', 'start', '--backend-path', str(self.store)], cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        threading.Thread(target=self.watch, daemon=True).start()
        while self.control('status') is None:
            if time.time() - start > 3600 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.2)
        self.answers = time.time() - start

    def fail(self, why):
        say(f'RESULT BAD {self.name}: {why}', '\n'.join((self.root / f'{self.name}.txt').read_text(errors='replace').split('\n')[-15:]))
        os._exit(1)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(120)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'compare'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def watch(self):
        """Once a second: committed size of the write-ahead log, memory. Every fifth time: how long `status` takes."""
        i = 0
        while self.p.poll() is None:
            try:
                with open(f'{self.store}-shm', 'rb') as h:
                    head = h.read(20)
                pages, page = struct.unpack('=I', head[16:20])[0], struct.unpack('=H', head[14:16])[0]
                self.logs.append((time.time(), pages * ((page if page != 1 else 65536) + 24)))
                self.log = max(self.log, self.logs[-1][1])
            except (OSError, struct.error):
                pass
            try:
                self.rss = max(self.rss, int(next(x for x in open(f'/proc/{self.p.pid}/status') if x.startswith('VmRSS')).split()[1]) >> 10)
            except (OSError, StopIteration):
                pass
            i += 1
            if i % 5 == 0:
                threading.Thread(target=self.ask, daemon=True).start()
            time.sleep(1)

    def ask(self):
        start = time.perf_counter()
        answered = self.control('status') is not None
        self.calls.append((time.perf_counter() - start, answered))

    def written(self):
        try:
            return int(next(x for x in open(f'/proc/{self.p.pid}/io') if x.startswith('write_bytes')).split()[1])
        except (OSError, StopIteration):
            return 0

    def busy(self):
        pid, ticks, children = self.p.pid, 0, False
        for x in filter(str.isdigit, os.listdir('/proc')):
            try:
                f = open(f'/proc/{x}/stat').read().rsplit(')', 1)[1].split()
            except OSError:
                continue
            if int(x) == pid:
                ticks = int(f[11]) + int(f[12])
            children = children or (int(f[1]) == pid and f[0] != 'Z')
        return ticks / os.sysconf('SC_CLK_TCK'), children

    def begin(self):
        self.log, self.rss, self.calls, self.w0, self.t0 = 0, 0, [], self.written(), time.time()

    def end(self, what, limit=3600):
        """Waits until everything is indexed and the daemon has rested for a while, then prints one line."""
        rested = time.time()
        used, _ = self.busy()
        late = True
        while time.time() - self.t0 < limit and self.p.poll() is None:
            time.sleep(3)
            before, (used, children) = used, self.busy()
            probe = self.control('probe') or {}
            if used - before > .6 or children or not (probe.get('ready') and probe.get('enriched')):
                rested = time.time()
            if time.time() - rested > QUIET:
                late = False
                break
        calls = sorted(s for s, _ in self.calls)
        text = f'ready after {rested - self.t0:.0f} s' if not late else f'NOT READY after {limit} s'
        say(f'RESULT {self.name}, {what}: {text}; log up to {self.log >> 20} MiB; memory up to {self.rss} MiB; written {(self.written() - self.w0) / 2**30:.1f} GiB; '
            f'store {self.store.stat().st_size >> 20} MiB; status {len(calls)} calls, median {calls[len(calls) // 2] if calls else 0:.3f} s, longest {calls[-1] if calls else 0:.3f} s, '
            f'{sum(not a for _, a in self.calls)} without answer')
        if self.p.poll() is not None:
            self.fail('the daemon ended')

    def git(self, cwd, *a):
        subprocess.run(['git', *a], cwd=cwd, env=self.env, check=True, capture_output=True)

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(600)
        except subprocess.TimeoutExpired:
            self.p.kill()


def source(folder, file, branch):
    """One module: a class whose methods call other modules, and some functions. The branch changes and adds some."""
    uses = [((folder * 7 + file * 3 + k * 11) % FOLDERS, (file * 5 + k * 17) % FILES) for k in range(5)]
    uses = [u for u in dict.fromkeys(uses) if u != (folder, file)]
    out = [f"import {{ Service{a}x{b}, make{a}x{b} }} from '../part{a}/module{b}';" for a, b in uses]
    me = f'{folder}x{file}'
    out += ['', f'export interface Options{me} {{ name: string; size: number; next?: Options{me}; }}', '', f'export class Service{me} {{', f'  private readonly items: Options{me}[] = [];']
    for k in range(9):
        a, b = uses[k % len(uses)]
        out += [f'  method{k}(input: Options{me}, count = {k}): number {{', f'    const other = new Service{a}x{b}();',
                f'    if (count > {k + (3 if branch else 1)}) {{', f'      return other.method{(k + 1) % 9}(make{a}x{b}(input.name), count - 1) + this.method{(k + 2) % 9}(input, count - 1);', '    }',
                '    this.items.push(input);', f'    return this.items.length + input.size * {k + 2};', '  }']
    out += ['}', '', f'export function make{me}(name: string): Options{me} {{', '  return { name, size: name.length };', '}']
    if branch:
        out += ['', f'export function onlyOnBranch{me}(): number {{', f"  return new Service{me}().method0(make{me}('branch'));", '}']
    return '\n'.join(out) + '\n'
def write(root, branch):
    for a in range(FOLDERS):
        (root / f'src/part{a}').mkdir(parents=True, exist_ok=True)
        for b in range(FILES):
            if not branch or b % 5 < 2:
                (root / f'src/part{a}/module{b}.ts').write_text(source(a, b, branch))
def events(root, since):
    rows, seen = [], set()
    for f in (root / 'daemon.txt', root / 'daemon.log'):
        if not f.exists():
            continue
        for line in open(f, errors='replace'):
            if line in seen or not line.startswith('{'):
                continue
            seen.add(line)
            try:
                j = json.loads(line)
            except ValueError:
                continue
            if isinstance(j.get('ts'), (int, float)) and j['ts'] >= since:
                rows.append(j)
    return sorted(rows, key=lambda j: j['ts'])
class Tail:
    """When a message appeared in the log; reads only what is new since the last look."""
    def __init__(self, root):
        self.at = {root / 'daemon.txt': 0, root / 'daemon.log': 0}
    def find(self, words, since):
        for f, start in self.at.items():
            if not f.exists():
                continue
            with open(f, 'rb') as h:
                h.seek(start)
                new = h.read()
            new = new[:new.rfind(b'\n') + 1]
            self.at[f] = start + len(new)
            for line in new.split(b'\n'):
                if words in line and line.startswith(b'{') and json.loads(line)['ts'] >= since:
                    return json.loads(line)['ts'] - since
        return None
KEEP = ('initial committed base copy', 'claimed dedicated base source plan', 'checkout coordinator: commit layer', 'indexer: sparse generation closure', 'daemon: committed base published')
part, W = sys.argv[1], P(sys.argv[2])
NAMES = {'old': 'v0.64.14', 'before': 'the new version', 'fix': 'with the change'}
ORDER = {'1': ['old', 'before'], '2': ['before', 'old'], '3': ['old', 'before'], '4': ['old', 'before'],
         '5': ['old', 'before', 'before', 'old']}[part]
trees, main_save, slow = 2 if part == '3' else 1, part == '4', part != '5'
say({'1': 'one new worktree', '2': 'one new worktree, opposite order', '3': 'two new worktrees with constant saves',
     '4': 'one new worktree, one save in the main checkout after two minutes', '5': 'one new worktree, no disk limit'}[part])
results, limit = {v: [] for v in ORDER}, None
def one(version):
    global limit
    name, root = NAMES[version], W / 'run'
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir()
    repo = root / 'project'
    repo.mkdir()
    disk('max')
    d = Daemon(root, str(W / f'gortex-{version}'), 'daemon')
    d.git(repo, 'init', '-q', '-b', 'main')
    write(repo, False)
    (repo / 'package.json').write_text('{"name": "project", "version": "1.0.0"}\n')
    d.git(repo, 'add', '-A'); d.git(repo, 'commit', '-q', '-m', 'first')
    d.git(repo, 'checkout', '-q', '-b', 'other'); write(repo, True)
    d.git(repo, 'add', '-A'); d.git(repo, 'commit', '-q', '-m', 'other'); d.git(repo, 'checkout', '-q', 'main')
    d.begin()
    if subprocess.run([d.binary, 'track', '--loading-wait', '60m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
        d.fail('the project could not be tracked')
    d.end(f'{name}, first index')
    size = d.store.stat().st_size
    if limit is None:
        limit = max(1 << 20, size // 150)
    say(f'  the disk takes {limit / 2**20:.1f} MiB/s from here on; the store has {size >> 20} MiB' if slow else f'  no disk limit; the store has {size >> 20} MiB')
    if slow:
        disk(limit)
    d.begin()
    since = d.t0
    sessions, answered, published, stop = [], [None] * trees, None, threading.Event()
    for i in range(trees):
        d.git(repo, 'worktree', 'add', '-q', '-b', f'work{i}', str(root / f'tree{i}'), 'other')
    if trees > 1:
        def save():
            n = 0
            while not stop.wait(1.5):
                n += 1
                f = root / f'tree{n % trees}/src/part{n % 7}/module{n % 3}.ts'
                f.write_text(f.read_text() + f'export function saved{n}(): number {{ return {n}; }}\n')
        threading.Thread(target=save, daemon=True).start()
    if main_save:
        def save_main():
            if stop.wait(max(0, since + 120 - time.time())):
                say('  the save in the main checkout came too late: both were finished before')
                return
            f = repo / 'src/part1/module1.ts'
            f.write_text(f.read_text() + 'export function savedInMain(): number { return 1; }\n')
            say(f'{time.time() - since:8.1f}  one file saved in the main checkout')
        threading.Thread(target=save_main, daemon=True).start()
    for i in range(trees):
        sessions.append(Session(d, root / f'tree{i}'))
    tail = Tail(root)
    while time.time() - since < 2400 and d.p.poll() is None:
        for i, s in enumerate(sessions):
            if s.finds('onlyOnBranch3x1') and answered[i] is None:
                answered[i] = time.time() - since
        published = published or tail.find(b'daemon: committed base published', since)
        if published and all(answered):
            break
        time.sleep(5 if all(answered) else 1)
    stop.set()
    written = (d.written() - d.w0) / 2**30
    log = events(root, since)
    for j in log:
        if j.get('msg', '').startswith(KEEP):
            rest = ' '.join(f'{k}={str(x)[:110]}' for k, x in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'repo', 'graph'))
            size = max((b for t, b in d.logs if j['ts'] - 1.5 <= t <= j['ts'] + 1.5), default=None)
            say(f'{j["ts"] - since:8.1f}  {j["msg"]}  {rest[:420]}' + ('' if size is None else f'  [log {size / 2**20:.0f} MiB]'))
    copies = sum(j.get('msg') == 'claimed dedicated base source plan' and j.get('route') == 'copy_generation_zero' for j in log)
    reads = sum(j.get('msg') == 'claimed dedicated base source plan' and j.get('route') == 'reparse_git_tree' for j in log)
    text = lambda x: 'not yet' if x is None else f'{x:.0f} s'
    say(f'RESULT {name}: worktree usable after {", ".join(map(text, answered))}; base published after {text(published)}; written {written:.1f} GiB; '
        f'copies started {copies}, read again {reads}; log up to {d.log >> 20} MiB; memory up to {d.rss} MiB')
    if d.p.poll() is not None:
        d.fail('the daemon ended')
    results[version].append((max(answered) if all(answered) else None, published, written))
    for s in sessions:
        s.close()
    disk('max')
    d.stop()
for version in ORDER:
    one(version)
def middle(version, i):
    got = [r[i] for r in results[version]]
    return None if None in got else statistics.median(got)
for i, what in enumerate(('worktree usable', 'base published')):
    old = middle('old', i)
    for version in [v for v in ('before', 'fix') if v in results]:
        new = middle(version, i)
        if None in (old, new):
            say(f'RULE {what}, {NAMES[version]}: no comparison, v0.64.14 {old}, this version {new}')
        else:
            say(f'RULE {what}, {NAMES[version]}: {new:.0f} s against {old:.0f} s, factor {new / old:.2f}: {"PASS" if new <= old * 1.1 else "FAIL"}')
PY
python3 $W/compare.py "$PART" "$W" "$dev"
