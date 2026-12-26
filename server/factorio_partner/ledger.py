"""Build packages of the strategist, kept per save (docs/MCP.md «Пакеты стройки»).

A package is a named plan of ``plan`` steps with an anchor, a priority and 1..3 checks. Only the
strategist writes packages (``partner_ledger``); the server itself (orders.py) starts them on an idle
body and checks the result. The file lives next to the save's notes (savenotes.py) and outlives a
restart of the server:

    <FP_NOTES_DIR or <repo>/save-notes>/<save>/packages.json

    {"version": 1, "rev": N, "next": N, "packages": [...], "history": [...]}

``packages`` — open packages (``queued``, ``posting``, ``running``, ``pausing``, ``paused``,
``verifying``);
``history`` — the last finished ones (``verified``, ``unmet``, ``failed``, ``cancelled``), without
steps; ``notes`` — the strategist's last note on the work, one per helper; ``questions`` — his
questions to the owner per helper (``open`` / ``answered`` / ``withdrawn``), ``qnext`` numbers them;
``chat_lines`` — the server's last chat lines that are no question, ``chat_next`` numbers every line
the server says in chat (questions too): an answer is bound to the last line before it;
``tasks`` — his tasks to the pilots per helper (``open`` / closed by a report or a cancel), ``tnext`` numbers them;
``missing_tools`` — the last reports «no_tool» of the pilots (what a body could not do);
``onext`` — the next number of an owner's order (next_order_id), ``orders`` — the owner's open and
lately taken orders (save_orders / load_orders), ``epoch`` / ``epoch_tick`` — the timeline of the
save, which grows when the save is loaded (new_epoch). Notes, questions, orders and the epoch do
not move ``rev``: ``rev`` guards the packages only. Every change goes through ``mutate``: a lock
file, a fresh read of the file, a copy of the whole old file into ``packages.json.bak``, the
change, an atomic write — two server processes (two sessions on one save) never lose each other's
change. A broken file is put aside as ``packages.json.bad-<unix>`` and the backup takes its place
(``Ledger.take_recovered``); it is never written over. The bridge of one process at a time drives
the packages (``take_lease``).
"""
from __future__ import annotations

import json
import logging
import math
import os
import re
import time
from pathlib import Path
from typing import Any, Callable, Iterator
from contextlib import contextmanager

from . import savenotes
from .bridge import HELPER_RE
from .errors import PartnerError

log = logging.getLogger("factorio_partner.ledger")

FILE = "packages.json"
VERSION = 1
ACTIVE = ("queued", "posting", "running", "pausing", "paused")     # count towards ACTIVE_MAX
OPEN = ACTIVE + ("verifying",)
DONE = ("verified", "unmet", "failed", "cancelled")
ACTIVE_MAX = 2              # active packages per helper
HISTORY_MAX = 10
PRIORITY_RANK = {"now": 0, "next": 1, "later": 2}
LOCK_WAIT = 3.0             # s: how long a change waits for the lock of another process
LOCK_STALE = 10.0           # s: a lock file older than this was left by a dead process
LEASE_TTL = 60.0            # s: the bridge of one process drives the packages of a save (renewed per helper)
NOTE_MAX = 200              # characters of the strategist's note on the work
QUESTION_MAX = 200          # characters of a question to the owner
QUESTIONS_OPEN_MAX = 5      # open questions per helper
QUESTIONS_KEEP = 5          # answered questions kept per helper
ANSWER_SAID_MAX = 200       # characters of the owner's answer kept on the question
REMIND_AFTER = 10 * 60.0   # s: an open question unanswered this long is reminded once
# parts of the file that do not move rev
_SIDE = ("notes", "questions", "qnext", "thoughts", "rescale", "tasks", "tnext", "missing_tools",
         "chat_lines", "chat_next", "onext", "orders", "epoch", "epoch_tick")
CHAT_LINES_KEEP = 64        # the server's last chat lines that are no question (bind answers to questions)
TASK_TEXT_MAX = 600         # characters of a task of the strategist to a pilot
TASK_REPORT_MAX = 300       # characters of the pilot's report on a task
TASKS_OPEN_MAX = 5          # open tasks per body
TASKS_KEEP = 5              # closed tasks kept per body (partner_task list, partner_brief.work)
TASK_STATUSES = ("done", "failed", "no_tool")       # what the pilot reports
MISSING_TOOLS_MAX = 20      # the last «no_tool» reports kept for the owner
DUTY_RADIUS_MAX = 200       # the area of a duty: {center, radius ≤ 200}
DUTY_SLACK = 10             # a package farther than radius + this from a duty's centre waits

now = time.time             # wall clock of notes and questions: it outlives a restart (tests patch it)


def path_for(save: str) -> Path:
    return savenotes.root() / save / FILE


def _empty() -> dict:
    return {"version": VERSION, "rev": 0, "next": 1, "packages": [], "history": []}


def _well_formed(data: Any) -> bool:
    return (isinstance(data, dict) and isinstance(data.get("packages"), list)
            and isinstance(data.get("history"), list) and isinstance(data.get("rev"), int)
            and isinstance(data.get("next"), int))


def _parse(raw: bytes) -> dict | None:
    """The packages file from its bytes; None — it is not one (no JSON, a bad shape)."""
    try:
        data = json.loads(raw.decode("utf-8-sig"))
    except ValueError:
        return None
    return data if _well_formed(data) else None


def compact(p: dict) -> dict:
    """A package without its steps (lists, events, answers): ``steps_n`` instead."""
    out = {k: v for k, v in p.items() if k != "steps"}
    if isinstance(p.get("steps"), list):
        out["steps_n"] = len(p["steps"])
    return out


