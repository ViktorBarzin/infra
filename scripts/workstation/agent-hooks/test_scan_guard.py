#!/usr/bin/env python3
"""Tests for scan-guard.py, the PreToolUse(Bash) guard against whole-disk scans.

Run: python3 test_scan_guard.py

The blocked cases are the shapes that ran on 2026-10-11, taken from that day's
transcripts: a subagent's `xargs grep` over every transcript at 07:14, and the
`find /` and `du` calls among the afternoon's ~80 sessions. The allowed cases
are what an agent does all day and must keep doing: greps inside a repo, reads
of one named transcript, and the same words inside quotes.
"""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("scan_guard", os.path.join(HERE, "scan-guard.py"))
scan_guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scan_guard)
check = scan_guard.check

# /tmp/devvm-disk/scan.sh of 2026-12-26, verbatim. 55 minutes in it was still
# under the first home and devvm-io-guard was clamping it; the installed hook
# allowed both the script's body and `bash /tmp/devvm-disk/scan.sh`.
SCAN_SH = """#!/bin/bash
# one child directory at a time so the IO guard can stop a single step
for h in /home/wizard /home/emo /home/ancamilea /home/ivanpetrov /home/persona /home/breakglass /var/lib /var/backups /var/log /opt /usr /root /srv /var/tmp; do
  for c in "$h"/* "$h"/.[!.]*; do
    [ -e "$c" ] || continue
    s=$(sudo -n du -sxm "$c" 2>/dev/null | cut -f1)
    echo "$s $c"
  done
done
echo DONE
"""

T = "/home/wizard/.claude/projects/-home-wizard-code/0279788c-224d-481c-bc6a-1b6b3728b926.jsonl"

BLOCKED_TRANSCRIPTS = [
    # 07:14 on 2026-10-11, verbatim apart from the patterns.
    "cd ~/.claude/projects; ls -t -- */*.jsonl | head -200 | xargs -d '\\n' grep -l 'isCompactSummary' 2>/dev/null | head -3",
    "cd ~/.claude/projects; F=$(ls -t */*.jsonl | head -200 | xargs grep -l 'compact')",
    "cd ~/.claude/projects; grep -c compact */*.jsonl",
    "cd ~/.claude/projects && rg compact",
    "grep -l foo ~/.claude/projects/*/*.jsonl",
    "grep -rn foo ~/.claude/projects",
    "grep -rln foo /home/wizard/.claude/projects/-home-wizard-code/",
    "rg -l 'foo' $HOME/.claude/projects",
    "sudo grep -l foo /home/*/.claude/projects/*/*.jsonl",
    "ugrep -r foo ~/.claude/projects",
    "jq -r .type ~/.claude/projects/-home-wizard-code/*.jsonl | sort | uniq -c",
    "cat ~/.claude/projects/*/*.jsonl | grep foo",
    "find ~/.claude/projects -name '*.jsonl' -exec grep -l foo {} +",
    "find ~/.claude/projects -name '*.jsonl' -newer x",
    "ls -t ~/.claude/projects/*/*.jsonl | head -50 | xargs grep -l foo",
    "timeout 60 grep -rl foo ~/.claude/projects",
    # Inside a loop or a conditional, missed by the first version.
    "for h in wizard emo; do sudo find /home/$h/.claude/projects -path '*/memory/*' -type f; done",
    "if true; then grep -rl x ~/.claude/projects; fi",
    # 06:39 on 2026-10-12, killed by devvm-io-guard after reading 29 MB. The
    # path reached grep through variables, so the first version never saw it.
    "T=$(tmux show-options -v -t renovate-upgrades @claude_transcript 2>/dev/null); echo \"$T\"; D=$(dirname \"$T\"); "
    "for id in toolu_01Sv toolu_01Cc; do f=$(grep -rl \"\\\"id\\\":\\\"$id\\\"\" \"$D\" 2>/dev/null | head -1); echo \"== $id in $f\"; done",
    "D=$(dirname \"$(tmux show-options -v @claude_transcript)\"); rg -l foo \"$D\"",
    "P=~/.claude/projects/-home-wizard-code; grep -l foo \"$P\"/*.jsonl",
    "P=/home/wizard/.claude/projects/-home-wizard-code; for f in \"$P\"/*.jsonl; do grep -q foo \"$f\" && echo $f; done",
    "for f in ~/.claude/projects/*/*.jsonl; do grep -l foo \"$f\"; done",
    # ~/.claude itself holds the transcripts.
    "grep -rl foo ~/.claude",
    "grep -rl \"'id':'toolu_01Sv'\" /home/wizard/.claude",
    "rg foo $HOME/.claude/",
    "sudo grep -rl foo /home/*/.claude",
    "cd ~/.claude && grep -rn foo .",
]

