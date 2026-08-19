#!/usr/bin/env python3
"""Headless flow tests for bin/claude-account-tray.

Exercises resolve_switch() against a stubbed claude-account CLI and a scripted Ui, so
every guard negotiation is verified without a display, a tray, or real credentials. The
stub records the exact argv of each call, which is what we assert on: the point is that
nothing mutates until all guards are satisfied.

Set TRAY to test an installed copy instead of this repo's.
"""

import importlib.machinery
import importlib.util
import json
import os
import stat
import sys
import tempfile

HERE = os.path.dirname(os.path.realpath(__file__))
TRAY = os.environ.get("TRAY") or os.path.join(HERE, "..", "bin", "claude-account-tray")

PASS = 0
FAIL = 0


def ok(name):
    global PASS
    PASS += 1
    print(f"  \033[32mok\033[0m   {name}")


def bad(name, detail=""):
    global FAIL
    FAIL += 1
    print(f"  \033[31mFAIL\033[0m {name}")
    if detail:
        print(f"       {detail}")


def check(name, got, want):
    ok(name) if got == want else bad(name, f"expected {want!r} got {got!r}")


def load_module():
    spec = importlib.util.spec_from_loader(
        "tray", importlib.machinery.SourceFileLoader("tray", TRAY)
    )
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Stub:
    """A fake claude-account on disk. Pops one queued response per invocation."""

    def __init__(self, tmpdir, responses):
        self.dir = tmpdir
        self.log = os.path.join(tmpdir, "calls.log")
        self.plan = os.path.join(tmpdir, "plan.json")
        self.path = os.path.join(tmpdir, "claude-account")
        with open(self.plan, "w") as f:
            json.dump(responses, f)
        script = f'''#!/usr/bin/env python3
import json, os, sys
log, plan = {self.log!r}, {self.plan!r}
with open(log, "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\\n")
q = json.load(open(plan))
n_path = plan + ".n"
n = int(open(n_path).read()) if os.path.exists(n_path) else 0
open(n_path, "w").write(str(n + 1))
if n >= len(q):
    sys.stderr.write("stub: unexpected extra call\\n"); sys.exit(99)
r = q[n]
sys.stdout.write(r.get("out", ""))
sys.stderr.write(r.get("err", ""))
sys.exit(r.get("rc", 0))
'''
        with open(self.path, "w") as f:
            f.write(script)
        os.chmod(self.path, os.stat(self.path).st_mode | stat.S_IEXEC)

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as f:
            return [ln.strip() for ln in f if ln.strip()]


class FakeUi:
    """Scripted answers; records which dialogs were shown."""

    def __init__(self, running=True, unsaved="cancel", name="newprof"):
        self._running = running
        self._unsaved = unsaved
        self._name = name
        self.shown = []
        self.errors = []
        self.notices = []

    def confirm_running(self, count, pids):
        self.shown.append(f"running({count})")
        return self._running

    def ask_unsaved(self, email):
        self.shown.append(f"unsaved({email})")
        return self._unsaved

    def prompt_name(self):
        self.shown.append("prompt_name")
        return self._name

    def error(self, message):
        self.errors.append(message)

    def notify(self, title, body=""):
        self.notices.append(title)


SESSIONS = json.dumps({"count": 3, "pids": [111, 222, 333]})
CURRENT_UNSAVED = json.dumps(
    {"logged_out": False, "email": "x@y.com", "org": "Y", "uuid": "u", "profile": None}
)


def scenario(name, responses, ui, expect_calls, expect_result, expect_shown=None):
    with tempfile.TemporaryDirectory(prefix="cca-tray.") as td:
        stub = Stub(td, responses)
        cli = tray.Cli(stub.path)
        result = tray.resolve_switch(cli, "work", ui)
        print(f"\n{name}")
        check("  result", result, expect_result)
        check("  call sequence", stub.calls(), expect_calls)
        if expect_shown is not None:
            check("  dialogs shown", ui.shown, expect_shown)
        return ui


tray = load_module()
print("module loads headlessly")
ok("imported without a display")
check("EX_RUNNING", tray.EX_RUNNING, 10)
check("EX_UNSAVED", tray.EX_UNSAVED, 11)

# Clean path: dry-run passes, real switch runs. Exactly two calls, no dialogs.
scenario(
    "clean switch",
    [{"rc": 0, "out": "dry run"}, {"rc": 0, "out": "now work"}],
    FakeUi(),
    ["use work --dry-run", "use work"],
    True,
    [],
)

# Guard 2 confirmed: probe, sessions lookup, re-probe with force, then the real switch.
scenario(
    "guard 2 -> switch anyway",
    [
        {"rc": 10, "err": "running"},
        {"rc": 0, "out": SESSIONS},
        {"rc": 0, "out": "dry run"},
        {"rc": 0, "out": "now work"},
    ],
    FakeUi(running=True),
    [
        "use work --dry-run",
        "sessions --json",
        "use work --force-running --dry-run",
        "use work --force-running",
    ],
    True,
    ["running(3)"],
)

# Guard 2 declined: nothing mutates — no bare `use` ever runs.
ui = scenario(
    "guard 2 -> cancel",
    [{"rc": 10, "err": "running"}, {"rc": 0, "out": SESSIONS}],
    FakeUi(running=False),
    ["use work --dry-run", "sessions --json"],
    False,
    ["running(3)"],
)
check("  no error dialog", ui.errors, [])
check("  no notification", ui.notices, [])