class Ledger:
    """The packages file of one save. Reads are cached by mtime; changes go through ``mutate``."""

    def __init__(self, save: str):
        self.save = save
        self.path = path_for(save)
        self._lock_path = self.path.with_name(FILE + ".lock")
        self._lease_path = self.path.with_name(FILE + ".lease")
        self._bak_path = self.path.with_name(FILE + ".bak")
        self._data: dict = _empty()
        self._stamp: tuple[int, int] | None = None
        self._held = False          # this object holds the lock file now
        self._broken = False        # the file is broken and could not be put aside: never write over it
        self._unread = False        # the last read of an existing file failed: the cache may be stale
        self.recovered: dict | None = None

    # ------------------------------------------------------------------ reading
    def _read(self) -> dict:
        try:
            st = self.path.stat()
        except OSError:
            self._data, self._stamp = _empty(), None
            return self._data
        stamp = (st.st_mtime_ns, st.st_size)
        if stamp == self._stamp:
            return self._data
        try:
            raw = self.path.read_bytes()
        except OSError:
            # a passing lock of another process (a replace on Windows): the last good copy for now
            self._unread = True
            return self._data
        self._unread = False
        data = _parse(raw)
        if data is None:
            return self._recover()
        self._broken = False
        self._data, self._stamp = data, stamp
        return data

    def _recover(self) -> dict:
        """The file is not a packages file: it is put aside as ``packages.json.bad-<unix>`` and the
        backup copy (``.bak``) takes its place when it is whole, else an empty file starts.
        ``recovered`` tells what happened (take_recovered). Done under the lock; when the lock or
        the rename fails, nothing is ever written over the bad file (mutate refuses)."""
        if not self._held:
            try:
                with self._locked():
                    return self._recover()
            except PartnerError:
                log.warning("packages file of save %s is broken and locked; keeping the last good copy",
                            self.save)
                self._broken = True
                return self._data
        try:
            raw = self.path.read_bytes()
        except OSError:
            self._broken = True
            return self._data
        if _parse(raw) is not None:                 # another process recovered it meanwhile
            self._stamp = None
            return self._read()
        stamp = int(time.time())
        bad = self.path.with_name(f"{FILE}.bad-{stamp}")
        n = 0
        while bad.exists():
            n += 1
            bad = self.path.with_name(f"{FILE}.bad-{stamp}-{n}")
        try:
            os.replace(self.path, bad)
        except OSError:
            log.error("packages file of save %s is broken and cannot be put aside", self.save)
            self._broken = True
            return self._data
        try:
            back = _parse(self._bak_path.read_bytes())
        except OSError:
            back = None
        data = back if back is not None else _empty()
        try:
            self._write(self.path, data)
        except OSError:
            log.error("packages file of save %s: the recovered copy cannot be written", self.save)
            self._broken = True
            return self._data
        self._broken = False
        self.recovered = {"from": "bak" if back is not None else "empty", "bad": bad.name}
        log.warning("packages file of save %s was broken: put aside as %s, started from %s",
                    self.save, bad.name, self.recovered["from"])
        self._stamp = None
        return self._read()

    def take_recovered(self) -> dict | None:
        """What the last recovery of a broken file did (``{"from": "bak"|"empty", "bad": name}``),
        once: it is cleared when taken."""
        r, self.recovered = self.recovered, None
        return r

    def _write(self, path: Path, data: dict) -> None:
        tmp = path.with_name(path.name + f".{os.getpid()}.tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1), encoding="utf-8")
        os.replace(tmp, path)

    def _backup(self) -> None:
        """A copy of the whole file as it is now (read and parsed: never a broken one) into ``.bak``."""
        try:
            raw = self.path.read_bytes()
        except OSError:
            return
        if _parse(raw) is None:
            return
        tmp = self._bak_path.with_name(self._bak_path.name + f".{os.getpid()}.tmp")
        try:
            tmp.write_bytes(raw)
            os.replace(tmp, self._bak_path)
        except OSError:
            log.warning("packages file of save %s: the backup copy cannot be written", self.save)

    def data(self) -> dict:
        return self._read()

    def open_of(self, helper: str) -> list[dict]:
        return [p for p in self._read()["packages"]
                if isinstance(p, dict) and p.get("helper") == helper and p.get("status") in OPEN
                and isinstance(p.get("id"), str)]

    def get(self, helper: str, pid: str) -> dict | None:
        d = self._read()
        for p in d["packages"] + d["history"]:
            if p.get("id") == pid and p.get("helper") == helper:
                return p
        return None

    def helpers(self) -> set[str]:
        return {p["helper"] for p in self._read()["packages"]
                if isinstance(p, dict) and isinstance(p.get("helper"), str) and HELPER_RE.match(p["helper"])
                and p.get("status") in OPEN}

    # ------------------------------------------------------------------ changing
    @contextmanager
    def _locked(self) -> Iterator[None]:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        deadline = time.monotonic() + LOCK_WAIT
        while True:
            try:
                fd = os.open(self._lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
                os.write(fd, str(os.getpid()).encode("ascii"))
                os.close(fd)
                break
            except FileExistsError:
                try:
                    if time.time() - self._lock_path.stat().st_mtime > LOCK_STALE:
                        self._lock_path.unlink()
                        continue
                except OSError:
                    continue
                if time.monotonic() > deadline:
                    raise PartnerError("internal", "the packages file is locked by another server process") from None
                time.sleep(0.02)
        self._held = True
        try:
            yield
        finally:
            self._held = False
            try:
                self._lock_path.unlink()
            except OSError:
                pass

    def mutate(self, fn: Callable[[dict], Any]) -> Any:
        """Lock, read the file afresh, ``fn(data)``, write it back atomically if ``fn`` changed it
        (``rev`` grows by one per change). Returns what ``fn`` returned. The whole file as it was
        goes to ``.bak`` before each write; a broken file that could not be put aside is never
        written over (``internal``)."""
        with self._locked():
            self._stamp = None
            data = self._read()
            if self._broken:
                raise PartnerError("internal", "the packages file of this save is broken and cannot be "
                                               "put aside; nothing is written over it")
            if self._unread:
                raise PartnerError("internal", "the packages file of this save cannot be read now; "
                                               "nothing is written over it, try again")
            data = json.loads(json.dumps(data))          # fn works on a copy: a raise changes nothing
            before = json.dumps(data, sort_keys=True)
            before_pk = _packages_part(data)
            out = fn(data)
            if json.dumps(data, sort_keys=True) != before:
                if _packages_part(data) != before_pk:
                    data["rev"] = int(data.get("rev", 0)) + 1
                _prune(data)
                self._backup()
                self._write(self.path, data)
                self._stamp = None
                self._read()
            return out

    # ------------------------------------------------------------------ the bridge's lease
    def take_lease(self, owner: str, now: float | None = None) -> bool:
        """True if the bridge of ``owner`` may drive the packages of this save now: the lease is
        free, expired or already its own. The lease is renewed on every success. The read and the
        write go under the lock of the file, so two processes never both win a free lease."""
        try:
            with self._locked():
                now = time.time() if now is None else now
                try:
                    cur = json.loads(self._lease_path.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    cur = None
                if (isinstance(cur, dict) and cur.get("owner") != owner
                        and isinstance(cur.get("until"), (int, float)) and cur["until"] > now):
                    return False
                tmp = self._lease_path.with_name(FILE + f".lease.{os.getpid()}.tmp")
                tmp.write_text(json.dumps({"owner": owner, "until": now + LEASE_TTL}), encoding="utf-8")
                os.replace(tmp, self._lease_path)
        except (OSError, PartnerError):
            return False
        return True

def _packages_part(data: dict) -> str:
    return json.dumps({k: v for k, v in data.items() if k not in _SIDE and k != "rev"}, sort_keys=True)


def _prune(data: dict) -> None:
    """Finished packages leave ``packages`` for ``history`` (without steps); history keeps the last ones."""
    keep, done = [], []
    for p in data["packages"]:
        (done if p.get("status") in DONE else keep).append(p)
    data["packages"] = keep
    data["history"] = (data["history"] + [compact(p) for p in done])[-HISTORY_MAX:]


def find(data: dict, pid: str) -> dict | None:
    for p in data["packages"]:
        if p.get("id") == pid:
            return p
    return None


def add(data: dict, helper: str, clean: dict, tick: int | None, rev: int | None = None) -> dict:
    """Put a checked package (validate.check_package) into ``data`` as ``queued``."""
    if rev is not None and rev != data.get("rev"):
        raise PartnerError("bad_args", f"rev: the packages changed (rev {data.get('rev')}); read them again")
    active = [p for p in data["packages"] if p.get("helper") == helper and p.get("status") in ACTIVE]
    if len(active) >= ACTIVE_MAX:
        raise PartnerError("limit", f"at most {ACTIVE_MAX} active packages per helper; cancel one or "
                                    "wait for one to finish")
    n = int(data.get("next", 1))
    data["next"] = n + 1
    pkg = dict(clean, id=f"pk{n}", n=n, helper=helper, status="queued", created_tick=tick, from_step=1)
    data["packages"].append(pkg)
    return pkg


def next_up(pkgs: list[dict]) -> list[dict]:
    """Queued packages of one helper in the order they start: priority, then age."""
    q = [p for p in pkgs if p.get("status") == "queued"]
    return sorted(q, key=lambda p: (PRIORITY_RANK.get(p.get("priority"), 1), p.get("n", 0)))


# ---------------------------------------------------------------- the strategist's note and questions
def _side(data: dict, part: str) -> dict:
    v = data.get(part)
    if not isinstance(v, dict):
        v = data[part] = {}
    return v


def note_of(data: dict, helper: str) -> dict | None:
    v = data.get("notes")
    n = v.get(helper) if isinstance(v, dict) else None
    return n if isinstance(n, dict) and isinstance(n.get("text"), str) else None


def set_note(data: dict, helper: str, text: str, tick: int | None) -> dict:
    """The strategist's one last note on the work of a helper: a new one replaces the old."""
    n = {"text": text, "at": now(), "tick": tick}
    _side(data, "notes")[helper] = n
    return dict(n)


def thoughts_on(data: dict, helper: str, default: bool = False) -> bool:
    """Whether the strategist's thoughts are shown: the owner's own switch when he used it, else
    ``default`` (the mod's setting partner-thoughts)."""
    v = data.get("thoughts")
    got = v.get(helper) if isinstance(v, dict) else None
    return got if isinstance(got, bool) else default


def set_thoughts(data: dict, helper: str, on: bool) -> bool:
    """The owner's switch «show the strategist's thoughts» of a helper: kept as he set it (on or
    off), so that it wins over the default of the mod's settings."""
    _side(data, "thoughts")[helper] = bool(on)
    return on


def questions_of(data: dict, helper: str) -> list[dict]:
    v = data.get("questions")
    qs = v.get(helper) if isinstance(v, dict) else None
    return [q for q in qs if isinstance(q, dict) and isinstance(q.get("id"), str)] if isinstance(qs, list) else []


def open_questions(data: dict, helper: str) -> list[dict]:
    return [q for q in questions_of(data, helper) if q.get("status") == "open"]


_GPS_TAG_RE = re.compile(r"\[gps=-?\d{1,8}(?:\.\d{1,4})?,-?\d{1,8}(?:\.\d{1,4})?(?:,[A-Za-z0-9_-]{1,64})?\]")
_BIND_DO_RE = re.compile(r"^[a-z_:]{1,40}$")
_TASK_ID_RE = re.compile(r"^t[0-9]{1,9}$")
BIND_TARGET_MAX = 80
USES = ("call", "package")


def _question_text(text: Any) -> str:
    """The question's text is the very line said in chat: one line of at most QUESTION_MAX
    characters, no rich-text brackets but a [gps=…] place (the chat drops them: the owner would not
    see what he says «да» to)."""
    if not isinstance(text, str) or not text.strip():
        raise PartnerError("bad_args", "text: a question needs its text")
    if len(text) > QUESTION_MAX:
        raise PartnerError("bad_args", f"text: at most {QUESTION_MAX} characters with everything the "
                                       "owner reads (the leave and its terms too); shorten the question")
    if any(ord(c) < 32 for c in text):
        raise PartnerError("bad_args", "text: one line, no control characters")
    if "[" in _GPS_TAG_RE.sub("", text) or "]" in _GPS_TAG_RE.sub("", text):
        raise PartnerError("bad_args", "text: no [ or ] but a [gps=x,y] place — the chat drops them")
    return text


def _bind(v: Any) -> dict:
    """``bind`` of a question: the body, the action and the target the owner's «да» is for."""
    if not isinstance(v, dict) or not set(v) <= {"helper", "do", "target"}:
        raise PartnerError("bad_args", "bind: must be {helper, do?, target?}")
    h = v.get("helper")
    if not isinstance(h, str) or not HELPER_RE.match(h):
        raise PartnerError("bad_args", "bind.helper: must be a helper id")
    do, tg = v.get("do"), v.get("target")
    if do is not None and (not isinstance(do, str) or not _BIND_DO_RE.match(do)):
        raise PartnerError("bad_args", "bind.do: must match ^[a-z_:]{1,40}$")
    if tg is not None and (not isinstance(tg, str) or not tg or len(tg) > BIND_TARGET_MAX
                           or any(ord(c) < 32 for c in tg)):
        raise PartnerError("bad_args", f"bind.target: a string of 1..{BIND_TARGET_MAX} characters")
    return {"helper": h, "do": do, "target": tg}


def call_target(do: str, args: dict | None) -> str | None:
    """What one call acts on, as a question's ``bind.target`` names it: ``u<unit_number>``,
    ``<name>@<x>,<y>`` (rounded to whole tiles) or a word target (``"armor"``); None — no target."""
    tg = args.get("target") if isinstance(args, dict) else None
    if isinstance(tg, str):
        return tg[:BIND_TARGET_MAX] or None
    if not isinstance(tg, dict):
        return None
    un = tg.get("unit_number")
    if isinstance(un, int) and not isinstance(un, bool):
        return f"u{un}"
    name, p = tg.get("name"), tg.get("pos")
    if isinstance(name, str) and isinstance(p, dict) and _num(p.get("x")) and _num(p.get("y")):
        return f"{name}@{math.floor(p['x'] + 0.5)},{math.floor(p['y'] + 0.5)}"[:BIND_TARGET_MAX]
    return None


def ask(data: dict, helper: str, text: str, tick: int | None, order: str | None = None,
        asker: str | None = None, perm: list[str] | None = None, seq: int | None = None, *,
        use: str | None = None, bind: dict | None = None, task: str | None = None) -> dict:
    """A new open question to the owner (``q<N>``); at most QUESTIONS_OPEN_MAX open.
    ``text`` — the very line said in chat (``_question_text``); ``order`` — the owner's order the
    question is about; ``asker`` — "pilot" when the pilot asks (the strategist by default);
    ``perm`` — the permission keys the question asks for (the «да» lifts only these); ``use`` —
    what the «да» gives leave to: ``call`` — single calls of one body (LEAVE_TERMS), ``package`` —
    one package (None: ``call`` for the pilot, else ``package``); ``bind`` — the body, the action
    and the target it is for (``call`` needs the body and the action); ``task`` — the strategist's
    task the question is about. The question keeps the epoch of the save's timeline (new_epoch)."""
    if use is not None and use not in USES:
        raise PartnerError("bad_args", "use: must be call or package")
    b = _bind(bind) if bind is not None else None
    kind = use if use is not None else ("call" if asker == "pilot" else "package")
    if kind == "call" and (b is None or b["do"] is None):
        raise PartnerError("bad_args", "bind: a question about single calls names the body and the "
                                       "action (bind.helper, bind.do)")
    if task is not None and (not isinstance(task, str) or not _TASK_ID_RE.match(task)):
        raise PartnerError("bad_args", "task: must be a task id (t<N>)")
    text = _question_text(text)
    if perm:
        # asked again: the owner's first message after the older question is past, so its own answer
        # can no longer bind; it gives no leave and must not hold a place among the open ones
        for old in open_questions(data, helper):
            if (old.get("from") == asker and old.get("use") == kind and old.get("bind") == b
                    and old.get("order") == order and old.get("task") == task and old.get("perm") == list(perm)):
                withdraw(data, helper, old["id"])
    if len(open_questions(data, helper)) >= QUESTIONS_OPEN_MAX:
        raise PartnerError("limit", f"at most {QUESTIONS_OPEN_MAX} open questions per helper; wait for "
                                    "the owner's answers")
    n = int(data.get("qnext", 1)) if isinstance(data.get("qnext"), int) else 1
    data["qnext"] = n + 1
    q = {"id": f"q{n}", "text": text, "status": "open", "at": now(), "tick": tick, "use": kind,
         "epoch": epoch(data)}
    if isinstance(seq, int) and not isinstance(seq, bool):
        q["seq"] = seq              # the owner's answer must be a later message (seq and tick)
    if order is not None:
        q["order"] = order
    if asker is not None:
        q["from"] = asker
    if perm:
        q["perm"] = list(perm)
    if b is not None:
        q["bind"] = b
    if task is not None:
        q["task"] = task
    qs = _side(data, "questions").setdefault(helper, [])
    qs.append(q)
    _keep_questions(data, helper)
    return dict(q)


def _same_message(seq: Any, tick: Any, other_seq: Any, other_tick: Any) -> bool:
    """Two marks name one message of the owner: the same seq and, when both know it, the same tick
    (after a load the mod's seq start over: a new message may get an old seq, never with its tick)."""
    if not (isinstance(seq, int) and not isinstance(seq, bool) and seq == other_seq):
        return False
    return not (isinstance(tick, int) and isinstance(other_tick, int)) or tick == other_tick


def message_spent(data: dict, said_seq: Any, said_tick: Any = None) -> dict | None:
    """The question of any scope that already took this message of the owner as its answer or as
    his «забудь» (None — none): one message answers one question, across every server process."""
    v = data.get("questions")
    for qs in (v.values() if isinstance(v, dict) else ()):
        for q in (qs if isinstance(qs, list) else ()):
            if not isinstance(q, dict):
                continue
            if (_same_message(said_seq, said_tick, q.get("said_seq"), q.get("said_tick"))
                    or _same_message(said_seq, said_tick, q.get("withdrawn_seq"), q.get("withdrawn_tick"))):
                return q
    return None


def answer(data: dict, helper: str, qid: str, order_id: str | None, said: str | None = None,
           said_seq: int | None = None, by: str | None = None, said_tick: int | None = None) -> dict:
    """Close an open question: the owner's answer came as the order ``order_id`` (the voice's
    ``answer_to``) or straight to the asker (``order_id`` None, ``by`` — the role that took it);
    ``said`` — his own words read from the mod (kept: a package's leave is refused when he said no),
    ``said_seq`` / ``said_tick`` — the place of his message. Whoever closes it first wins: a second
    answer is refused, and so is a message another question already took (``message_spent``)."""
    for q in questions_of(data, helper):
        if q["id"] == qid:
            if q.get("status") != "open":
                raise PartnerError("bad_args", f"question {qid} is already {q.get('status')}")
            if q.get("reask") or q.get("epoch", 0) != epoch(data):
                raise PartnerError("bad_args", f"question {qid} was asked before the save was loaded; "
                                               "it is to be said again before an answer counts")
            spent = message_spent(data, said_seq, said_tick)
            if spent is not None:
                raise PartnerError("bad_args", f"said_seq: this message of the owner already answered or "
                                               f"withdrew question {spent.get('id')}; one message answers "
                                               "one question")
            q.update(status="answered", answer=order_id, answered_at=now())
            if isinstance(said, str):
                q["said"] = said[:ANSWER_SAID_MAX]
            if isinstance(said_seq, int) and not isinstance(said_seq, bool):
                q["said_seq"] = said_seq
            if isinstance(said_tick, int) and not isinstance(said_tick, bool):
                q["said_tick"] = said_tick
            if by is not None:
                q["answered_by"] = by
            _keep_questions(data, helper)
            return dict(q)
    raise PartnerError("not_found", f"no question {qid}")


def withdraw(data: dict, helper: str, qid: str, said: str | None = None,
             said_seq: int | None = None, said_tick: int | None = None) -> dict:
    """The owner said «забудь»: an open question is closed as ``withdrawn``, and so is an answered
    one — his «да» to it is taken back (``revoked``; the old answer stays for the record). A withdrawn
    question never gives leave (leave_problem wants ``answered``)."""
    for q in questions_of(data, helper):
        if q["id"] == qid:
            if q.get("status") not in ("open", "answered"):
                raise PartnerError("bad_args", f"question {qid} is already {q.get('status')}")
            if q.get("status") == "answered":
                q["revoked"] = True
            q.update(status="withdrawn", withdrawn_at=now())
            if isinstance(said, str):
                q["withdrawn_said"] = said[:ANSWER_SAID_MAX]
            if isinstance(said_seq, int) and not isinstance(said_seq, bool):
                q["withdrawn_seq"] = said_seq
            if isinstance(said_tick, int) and not isinstance(said_tick, bool):
                q["withdrawn_tick"] = said_tick
            _keep_questions(data, helper)
            return dict(q)
    raise PartnerError("not_found", f"no question {qid}")


def mark_asked(data: dict, helper: str, qid: str, seq: Any, tick: Any, in_chat: bool) -> dict | None:
    """The server tried to say the question in game chat (``in_chat`` — it was said): its place in the
    event stream moves up to that moment (only forward), so that no message of the owner from before
    it counts as the answer. A question to ask again after a load of the save (``reask``) is said
    now: it belongs to the current timeline from here on."""
    for q in questions_of(data, helper):
        if q["id"] == qid:
            if q.get("status") == "open" and (q.pop("reask", None) or q.get("epoch", 0) != epoch(data)):
                q["epoch"] = epoch(data)
            for k, v in (("seq", seq), ("tick", tick)):
                old = q.get(k)
                if isinstance(v, int) and not isinstance(v, bool) and (not isinstance(old, int) or v > old):
                    q[k] = v
            q["in_chat"] = bool(in_chat)
            if in_chat:
                said_in_chat(data, q, seq)
            return dict(q)
    return None


def _chat_n(data: dict) -> int:
    """The next number of a chat line said by the server (every process: the order of the lines)."""
    n = data.get("chat_next")
    n = n if isinstance(n, int) and not isinstance(n, bool) and n > 0 else 1
    data["chat_next"] = n + 1
    return n


def said_in_chat(data: dict, q: dict, seq: Any) -> None:
    """The question's line was said in chat (asked or reminded): ``chat_seq`` — the last event seq
    then, ``chat_n`` — its place among the server's chat lines. The owner's next message may answer
    it, unless another line came between (``chat_line_between``)."""
    if isinstance(seq, int) and not isinstance(seq, bool):
        q["chat_seq"] = seq
    q["chat_n"] = _chat_n(data)


def chat_line(data: dict, seq: Any) -> None:
    """A chat line that is no role's question was said (the voice's, the rule question)."""
    if not isinstance(seq, int) or isinstance(seq, bool):
        return
    lines = data.get("chat_lines")
    if not isinstance(lines, list):
        lines = data["chat_lines"] = []
    lines.append({"n": _chat_n(data), "seq": seq})
    del lines[:-CHAT_LINES_KEEP]


def mark_reminded(data: dict, helper: str, qid: str, seq: Any) -> None:
    """The reminder of an open question was said in chat: its line is the last one now."""
    for q in questions_of(data, helper):
        if q["id"] == qid:
            said_in_chat(data, q, seq)
            return


def chat_line_between(data: dict, scope: str, q: dict, said_seq: int) -> bool:
    """Another line was said in chat after question ``q``'s own (of ``scope``) and before the
    owner's message ``said_seq``: another question asked or reminded (any scope), the voice's line
    or the rule question (``chat_lines``). A line came after ``q``'s when its number is higher (the
    event seq stand still while nothing happens in the game), and before the message when its seq is
    below the message's."""
    mine = q.get("chat_n")
    if not isinstance(mine, int):
        return True

    def between(n: Any, seq: Any) -> bool:
        return isinstance(n, int) and n > mine and isinstance(seq, int) and seq < said_seq

    v = data.get("questions")
    for sc, qs in (v.items() if isinstance(v, dict) else ()):
        for o in (qs if isinstance(qs, list) else ()):
            if not isinstance(o, dict) or (sc == scope and o.get("id") == q.get("id")):
                continue
            if between(o.get("chat_n"), o.get("chat_seq")):
                return True
    lines = data.get("chat_lines")
    return any(isinstance(x, dict) and between(x.get("n"), x.get("seq"))
               for x in (lines if isinstance(lines, list) else ()))


def due_reminders(data: dict, helper: str, at: float | None = None) -> list[dict]:
    """Open questions unanswered REMIND_AFTER seconds and not reminded yet: they are marked reminded."""
    t = now() if at is None else at
    out = []
    for q in open_questions(data, helper):
        if not q.get("reminded") and isinstance(q.get("at"), (int, float)) and t - q["at"] >= REMIND_AFTER:
            q["reminded"] = t
            out.append(dict(q))
    return out


def _keep_questions(data: dict, helper: str) -> None:
    qs = _side(data, "questions").get(helper)
    if not isinstance(qs, list):
        return
    opened = [q for q in qs if isinstance(q, dict) and q.get("status") == "open"]
    closed = [q for q in qs if isinstance(q, dict) and q.get("status") != "open"][-QUESTIONS_KEEP:]
    keep = {id(q) for q in opened + closed}
    qs[:] = [q for q in qs if id(q) in keep]


# ---------------------------------------------------------------- the owner's answer: yes or no
# «да» is only a short whole answer: the first word from _YES, the rest from _YES and _YES_FILL,
# at most _YES_WORDS words, and no refusal anywhere in it
_YES = ("да", "ага", "ок", "ok", "okay", "yes", "можно", "бери", "забирай", "разрешаю", "давай", "угу", "+")
_YES_FILL = ("конечно", "пожалуйста", "ну", "же")
_YES_WORDS = 4
# a refusal: any of these words anywhere, or one of the phrases
_NO = ("нет", "неа", "no", "не", "нельзя", "отказ", "стоп", "отмена", "позже", "потом", "подожди",
       "погоди", "рано", "запрещаю", "nope", "not")
_NO_PHRASES = ("не сейчас", "не надо", "не бери", "не трогай")


def _words(text: str) -> tuple[str, list[str]]:
    t = " ".join(text.lower().replace("ё", "е").split())
    words = [w.strip(".,!?:;—–-…«»\"'()") for w in t.split()]
    return t, [w for w in words if w]


def answer_kind(text: Any) -> str:
    """The owner's answer to a question: ``yes`` — a short whole «да» (only that gives leave),
    ``no`` — any refusal in it («да нет», «давай не сейчас», «можно позже» are refusals),
    ``other`` — anything else."""
    if not isinstance(text, str):
        return "other"
    t, words = _words(text)
    if any(w in _NO for w in words) or any(p in t for p in _NO_PHRASES):
        return "no"
    if (words and len(words) <= _YES_WORDS and words[0] in _YES
            and all(w in _YES or w in _YES_FILL for w in words[1:])):
        return "yes"
    return "other"


def said_yes(text: Any) -> bool:
    """The owner's answer is an explicit «да» (answer_kind): only that gives leave."""
    return answer_kind(text) == "yes"


def said_no(text: Any) -> bool:
    """The owner's answer reads as a refusal (answer_kind): no leave, whatever a role thinks it means."""
    return answer_kind(text) == "no"


# ---------------------------------------------------------------- the terms of the owner's «да»
# one source of how long and for how many uses a «да» gives leave: single calls of one body, or one
# package; the question's text and partner_brief.perms.how say it from here
LEAVE_TERMS = {"call": {"max_age_s": 1800.0, "uses": 3}, "package": {"max_age_s": 3600.0, "uses": 1}}
APPROVED_MAX_AGE = LEAVE_TERMS["call"]["max_age_s"]        # s: a «да» gives leave to single calls this long
CALL_LEAVE_USES = LEAVE_TERMS["call"]["uses"]              # calls one «да» gives leave to
PACKAGE_LEAVE_MAX_AGE = LEAVE_TERMS["package"]["max_age_s"]   # s: a «да» gives leave to a package this long


def leave_terms(use: str) -> dict:
    """The terms of a «да» for ``use`` (``call`` / ``package``): ``{max_age_s, uses}`` (a copy)."""
    if use not in LEAVE_TERMS:
        raise PartnerError("bad_args", "use: must be call or package")
    return dict(LEAVE_TERMS[use])


def _plural(n: int, one: str, few: str, many: str) -> str:
    if n % 10 == 1 and n % 100 != 11:
        return one
    if 2 <= n % 10 <= 4 and not 12 <= n % 100 <= 14:
        return few
    return many


def leave_terms_text(use: str) -> str:
    """How the owner reads the terms of his «да»: «да» — на 30 минут, 3 действия."""
    t = leave_terms(use)
    mins = int(t["max_age_s"] // 60)
    head = f"«да» — на {mins} {_plural(mins, 'минуту', 'минуты', 'минут')}"
    if use == "package":
        return head + (", один пакет" if t["uses"] == 1 else f", {t['uses']} пакета")
    n = t["uses"]
    return head + (", одно действие" if n == 1 else f", {n} {_plural(n, 'действие', 'действия', 'действий')}")


# ---------------------------------------------------------------- the epoch of the save's timeline
def epoch(data: dict) -> int:
    """The number of the save's timeline: it grows when the save is loaded (new_epoch); a «да» given
    in another timeline gives no leave."""
    e = data.get("epoch")
    return e if isinstance(e, int) and not isinstance(e, bool) and e >= 0 else 0


def new_epoch(data: dict, tick: int | None) -> int:
    """The save was loaded: a new timeline. Every open question is to be asked again (``reask``):
    its marks in the event stream and in chat are dropped, so no message binds to it until it is
    said again (mark_asked)."""
    e = epoch(data) + 1
    data["epoch"] = e
    data["epoch_tick"] = tick if isinstance(tick, int) and not isinstance(tick, bool) else None
    v = data.get("questions")
    for qs in (v.values() if isinstance(v, dict) else ()):
        for q in (qs if isinstance(qs, list) else ()):
            if isinstance(q, dict) and q.get("status") == "open":
                q["reask"] = True
                for k in ("seq", "tick", "chat_n", "chat_seq"):
                    q.pop(k, None)
    return e


def reask_list(data: dict, helper: str) -> list[dict]:
    """The open questions of ``helper`` to say again after a load of the save (copies)."""
    return [dict(q) for q in open_questions(data, helper) if q.get("reask")]


# ---------------------------------------------------------------- the owner's leave
def _answer_problem(data: dict, q: dict, max_age: float | None, at: float | None) -> str | None:
    """Why the owner's answer to ``q`` gives no leave (None — it does): the question is answered
    with an explicit «да», in this timeline, not longer ago than ``max_age``."""
    qid = q.get("id")
    if q.get("status") == "withdrawn":
        return (f"approved: вопрос {qid} хозяин снял («забудь»): разрешения нет; спроси заново, если "
                "это ещё нужно")
    if q.get("status") != "answered":
        return (f"approved: на вопрос {qid} хозяин ещё не ответил ({q.get('status')}); дождись ответа "
                "(answer или поручение с answer_to)")
    if q.get("epoch", 0) != epoch(data):
        return f"approved: ответ на {qid} дан до загрузки сейва; спроси заново"
    if not said_yes(q.get("said")):
        return (f"approved: ответ хозяина на {qid} — не явное «да» ({q.get('said')!r}): забирать нельзя; "
                "спроси заново")
    if max_age is not None:
        t = now() if at is None else at
        ans = q.get("answered_at")
        if not isinstance(ans, (int, float)) or t - ans > max_age or t < ans - 60:
            return (f"approved: ответ хозяина на {qid} старше {int(max_age // 60)} минут; "
                    "спроси заново")
    return None


def leave_problem(data: dict, scope: str, pkg: dict, order_tick: Any, at: float | None = None,
                  max_age: float | None = None, *, helper: str | None = None) -> str | None:
    """Why the package may not go with the owner's leave (None — it may): ``approved`` names a
    question of ``scope`` about one package (``use`` package), asked with the package's ``order``
    and naming what to allow (``perm``), bound to no other body than ``helper``; the owner answered
    it in this timeline with an explicit «да»; with ``max_age`` the answer is not older than that
    (seconds, at ``at`` or now)."""
    qid, oid = pkg.get("approved"), pkg.get("order")
    if not isinstance(qid, str) or not isinstance(oid, str):
        return "approved: a step takes from the owner — the package needs order and approved (q<N>)"
    q = next((x for x in questions_of(data, scope) if x["id"] == qid), None)
    if q is None:
        return f"approved: нет вопроса {qid} (partner_ledger list → questions)"
    if q.get("use") == "call":
        return (f"approved: вопрос {qid} — об отдельных действиях тела, не о пакете; для пакета спроси "
                "хозяина заново")
    b = q.get("bind")
    if isinstance(b, dict) and b.get("helper") is not None and b.get("helper") != helper:
        return f"approved: вопрос {qid} — о другом помощнике ({b.get('helper')}); спроси заново"
    if q.get("order") != oid:
        return (f"approved: вопрос {qid} не про поручение {oid}; разрешение даёт только вопрос с order: "
                f"partner_ledger{{action:\"ask\", order:\"{oid}\"}}")
    why = _answer_problem(data, q, max_age, at)
    if why is not None:
        return why
    if not leave_keys(q):
        return f"approved: вопрос {qid} не называет, что разрешить; спроси заново с perm"
    return None


def leave_keys(q: dict | None) -> list[str]:
    """The permission keys the owner's «да» to question ``q`` lifts (``perm`` of the question)."""
    v = q.get("perm") if isinstance(q, dict) else None
    if isinstance(v, list) and v and all(isinstance(k, str) for k in v):
        return list(v)
    return []


def package_leave_keys(data: dict, scope: str, pkg: dict) -> list[str]:
    """The keys the leave of an approved package lifts: the question's ``perm`` only (none without it)."""
    qid = pkg.get("approved")
    q = next((x for x in questions_of(data, scope) if x["id"] == qid), None)
    return leave_keys(q)


def package_bind_problem(data: dict, scope: str, qid: str, pid: str | None) -> str | None:
    """One «да» is one use: a question that gave leave to single calls gives none to a package, and
    a question bound to a package gives none to another one — open or finished; only a package
    the strategist cancelled before it ever went to the mod frees it (its corrected copy may take
    the leave).
    ``pid`` — the package asking (None — a new one)."""
    q = next((x for x in questions_of(data, scope) if x["id"] == qid), None)
    if q is None:
        return f"approved: нет вопроса {qid} (partner_ledger list → questions)"
    used = q.get("uses")
    if isinstance(used, int) and not isinstance(used, bool) and used > 0:
        return (f"approved: разрешение по {qid} уже использовано для отдельных вызовов; для пакета "
                "спроси хозяина заново")
    bound = q.get("package")
    if isinstance(bound, str) and bound != pid and not _never_ran(data, bound):
        return (f"approved: разрешение по {qid} уже отдано пакету {bound}; один ответ хозяина — "
                "один пакет; спроси заново")
    if pid is not None and bound != pid:
        return f"approved: разрешение по {qid} не этого пакета ({pid})"
    return None


def _never_ran(data: dict, pid: str) -> bool:
    """The package ``pid`` was cancelled before any of its plan went to the mod (never sent nor
    being sent: no ``job``, no ``posting_*``, no run); a package not found any more (pruned from
    history) counts as one that ran."""
    for p in data["packages"] + data["history"]:
        if isinstance(p, dict) and p.get("id") == pid:
            return (p.get("status") == "cancelled"
                    and all(p.get(k) is None
                            for k in ("job", "posting_at", "posting_from", "started_tick", "runs")))
    return False


def bind_package(data: dict, scope: str, qid: str, pid: str) -> None:
    q = next((x for x in questions_of(data, scope) if x["id"] == qid), None)
    if q is not None:
        q["package"] = pid


def find_question(data: dict, qid: str, scopes) -> tuple[str, dict] | None:
    """The question ``qid`` in the first of ``scopes`` that holds it -> (scope, question)."""
    for sc in scopes:
        for q in questions_of(data, sc):
            if q["id"] == qid:
                return sc, q
    return None


def _bind_problem(data: dict, q: dict, oid: str | None, helper: str | None, do: str | None,
                  target: str | None, task: str | None) -> str | None:
    """Why the «да» to ``q`` is not for this call: another use, body, action, target, order or task."""
    qid = q.get("id")
    if q.get("use") != "call":
        return (f"approved: вопрос {qid} не об отдельных действиях тела; спроси заново с use call и bind "
                "(тело и действие)")
    b = q.get("bind")
    if not isinstance(b, dict) or not isinstance(b.get("helper"), str) or not isinstance(b.get("do"), str):
        return f"approved: вопрос {qid} не называет тело и действие; спроси заново с bind"
    if b["helper"] != helper:
        return f"approved: «да» на {qid} дано для {b['helper']}, не для {helper}; спроси заново"
    if b["do"] != do:
        return f"approved: «да» на {qid} дано на {b['do']}, не на {do}; спроси заново"
    if b.get("target") is not None and b["target"] != target:
        return f"approved: «да» на {qid} дано на цель {b['target']}, не на {target}; спроси заново"
    if q.get("order") is not None and q.get("order") != oid:
        return f"approved: вопрос {qid} про поручение {q.get('order')}, не про {oid}"
    if q.get("task") is not None:
        if q.get("task") != task:
            return f"approved: вопрос {qid} про задание {q.get('task')}, не про {task}"
        found = find_task(data, q["task"], [helper])
        if found is None or found[1].get("status") != "open":
            return f"approved: задание {q['task']} у {helper} уже закрыто; спроси заново"
    return None


def call_leave_problem(data: dict, scopes, qid: str, oid: str | None = None, at: float | None = None, *,
                       helper: str | None = None, do: str | None = None, target: str | None = None,
                       task: str | None = None) -> str | None:
    """Why a single call (act, plan, reflexes) may not go with the owner's leave (None — it may):
    the question (in the caller's own ``scopes``) asks about single calls of ``helper`` — that
    action ``do`` and, when it names one, that ``target`` (call_target) — and about that order
    ``oid`` or that open task ``task`` when it names them; it names the permissions (``perm``); the
    owner answered it in this timeline with an explicit «да», not longer ago than LEAVE_TERMS
    call; its leave is not used up and is no package's. Without the body and the action of the
    call nothing goes."""
    found = find_question(data, qid, scopes)
    if found is None:
        return f"approved: нет вопроса {qid} (partner_ledger list → questions)"
    _, q = found
    terms = LEAVE_TERMS["call"]
    if not isinstance(helper, str) or not isinstance(do, str):
        return f"approved: не названы тело и действие вызова для вопроса {qid}; разрешения нет"
    why = _bind_problem(data, q, oid, helper, do, target, task)
    if why is not None:
        return why
    why = _answer_problem(data, q, terms["max_age_s"], at)
    if why is not None:
        return why
    if not leave_keys(q):
        return (f"approved: вопрос {qid} не называет, что разрешить; спроси заново с perm — ключи "
                "разрешений из partner_brief.perms.ask (например perm:[\"take_lines\"])")
    if q.get("package"):
        return (f"approved: разрешение по {qid} отдано пакету {q['package']}; для отдельного вызова "
                "спроси хозяина заново")
    used = q.get("uses")
    if isinstance(used, int) and not isinstance(used, bool) and used >= terms["uses"]:
        return (f"approved: разрешение по {qid} уже использовано ({terms['uses']} "
                f"{_plural(terms['uses'], 'вызов', 'вызова', 'вызовов')}); спроси хозяина заново")
    return None


def take_call_leave(data: dict, scopes, qid: str, oid: str | None = None, at: float | None = None, *,
                    helper: str | None = None, do: str | None = None, target: str | None = None,
                    task: str | None = None) -> list[str] | str:
    """Check the leave of one call (``call_leave_problem``) and use it once: -> the permission keys
    it lifts, or the reason it may not go (a string; nothing is changed then). A call the mod did
    not take gives its use back (give_back_call_leave)."""
    why = call_leave_problem(data, scopes, qid, oid, at, helper=helper, do=do, target=target, task=task)
    if why is not None:
        return why
    _, q = find_question(data, qid, scopes)
    used = q.get("uses")
    q["uses"] = (used if isinstance(used, int) and not isinstance(used, bool) and used > 0 else 0) + 1
    return leave_keys(q)


def give_back_call_leave(data: dict, scopes, qid: str) -> bool:
    """The mod did not take the call a use of the leave was spent on (the game paused before it was
    sent, the mod answered ok:false): the use comes back. Never after a lost answer (the mod may
    have done it). True — a use came back."""
    found = find_question(data, qid, scopes)
    if found is None:
        return False
    q = found[1]
    used = q.get("uses")
    if not isinstance(used, int) or isinstance(used, bool) or used <= 0:
        return False
    q["uses"] = used - 1
    r = q.get("returned")
    q["returned"] = (r if isinstance(r, int) and not isinstance(r, bool) and r > 0 else 0) + 1
    return True


# ---------------------------------------------------------------- the owner's orders
ORDERS_TAKEN_KEEP = 20      # taken orders kept per inbox
_ORDER_NUM_RE = re.compile(r"^o([0-9]{1,9})$")


def _order_numbers(v: Any) -> Iterator[int]:
    """Every number of an order id ``o<N>`` among the values of the file."""
    if isinstance(v, str):
        m = _ORDER_NUM_RE.match(v)
        if m:
            yield int(m.group(1))
    elif isinstance(v, dict):
        for x in v.values():
            yield from _order_numbers(x)
    elif isinstance(v, list):
        for x in v:
            yield from _order_numbers(x)


def next_order_id(data: dict) -> str:
    """A new id of an owner's order (``o<N>``), unique across restarts of the server: the counter
    lives in the file (``onext``) and never falls behind an id the file already names. Call it in
    the same ``mutate`` as everything that names the new id."""
    n = data.get("onext")
    n = n if isinstance(n, int) and not isinstance(n, bool) and n > 0 else 1
    seen = max(_order_numbers({k: v for k, v in data.items() if k != "onext"}), default=0)
    n = max(n, seen + 1)
    data["onext"] = n + 1
    return f"o{n}"


def _boxes(v: Any, keep: int | None) -> dict[str, list[dict]]:
    out: dict[str, list[dict]] = {}
    if not isinstance(v, dict):
        return out
    for box, items in v.items():
        if not isinstance(box, str) or not (box == "*" or HELPER_RE.match(box)) or not isinstance(items, list):
            continue
        got = [json.loads(json.dumps(o)) for o in items if isinstance(o, dict)]
        out[box] = got[-keep:] if keep is not None else got
    return out


def save_orders(data: dict, inbox: dict[str, list[dict]], taken: dict[str, list[dict]]) -> None:
    """The owner's orders of the inboxes (open ones and the last taken ones, keys — helper ids and
    ``"*"``) go into the file with this timeline's epoch: a restart of the server finds them."""
    data["orders"] = {"inbox": _boxes(inbox, None), "taken": _boxes(taken, ORDERS_TAKEN_KEEP),
                      "epoch": epoch(data), "at": now()}


def load_orders(data: dict) -> tuple[dict[str, list[dict]], dict[str, list[dict]]]:
    """The inboxes kept in the file -> (open, taken), copies; orders of another timeline (the save
    was loaded since) or a broken record -> ({}, {})."""
    v = data.get("orders")
    if (not isinstance(v, dict) or v.get("epoch", 0) != epoch(data) or not isinstance(v.get("inbox"), dict)
            or not isinstance(v.get("taken"), dict)):
        return {}, {}
    return _boxes(v["inbox"], None), _boxes(v["taken"], ORDERS_TAKEN_KEEP)


# ---------------------------------------------------------------- the owner's request to restart
def rescale_of(data: dict) -> dict | None:
    """The owner's open request to restart the roles on ``n`` helpers (None — none)."""
    r = data.get("rescale")
    if isinstance(r, dict) and isinstance(r.get("n"), int) and not isinstance(r.get("n"), bool):
        return r
    return None


def set_rescale(data: dict, n: int, tasks: list, src: str, tick: int | None,
                seq: int | None = None, owner_said: str | None = None) -> dict:
    """A new request replaces the old one: the owner's last word counts."""
    r = {"n": n, "tasks": list(tasks), "from": src, "tick": tick, "at": now()}
    if seq is not None:
        r["seq"] = seq
    if isinstance(owner_said, str):
        r["owner_said"] = owner_said[:500]
    data["rescale"] = r
    return dict(r)


def clear_rescale(data: dict) -> dict | None:
    r = rescale_of(data)
    data.pop("rescale", None)
    return r


# ---------------------------------------------------------------- the strategist's tasks to a pilot
def tasks_of(data: dict, helper: str) -> list[dict]:
    v = data.get("tasks")
    ts = v.get(helper) if isinstance(v, dict) else None
    return [t for t in ts if isinstance(t, dict) and isinstance(t.get("id"), str)] if isinstance(ts, list) else []


def open_tasks(data: dict, helper: str) -> list[dict]:
    return [t for t in tasks_of(data, helper) if t.get("status") == "open"]


def _num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def duties(data: dict, helper: str) -> list[dict]:
    """Open standing tasks (``duty`` with ``area``) of a body: they hold it in their area."""
    out = []
    for t in open_tasks(data, helper):
        a = t.get("area")
        c = a.get("center") if isinstance(a, dict) else None
        if (t.get("duty") is True and isinstance(c, dict) and _num(c.get("x")) and _num(c.get("y"))
                and _num(a.get("radius"))):
            out.append(t)
    return out


def task_helpers(data: dict) -> list[str]:
    v = data.get("tasks")
    return [h for h in v if isinstance(h, str) and HELPER_RE.match(h)] if isinstance(v, dict) else []


def give_task(data: dict, helper: str, text: str, duty: bool, area: dict | None,
              tick: int | None) -> dict:
    """A new open task of the strategist for the pilot of ``helper`` (``t<N>``); at most
    TASKS_OPEN_MAX open per body. The text is the strategist's: data for the pilot, never the
    owner's word."""
    if len(open_tasks(data, helper)) >= TASKS_OPEN_MAX:
        raise PartnerError("limit", f"at most {TASKS_OPEN_MAX} open tasks per helper; cancel one or wait "
                                    "for the pilot's report")
    n = int(data.get("tnext", 1)) if isinstance(data.get("tnext"), int) else 1
    data["tnext"] = n + 1
    t = {"id": f"t{n}", "from": "strategist", "text": text, "duty": bool(duty), "tick": tick,
         "status": "open", "at": now()}
    if area is not None:
        t["area"] = {"center": dict(area["center"]), "radius": area["radius"]}
    ts = _side(data, "tasks").setdefault(helper, [])
    ts.append(t)
    _keep_tasks(data, helper)
    return dict(t)


def find_task(data: dict, tid: str, helpers=None) -> tuple[str, dict] | None:
    """The task ``tid`` -> (its helper, the task); ``helpers`` — where to look (None — everywhere)."""
    for h in (task_helpers(data) if helpers is None else helpers):
        for t in tasks_of(data, h):
            if t["id"] == tid:
                return h, t
    return None


def cancel_task(data: dict, helper: str, tid: str, tick: int | None) -> dict:
    """Take an open task of ``helper`` off (the strategist: the need is over)."""
    found = find_task(data, tid, [helper])
    if found is None:
        raise PartnerError("not_found", f"id: no task {tid}")
    t = found[1]
    if t.get("status") != "open":
        raise PartnerError("bad_args", f"id: task {tid} is already {t.get('status')}")
    t.update(status="cancelled", closed_tick=tick, closed_at=now())
    _keep_tasks(data, helper)
    return dict(t)


def close_tasks(data: dict, helper: str, by: str, tick: int | None) -> list[dict]:
    """Close every open task of ``helper`` (``cancelled``, ``by``: ``owner`` — his «хватит» or his
    word to drop the task, ``reloaded`` — the save was loaded, ``helper_lost`` — the body is gone)."""
    out = []
    for t in open_tasks(data, helper):
        t.update(status="cancelled", by=by, closed_tick=tick, closed_at=now())
        out.append(dict(t))
    if out:
        _keep_tasks(data, helper)
    return out


def report_task(data: dict, helper: str, tid: str, status: str, text: str, tick: int | None) -> dict:
    """The pilot's report on an open task of its own body: it closes the task (a duty too — the
    need is over or the body cannot hold it). ``no_tool`` also goes to ``missing_tools``."""
    found = find_task(data, tid, [helper])
    if found is None:
        raise PartnerError("not_found", f"report.id: no task {tid} of this helper")
    t = found[1]
    if t.get("status") != "open":
        raise PartnerError("bad_args", f"report.id: task {tid} is already {t.get('status')}")
    t.update(status=status, report={"status": status, "text": text, "tick": tick}, closed_tick=tick,
             closed_at=now())
    if status == "no_tool":
        mt = data.get("missing_tools")
        if not isinstance(mt, list):
            mt = data["missing_tools"] = []
        mt.append({"text": text, "tick": tick, "task": tid, "helper": helper,
                   "task_text": str(t.get("text", ""))[:200]})
        del mt[:-MISSING_TOOLS_MAX]
    _keep_tasks(data, helper)
    return dict(t)


def missing_tools(data: dict, helper: str | None = None) -> list[dict]:
    """The last «no_tool» reports (of ``helper`` only, when given), oldest first."""
    mt = data.get("missing_tools")
    out = [m for m in mt if isinstance(m, dict)] if isinstance(mt, list) else []
    return [m for m in out if helper is None or m.get("helper") == helper]


def _keep_tasks(data: dict, helper: str) -> None:
    ts = _side(data, "tasks").get(helper)
    if not isinstance(ts, list):
        return
    opened = [t for t in ts if isinstance(t, dict) and t.get("status") == "open"]
    closed = [t for t in ts if isinstance(t, dict) and t.get("status") != "open"][-TASKS_KEEP:]
    keep = {id(t) for t in opened + closed}
    ts[:] = [t for t in ts if id(t) in keep]


SEARCH_RADIUS_DEFAULT = 64      # get_items / collect look for storages this far when the step names no radius
_POINT_KEYS = ("to", "pos", "position", "anchor", "center", "near", "from")


def _point(v: Any) -> dict | None:
    if isinstance(v, dict) and _num(v.get("x")) and _num(v.get("y")):
        return {"x": v["x"], "y": v["y"]}
    if isinstance(v, dict) and isinstance(v.get("pos"), dict):      # a target / an end {pos, ...}
        return _point(v["pos"])
    return None


def _step_points(a: dict) -> list[dict]:
    """The places one step's arguments name: points, a target's place, the corners of an area,
    the points a line goes through."""
    pts = [_point(a.get(k)) for k in _POINT_KEYS]
    pts.append(_point(a.get("target")))
    ar = a.get("area")
    if isinstance(ar, dict):
        lt, rb = _point(ar.get("left_top")), _point(ar.get("right_bottom"))
        if lt is not None and rb is not None:
            pts += [lt, rb, {"x": lt["x"], "y": rb["y"]}, {"x": rb["x"], "y": lt["y"]}]
    via = a.get("via")
    if isinstance(via, list):
        pts += [_point(v) for v in via]
    return [p for p in pts if p is not None]


def package_reach(pkg: dict) -> list[tuple[dict, float]]:
    """Where a package may take the body: (place, radius) — its anchor and every place its steps
    name (radius 0); the search circle of get_items / collect (``args.radius``, by default
    SEARCH_RADIUS_DEFAULT; get_items mines by hand at least that far too) and of mine around the
    step's centre or the package's anchor; a step to the owner (``"player"``, ``near: "player"``)
    goes wherever he is (an endless radius)."""
    anchor = _point(pkg.get("anchor"))
    out: list[tuple[dict, float]] = [(anchor, 0.0)] if anchor is not None else []
    here = anchor or {"x": 0, "y": 0}
    for s in pkg.get("steps") if isinstance(pkg.get("steps"), list) else []:
        if not isinstance(s, dict):
            continue
        a = s.get("args") if isinstance(s.get("args"), dict) else {}
        out += [(p, 0.0) for p in _step_points(a)]
        if any(a.get(k) == "player" for k in ("to", "near", "target")):
            out.append((here, math.inf))
        do = s.get("do")
        if do in ("get_items", "collect", "mine"):
            r = float(a["radius"]) if do != "mine" and _num(a.get("radius")) else float(SEARCH_RADIUS_DEFAULT)
            if do == "get_items":
                r = max(r, float(SEARCH_RADIUS_DEFAULT))
            c = _point(a.get("center")) or _point(a.get("near")) or anchor
            if c is not None and not (do == "mine" and isinstance(a.get("target"), dict)):
                out.append((c, r))
    return out


def package_outside(pkg: dict, center: dict, radius: float) -> bool:
    """The package may take the body out of the circle ``center`` / ``radius``: a place of its steps
    or the search circle of a get_items / collect step reaches beyond it."""
    c = _point(center)
    if c is None or not _num(radius):
        return False
    for p, r in package_reach(pkg):
        if math.hypot(p["x"] - c["x"], p["y"] - c["y"]) + r > radius:
            return True
    return False


def duty_blocking(data: dict, helper: str, pkg: dict) -> dict | None:
    """The open duty of ``helper`` the package would take the body away from (None — none): a place
    of the package or the search circle of its get_items / collect reaches farther than
    ``area.radius + DUTY_SLACK`` from the duty's centre."""
    for t in duties(data, helper):
        if package_outside(pkg, t["area"]["center"], t["area"]["radius"] + DUTY_SLACK):
            return t
    return None