BLOCKED_WIDE = [
    "find / -name replay-checks-top.png 2>/dev/null | head",
    "find ~ -name '*.png'",
    "find $HOME -type f -newer x",
    "find /home -name AGENTS.md",
    "find ~ -maxdepth 5 -name x",
    "sudo -n find / -xdev -name foo",
    "du -sh ~",
    "du -sh ~/* | sort -h",
    "du -sh /home/*",
    "du -h --max-depth=1 /",
    "du -sh /",
    "grep -r foo /",
    "grep -rn TODO ~",
    "rg foo ~",
    "rg -l secret /home",
    "ls -R /",
    "while true; do du -sh ~; sleep 5; done",
    "{ find / -name x; } 2>/dev/null",
    # 2026-12-26: the nested loop pasted as the command, and its pieces. The
    # path reaches du only through loop variables.
    SCAN_SH,
    SCAN_SH.split("\n", 2)[2],
    "for h in /home/emo; do for c in \"$h\"/* \"$h\"/.[!.]*; do s=$(sudo -n du -sxm \"$c\" | cut -f1); done; done",
    "for d in /home/*; do du -sh \"$d\"; done",
    "for u in wizard emo; do sudo du -sxm /home/$u; done",
    "R=/; du -sh $R",
    "for d in / ; do grep -rl x \"$d\"; done",
    "B=/home; for u in emo; do D=\"$B/$u\"; du -sh \"$D\"; done",
    "for x in emo; do o=/home/$x; du -sh $o; done",
    "P=/home; P=$P/emo; du -sh $P",
    # Another user's home is as big as one's own.
    "sudo du -sh /home/emo",
    "sudo bash -c 'du -sh /home/emo/* /home/emo/.[!.]*'",
    "find /home/ancamilea -name x",
    # Breadth: no single tree is the whole disk, but together they are.
    "for h in /usr /var/lib /opt; do du -sh \"$h\"/*; done",
    "du -sh /usr /opt /srv",
    "for h in /var/lib /var/log /var/backups; do find \"$h\" -name x; done",
    # A comment line used to hide everything after it from the hook.
    "# measure the home\ndu -sh ~",
    # A shell started on an inline command.
    "bash -c 'du -sh ~'",
    "nohup sh -c \"du -sh /\" > out 2>&1 &",
]

BLOCKED_POSTGRES = [
    # Three of the 2026-12-11 hour, verbatim. Each initdb on the disk cost
    # about 2,000 fsyncs.
    "docker run -d --rm --name hafm-box-enc-pg -e POSTGRES_PASSWORD=dev -p 127.0.0.1:5435:5432 postgres:18",
    "docker run -d --rm --name fleet-boot-enc-pg -e POSTGRES_PASSWORD=dev -p 127.0.0.1:5452:5432 postgres:18",
    "docker run -d --name x -e POSTGRES_PASSWORD=test -p 127.0.0.1:55432:5432 postgres:16",
    # Other images that are Postgres underneath, and other spellings.
    "docker run -d -P -e POSTGRES_PASSWORD=x postgres:16-alpine",
    "docker run -d --name pg docker.io/library/postgres",
    "docker run -d postgis/postgis:16-3.4",
    "docker run -d pgvector/pgvector:pg16",
    "docker run -d timescale/timescaledb:latest-pg16",
    "docker run -d ghcr.io/cloudnative-pg/postgresql:16",
    "docker container run -d postgres:16",
    "sudo docker run -d postgres:16",
    "podman run -d postgres:16",
    "docker run -dit --name db -e POSTGRES_PASSWORD=x postgres:16 postgres -c log_statement=all",
    "docker run -d --name=pg --network=host postgres:16 -c fsync=off",
    "docker run -d -v pgdata:/var/lib/postgresql/data postgres:16",
    "cd ~/code/tv && docker run -d --rm -e POSTGRES_PASSWORD=x postgres:16 && sleep 3",
    # A tmpfs on the wrong path still leaves the data on disk: postgres:18
    # keeps it under /var/lib/postgresql/18/docker.
    "docker run -d --tmpfs /var/lib/postgresql/data -e POSTGRES_PASSWORD=x postgres:18",
]