# Guard 3, save first: probe, current, save, re-probe (now clean), real switch.
scenario(
    "guard 3 -> save first",
    [
        {"rc": 11, "err": "unsaved"},
        {"rc": 0, "out": CURRENT_UNSAVED},
        {"rc": 0, "out": "saved"},
        {"rc": 0, "out": "dry run"},
        {"rc": 0, "out": "now work"},
    ],
    FakeUi(unsaved="save", name="personal"),
    [
        "use work --dry-run",
        "current --json",
        "save personal --force",
        "use work --dry-run",
        "use work",
    ],
    True,
    ["unsaved(x@y.com)", "prompt_name"],
)

# Guard 3, discard: forwards --force-unsaved rather than saving anything.
scenario(
    "guard 3 -> discard",
    [
        {"rc": 11, "err": "unsaved"},
        {"rc": 0, "out": CURRENT_UNSAVED},
        {"rc": 0, "out": "dry run"},
        {"rc": 0, "out": "now work"},
    ],
    FakeUi(unsaved="discard"),
    [
        "use work --dry-run",
        "current --json",
        "use work --force-unsaved --dry-run",
        "use work --force-unsaved",
    ],
    True,
    ["unsaved(x@y.com)"],
)

# Guard 3 cancelled: two probes only.
scenario(
    "guard 3 -> cancel",
    [{"rc": 11, "err": "unsaved"}, {"rc": 0, "out": CURRENT_UNSAVED}],
    FakeUi(unsaved="cancel"),
    ["use work --dry-run", "current --json"],
    False,
)

# Empty name at the prompt aborts without calling save.
scenario(
    "guard 3 -> save, name cancelled",
    [{"rc": 11, "err": "unsaved"}, {"rc": 0, "out": CURRENT_UNSAVED}],
    FakeUi(unsaved="save", name=None),
    ["use work --dry-run", "current --json"],
    False,
    ["unsaved(x@y.com)", "prompt_name"],
)

# Both guards in sequence: running confirmed, then unsaved discarded.
scenario(
    "guard 2 then guard 3",
    [
        {"rc": 10, "err": "running"},
        {"rc": 0, "out": SESSIONS},
        {"rc": 11, "err": "unsaved"},
        {"rc": 0, "out": CURRENT_UNSAVED},
        {"rc": 0, "out": "dry run"},
        {"rc": 0, "out": "now work"},
    ],
    FakeUi(running=True, unsaved="discard"),
    [
        "use work --dry-run",
        "sessions --json",
        "use work --force-running --dry-run",
        "current --json",
        "use work --force-running --force-unsaved --dry-run",
        "use work --force-running --force-unsaved",
    ],
    True,
    ["running(3)", "unsaved(x@y.com)"],
)

# A generic failure surfaces the CLI's stderr and stops.
ui = scenario(
    "generic error",
    [{"rc": 1, "err": "no such profile: work"}],
    FakeUi(),
    ["use work --dry-run"],
    False,
)
check("  error shown", ui.errors, ["no such profile: work"])

# Guards pass but the real switch fails: the error surfaces, no success notice.
ui = scenario(
    "real switch fails after clean probe",
    [{"rc": 0, "out": "dry run"}, {"rc": 1, "err": "disk full"}],
    FakeUi(),
    ["use work --dry-run", "use work"],
    False,
)
check("  error shown", ui.errors, ["disk full"])
check("  no success notice", ui.notices, [])

# A save that fails during guard-3 negotiation aborts the switch.
ui = scenario(
    "save fails during guard 3",
    [
        {"rc": 11, "err": "unsaved"},
        {"rc": 0, "out": CURRENT_UNSAVED},
        {"rc": 1, "err": "profile exists"},
    ],
    FakeUi(unsaved="save", name="dup"),
    ["use work --dry-run", "current --json", "save dup --force"],
    False,
)
check("  error shown", ui.errors, ["profile exists"])

# A dead profile is marked in the menu, so it is visible before it is clicked.
print("\nprofile labels")
check("  healthy profile",
      tray.profile_label({"name": "work", "email": "a@b.c", "usable": True}),
      "work   a@b.c")
check("  blanked profile marked",
      tray.profile_label({"name": "abd", "email": "a@b.c", "usable": False}),
      "abd   a@b.c   (no token \u2014 re-save)")
check("  usable defaults to true",
      tray.profile_label({"name": "work", "email": "a@b.c"}),
      "work   a@b.c")
check("  missing email omitted",
      tray.profile_label({"name": "work", "usable": True}),
      "work")

# Selecting a dead profile surfaces the CLI's explanation and mutates nothing.
ui = scenario(
    "dead target refused",
    [{"rc": 1, "err": "profile 'work' holds no usable token - ... save work --force"}],
    FakeUi(),
    ["use work --dry-run"],
    False,
)
contains_err = "no usable token" in (ui.errors[0] if ui.errors else "")
check("  explanation reached the user", contains_err, True)
check("  no success notice", ui.notices, [])

# Cli surfaces malformed JSON as CliError rather than crashing the tray.
with tempfile.TemporaryDirectory(prefix="cca-tray.") as td:
    stub = Stub(td, [{"rc": 0, "out": "not json"}])
    print("\nmalformed JSON")
    try:
        tray.Cli(stub.path).profiles()
        bad("  raises CliError")
    except tray.CliError as e:
        ok("  raises CliError")
        check("  message mentions JSON", "JSON" in str(e), True)

# A missing CLI binary is an error, not a traceback.
print("\nmissing CLI")
try:
    tray.Cli("/nonexistent/claude-account").current()
    bad("  raises CliError")
except tray.CliError:
    ok("  raises CliError")

print(f"\n{PASS} passed, {FAIL} failed")
sys.exit(1 if FAIL else 0)