BLOCKED_NAS = [
    # 08:27 on 2026-12-14, verbatim. It walked /volume1 for at least 2 minutes
    # and the disks were loud enough that Viktor asked what the NAS was doing.
    "cd /var/tmp/claude-1000/x/scratchpad && sudo cat /home/emo/.ssh/synology_key > nk && chmod 600 nk && "
    "timeout 120 ssh -i nk -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no Administrator@192.168.1.13 "
    "'find /volume1 -maxdepth 7 -iname \"*bambu*\" 2>/dev/null | grep -v \"@eaDir\" | head -40; echo ---; "
    "ls \"/volume1/Emo shared/Claude shared/claude-remote/\" 2>&1' 2>&1; rm -f nk",
    # 08:30 the same morning: a relative find after a cd into a share.
    "timeout 110 ssh -i nk -o BatchMode=yes -o StrictHostKeyChecking=no Administrator@192.168.1.13 "
    "'cd \"/volume1/Emo shared/Backups\" && ls; find . -maxdepth 6 -type d \\( -iname \"*bambu*\" -o -iname AppData \\) "
    "2>/dev/null | grep -v @eaDir | head -20' 2>&1; rm -f nk",
    # The other shapes the runbook names, and other ways to reach the box.
    "ssh Administrator@192.168.1.13 du -sh /volume1/Backup",
    "ssh nas.viktorbarzin.lan 'sudo du -sh \"/volume1/Emo shared\"'",
    "ssh -p 22 -l Administrator 192.168.1.13 'ncdu /volume1'",
    "ssh Administrator@192.168.1.13 'grep -r foo /volume1/Backup/Viki'",
    "ssh Administrator@192.168.1.13 'ls -R /volume1/music'",
    "ssh Administrator@192.168.1.13 'find / -name x'",
    "ssh Administrator@192.168.1.13 'cd /volume1 && du -sh *'",
    "ssh Administrator@192.168.1.13 \"sudo bash -c 'find /volume1 -name x'\"",
    "printf '%s\\n' \"$PW\" | ssh Administrator@192.168.1.13 'sudo -S -p \"\" find /volume1/Backup -name x'",
    # The ssh command and the path held in variables.
    "SSH=\"ssh -i .naskey -o BatchMode=yes -o ControlPath=$HOME/.ssh/cm/nas Administrator@192.168.1.13\" && "
    "$SSH \"find /volume1/Backup -name x\"",
    "D=\"/volume1/Emo shared\"; ssh Administrator@192.168.1.13 \"find '$D' -name x\"",
]

BLOCKED_T3_LOGS = [
    # 21:58 on 2026-12-26, verbatim apart from the pattern: an agent looking
    # for a Codex timeout read 612 MB of T3 logs that Loki already held.
    "cd ~/.t3/userdata/logs && grep -l 'did not answer' provider/events.*.log",
    "grep -rn 'did not answer' ~/.t3/userdata/logs",
    "rg 'thread/resume' /home/wizard/.t3/userdata/logs/provider",
    "cd /home/wizard/.t3/userdata/logs; rg resume",
    "cat ~/.t3/userdata/logs/server.trace.ndjson.* | grep resume",
    "find ~/.t3/userdata/logs -name '*.log' -newer x",
    "ls -t ~/.t3/userdata/logs/provider/*.log | head -50 | xargs grep -l resume",
]

ALLOWED = [
    # One named T3 log file, and a shallow listing of the folder.
    # 2>&1 duplicates a descriptor: the 1 is not a path. On 2026-12-26 it
    # read as a directory inside the folder the command had cd'd into.
    "cd ~/.t3/userdata/logs; tail -n 30000 server.trace.ndjson | jq -c '.status' 2>&1 | sort | uniq -c",
    "cd ~/.claude/projects/-home-wizard-code; tail -n 5 a.jsonl | jq -c .type 2>&1 | head",
    "cd ~/.t3/userdata/logs; jq -c .status server.trace.ndjson >&2",
    "tail -n 200 ~/.t3/userdata/logs/server.trace.ndjson",
    "grep -c resume ~/.t3/userdata/logs/server.trace.ndjson",
    "ls -la ~/.t3/userdata/logs",
    # The NAS's instant sources, shallow listings, and work off /volume1.
    "ssh Administrator@192.168.1.13 'df -h /volume1'",
    "ssh Administrator@192.168.1.13 'sudo btrfs qgroup show -prce --raw /volume1'",
    "ssh Administrator@192.168.1.13 'find \"/volume1/Emo shared\" -maxdepth 1'",
    "ssh Administrator@192.168.1.13 'ls -la \"/volume1/Emo shared/Claude shared/claude-remote\"'",
    "ssh Administrator@192.168.1.13 \"cat > '/volume1/Emo shared/Claude shared/claude-remote/x.ps1'\" < x.ps1",
    "ssh Administrator@192.168.1.13 'find ./logs -type f -mtime +7; du -sh /var/log'",
    "ssh root@192.168.1.127 'du -sh /mnt/backup/pvc-data'",
    "ssh Administrator@192.168.1.13",
    # 08:34 on 2026-12-14, verbatim: staging files through an ssh variable.
    "D=\"/volume1/Emo shared/Claude shared/claude-remote\" && SSH=\"ssh -i .naskey -o BatchMode=yes "
    "-o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm/nas Administrator@192.168.1.13\" && $SSH \"mkdir -p '$D'\" && "
    "for f in a.ps1 b.cmd; do $SSH \"cat > '$D/$f'\" < claude-remote/$f; done && $SSH \"ls -la '$D'\"",
    "git commit -m 'scan-guard: block ssh nas find /volume1'",
    # Postgres client tools from the image, and the helper itself.
    "docker run --rm postgres:16 psql --version",
    "docker run --rm -i --network host postgres:16 pg_dump -h 127.0.0.1 -U postgres app > /dev/null",
    "docker run --rm --entrypoint psql postgres:16 -h 10.0.0.1 -c 'select 1'",
    "docker run --rm postgres:16 bash -c 'pg_restore --list x'",
    "devpg start",
    "export DATABASE_URL=$(devpg start --image postgis/postgis:16-3.4)",
    # Containers that are not Postgres, and Postgres words elsewhere.
    "docker run -d --name postgres -e POSTGRES_PASSWORD=x redis:7",
    "docker run --rm -e PGHOST=postgres alpine:3 true",
    "docker pull postgres:16",
    "docker exec devpg-wizard-x psql -U postgres -c 'select 1'",
    "docker ps --filter ancestor=postgres:16",
    "git commit -m 'docker run postgres:16 is blocked now'",
    # One named transcript or tool-result file: wrap-up reads its own.
    "grep -n foo " + T,
    "cd ~/.claude/projects/-home-wizard-code && grep -c compact 0279788c-224d-481c-bc6a-1b6b3728b926.jsonl",
    "grep -o 'x' /home/wizard/.claude/projects/-home-wizard-code-terminal-lobby/54213bab-87ac-44b6-a170-cab397485341/tool-results/b8btevfl0.txt | head",
    "tail -n 50 " + T,
    "jq -r .type " + T + " | sort | uniq -c",
    "wc -l " + T,
    # A transcript path held in a variable is still one file.
    "T=$(tmux show-options -v @claude_transcript); grep -n foo \"$T\"",
    "T=$(tmux show-options -v @claude_transcript); tail -c 4000 \"$T\" | jq -r .type",
    # Small files under ~/.claude, and a repo's own .claude directory.
    "grep -n hooks ~/.claude/settings.json",
    "cat ~/.claude/settings.json | jq .hooks",
    "grep -rn description ~/.claude/skills/unslop",
    "ls ~/.claude",
    "find ~/.claude -maxdepth 2 -name settings.json",
    "grep -rn foo .claude",
    # From the replay of 3,424 real commands: one named file in a variable,
    # a pid found by its command line, and find listing recent config files.
    "F=/home/wizard/.claude/projects/-home-wizard-code/0164/tool-results/bsb1vvzsc.txt; grep -o -E 'autoMemory' \"$F\" | sort -u",
    "S=/home/wizard/.claude/projects/-home-wizard-code-infra/2a14/workflows/scripts/wave.js; grep -n step $S | head",
    "P=$(pgrep -f 'count.py /home/wizard/.claude/projects' | head -1); grep -e rchar /proc/$P/io",
    "find ~/.claude ~/.codex -maxdepth 4 -newermt '-20 minutes' -type f",
    # A loop over a handful of named files.
    "for f in a.txt b.txt; do grep -c x \"$f\"; done",
    # Listing is metadata only.
    "ls -t ~/.claude/projects/-home-wizard-code/*.jsonl | head -3",
    "find ~/.claude/projects -maxdepth 2 -name '*.jsonl' -mmin -60",
    # The words in quotes, as a pattern or a message.
    "cd ~/code && grep -rlI '\\.claude/projects' --exclude-dir=node_modules ~/.claude/skills .claude infra/scripts",
    "git commit -m 'scan-guard: block grep over ~/.claude/projects and find /'",
    "echo 'du -sh ~ is slow'",
    "grep -n 'find /' docs/x.md",
    # Ordinary work.
    "grep -rn foo .",
    "grep -rn foo ~/code/infra/stacks",
    "rg foo src/",
    "find . -name '*.py'",
    "find ~/code -maxdepth 2 -name AGENTS.md",
    "find ~ -maxdepth 2 -name '.zshrc'",
    "find / -maxdepth 1 -type d",
    "du -sh ~/code/infra",
    "du -sh .",
    "ls -la /",
    "ls -R src",
    "homelab claude-usage --session 0279788c",
    "git grep -n foo",
    # Heredoc bodies are data.
    "python3 - <<'EOF'\nimport glob\n# grep -r foo ~/.claude/projects\nEOF",
    # Narrow scans named one at a time, also in loops and inline shells.
    "du -sh /var/lib/docker /var/lib/containerd",
    "sudo du -sh /var/log",
    "du -sh /var/log /var/backups",
    "sudo du -sh /var/lib/*",
    "for d in /var/lib/docker/*; do sudo du -sh \"$d\"; done",
    "for d in node_modules dist .cache; do du -sh \"$d\"; done",
    "for c in ~/code/infra/stacks/*; do du -sh \"$c\"; done",
    "for f in *.py; do grep -n TODO \"$f\"; done",
    "du -sh /home/wizard/code/infra",
    "find /home/emo -maxdepth 1 -type d",
    "# list the root\nls -la /",
    "bash -c 'ls -la /'",
    "bash -lc 'du -sh ~/code'",
    # Reading or editing a script is not running it.
    "cat /tmp/devvm-disk/scan.sh",
    "grep -n du /tmp/devvm-disk/scan.sh",
    # Unparseable input is never blocked.
    "grep 'unterminated ~/.claude/projects",
]


class Blocks(unittest.TestCase):
    def test_transcript_scans(self):
        for cmd in BLOCKED_TRANSCRIPTS:
            with self.subTest(cmd=cmd):
                hit = check(cmd)
                self.assertIsNotNone(hit, cmd)
                self.assertIn("homelab claude-sessions sql", hit)

    def test_t3_log_scans(self):
        for cmd in BLOCKED_T3_LOGS:
            with self.subTest(cmd=cmd):
                hit = check(cmd)
                self.assertIsNotNone(hit, cmd)
                self.assertIn('unit=~"t3-serve@.*"', hit)

    def test_whole_disk_scans(self):
        for cmd in BLOCKED_WIDE:
            with self.subTest(cmd=cmd):
                hit = check(cmd)
                self.assertIsNotNone(hit, cmd)
                self.assertIn("narrow", hit)

    def test_a_name_hunt_is_pointed_at_the_index(self):
        # 70 subagents hunted promtool this way in the 30 days to 2026-12-27.
        hit = check("find / -maxdepth 4 -name 'promtool*' -not -path '/proc/*'")
        self.assertIn("plocate", hit)
        self.assertIn("command -v", hit)

    def test_nas_walks(self):
        for cmd in BLOCKED_NAS:
            with self.subTest(cmd=cmd):
                hit = check(cmd)
                self.assertIsNotNone(hit, cmd)
                self.assertIn("Storage Analyzer", hit)

    def test_disk_backed_postgres(self):
        for cmd in BLOCKED_POSTGRES:
            with self.subTest(cmd=cmd):
                hit = check(cmd)
                self.assertIsNotNone(hit, cmd)
                self.assertIn("devpg start", hit)

    def test_a_variable_path_is_named_in_the_message(self):
        hit = check('D=$(dirname "$(tmux show-options -v @claude_transcript)"); '
                    'grep -rl foo "$D"')
        self.assertIn("from-var-D", hit)


class Scripts(unittest.TestCase):
    """A script file the command runs is read and checked like the command."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="scan-guard-test-")
        self.addCleanup(shutil.rmtree, self.dir)
        self.scan = self.write("scan.sh", SCAN_SH)

    def write(self, name, text, mode=0o755):
        path = os.path.join(self.dir, name)
        with open(path, "wb") as f:
            f.write(text.encode() if isinstance(text, str) else text)
        os.chmod(path, mode)
        return path

    def test_running_the_scan_script_is_blocked(self):
        for cmd in ["bash %s" % self.scan,
                    self.scan,
                    "bash %s > %s/sizes.txt 2>&1" % (self.scan, self.dir),
                    "nohup bash %s > out 2>&1 &" % self.scan,
                    "sudo -n bash %s" % self.scan,
                    "timeout 3600 sh -x %s" % self.scan,
                    "source %s" % self.scan,
                    ". %s" % self.scan,
                    "bash < %s" % self.scan,
                    "sudo bash -s < %s" % self.scan,
                    "cd %s && ./scan.sh > sizes.txt" % self.dir]:
            with self.subTest(cmd=cmd):
                hit = check(cmd)
                self.assertIsNotNone(hit, cmd)
                self.assertIn(self.scan, hit)
                self.assertIn("narrow", hit)

    def test_a_relative_script_resolves_against_the_session_cwd(self):
        self.assertIsNotNone(check("sh scan.sh", cwd=self.dir))
        self.assertIsNotNone(check("./scan.sh", cwd=self.dir))

    def test_a_symlink_to_the_script_is_followed(self):
        link = os.path.join(self.dir, "link.sh")
        os.symlink(self.scan, link)
        self.assertIsNotNone(check("bash " + link))

    def test_a_script_that_runs_the_script_is_blocked(self):
        outer = self.write("outer.sh", "#!/bin/sh\nset -e\nbash %s\n" % self.scan)
        self.assertIsNotNone(check(outer))

    def test_the_message_does_not_quote_the_script(self):
        path = self.write("x.sh", "TOKEN=s3cr3t-marker\nsudo du -sh /home/emo\n")
        hit = check("bash " + path)
        self.assertIsNotNone(hit)
        self.assertNotIn("s3cr3t-marker", hit)
        self.assertNotIn("/home/emo", hit)

    def test_narrow_scripts_run(self):
        path = self.write("ok.sh", "#!/bin/bash\n# sizes\ndu -sh ~/code/infra\n"
                                   "for d in /var/lib/docker/*; do du -sh \"$d\"; done\n")
        self.assertIsNone(check("bash " + path))
        self.assertIsNone(check(path))

    def test_only_shell_scripts_are_read(self):
        node = self.write("tool", "#!/usr/bin/env node\n// du -sh ~\n")
        self.assertIsNone(check(node))
        py = self.write("t.py", "import os\nos.system('du -sh ~')\n")
        self.assertIsNone(check("python3 " + py))
        binary = self.write("bin.sh", b"\x7fELF\x00\x00du -sh ~\n")
        self.assertIsNone(check(binary))

    def test_files_it_must_not_read(self):
        big = self.write("big.sh", "#" * (scan_guard.SCRIPT_MAX + 1) + "\ndu -sh ~\n")
        self.assertIsNone(check("bash " + big))
        fifo = os.path.join(self.dir, "fifo.sh")
        os.mkfifo(fifo)
        self.assertIsNone(check("bash " + fifo))   # returns, does not wait on it
        dev = os.path.join(self.dir, "zero.sh")
        os.symlink("/dev/zero", dev)
        self.assertIsNone(check("bash " + dev))
        self.assertIsNone(check("bash %s/missing.sh" % self.dir))
        self.assertIsNone(check("bash /proc/self/environ"))

    def test_another_users_script_is_not_read(self):
        real = os.geteuid
        scan_guard.os.geteuid = lambda: real() + 1
        self.addCleanup(setattr, scan_guard.os, "geteuid", real)
        self.assertIsNone(check("bash " + self.scan))

    def test_the_hook_reads_cwd_from_the_payload(self):
        r = subprocess.run(
            [sys.executable, os.path.join(HERE, "scan-guard.py")],
            input=json.dumps({"tool_name": "Bash", "cwd": self.dir,
                              "tool_input": {"command": "./scan.sh"}}),
            capture_output=True, text=True, timeout=10)
        self.assertEqual(r.returncode, 2)
        self.assertIn("BLOCKED by scan-guard", r.stderr)


class Allows(unittest.TestCase):
    def test_child_globs_use_the_working_directory(self):
        for glob in ("*", "./*", ".[!.]*"):
            cmd = "du -sh " + glob
            self.assertIsNone(check(cmd, cwd="/home/owner/code"))
            self.assertIsNotNone(check(cmd, cwd="/home/owner"))
            self.assertIsNotNone(check("cd ~; " + cmd))
        self.assertIsNotNone(check("du -sh /*"))


    def test_normal_work(self):
        for cmd in ALLOWED:
            with self.subTest(cmd=cmd):
                self.assertIsNone(check(cmd), cmd)


class Hook(unittest.TestCase):
    """The stdin/exit-code contract Claude Code relies on."""

    def run_hook(self, payload):
        return subprocess.run(
            [sys.executable, os.path.join(HERE, "scan-guard.py")],
            input=payload, capture_output=True, text=True, timeout=10)

    def test_block_exits_2_with_the_reason_on_stderr(self):
        r = self.run_hook(json.dumps({"tool_name": "Bash",
                                      "tool_input": {"command": "du -sh ~"}}))
        self.assertEqual(r.returncode, 2)
        self.assertIn("BLOCKED by scan-guard", r.stderr)

    def test_allow_exits_0(self):
        r = self.run_hook(json.dumps({"tool_name": "Bash",
                                      "tool_input": {"command": "ls"}}))
        self.assertEqual(r.returncode, 0)

    def test_pi_tool_name_is_checked_the_same_way(self):
        # Pi's agent-shell sends "Bash"; its extension and other harnesses may
        # send the tool's own name, "bash". The decision does not change.
        for name in ("bash", "BASH", "Bash"):
            with self.subTest(name=name):
                r = self.run_hook(json.dumps({"tool_name": name,
                                              "tool_input": {"command": "du -sh ~"}}))
                self.assertEqual(r.returncode, 2)
                self.assertIn("BLOCKED by scan-guard", r.stderr)
                r = self.run_hook(json.dumps({"tool_name": name,
                                              "tool_input": {"command": "ls"}}))
                self.assertEqual(r.returncode, 0)

    def test_bad_input_is_never_a_block(self):
        self.assertEqual(self.run_hook("not json").returncode, 0)
        self.assertEqual(self.run_hook(json.dumps({"tool_name": "Read"})).returncode, 0)


if __name__ == "__main__":
    unittest.main()
