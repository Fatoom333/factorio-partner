"""The package bridge: the server starts the strategist's packages and checks them, without a model
turn (docs/MCP.md «Пакеты стройки», docs/EVENTS.md «Пакеты стройки»).

Every ``step`` (the server runs one every ``INTERVAL`` seconds) goes over the helpers that have open
packages in the ledger of the save:

1. Reads the helper's events after its own cursor: ``plan_done`` of the package's plan ends the
   run (``done`` → ``verifying``; cancelled → ``paused``; any other failure → ``failed``);
   ``owner_stop`` / ``owner_resume`` / ``reflex_resumed`` follow the owner's word and the return
   after a flight or an evacuation (``evacuate_started`` marks the cut as ``evacuate``: the mod
   posts the plan again itself once the area is quiet; a plan it posts for a package that is gone or
   already resumed is cancelled).
2. ``verifying``: once the game is ``VERIFY_TICKS`` past the end of the plan, measures the checks
   with the same reads an agent has (``stock``, ``rates``, ``ghosts``) → ``package_verified`` or
   ``package_unmet``.
3. No package of the helper runs: if the game is not paused, the body has a live pilot and is free
   (no job, empty queue, idle a moment, no open task of the strategist), the owner's hold is not
   set, no open order of the owner waits (in the body's inbox or the shared one) and no package
   stands stopped past the bridge (``cancelled``, ``cancel_all``) and no standing task of the
   strategist (``duty`` with an area) or guard the owner set with his button keeps the body away
   from the package's points, the next package is claimed in the file (``queued`` → ``posting``,
   compare-and-set) and goes to the mod as one ``plan`` job (a long one — as a ``blob`` sent with
   ``blob_put``).

A new large order of the owner (``partner_order{size:"large"}``) lets the running package finish
its current step (``cancel{at_boundary}``) and pauses it; it goes on from the next step once the
packages for the new order are done — or from the last run of steps that bring items (get_items,
collect, extract) before it, when there is one (``validate.restart_step``). An urgent small order
pauses it the same way, and it comes back first once the pilot took that order and the body is
idle again. A new package (``put``) always starts from its first step.

Every end of a package (``package_verified`` / ``package_unmet`` / ``package_failed`` /
``package_cancelled``) carries ``say``: one line in Russian the voice can tell the owner.

A package put with the owner's leave (``order`` + ``approved``, checked again when it goes) runs as a
plan with ``owner_ok``: its steps the owner's settings put at «спросить» are allowed by that leave.

The bridge changes nothing in the game that an agent could not: it only queues ``plan`` jobs of
ordinary actions, cancels them and reads — honesty rules of PROTOCOL §6 hold for every step.
"""
from __future__ import annotations

import asyncio
import inspect
import json
import logging
import math
import os
import time
from typing import TYPE_CHECKING, Any

from . import ledger as L
from . import roles as R
from . import validate as V
from .errors import GAME_PAUSED, TRANSPORT_TIMEOUT, PartnerError

if TYPE_CHECKING:
    from .core import Core

log = logging.getLogger("factorio_partner.orders")

INTERVAL = 2.0              # s between bridge steps
VERIFY_TICKS = 2 * 60 * 60  # the checks are measured 2 minutes of game time after plan_done
IDLE_GRACE_TICKS = 120      # the body has been idle at least this long (the pilot's own next act first)
ORDER_GATE_TICKS = 10 * 60 * 60  # an open order of the owner younger than this holds new packages
ACK_GRACE_TICKS = 10 * 60   # a small order just taken by the pilot holds new packages this long more
STOP_WINDOW_TICKS = 120     # plan_done{cancelled} this close after owner_stop is the owner's stop
STOP_TEXT = "stopped by owner"  # the mod's text of a job cut by the owner's word (owner_words.do_stop)
POSTING_STALE_S = 60.0      # s: a package left in ``posting`` this long by a dead process is checked
FLEE_RETURN_TICKS = 150 * 60  # a plan cancelled by a flight comes back within this (EVENTS.md «flee»)
# a plan cut by an evacuation comes back after it: return_after_s ≤ 1800 s of quiet plus the
# evacuation and the retreat themselves (EVENTS.md «evacuate»)
EVAC_RETURN_TICKS = (1800 + 600) * 60
NOTE_EVERY = 30.0           # s: strategist_note wakes the voice of a helper at most this often
STATE_CHECK_S = 15.0        # s: a running package is checked against the body's state this often
HELLO_EVERY_S = 5.0         # s: a fresh tick for verifying packages
POST_TRIES = 5              # transient failures to start a package before it fails
VERIFY_TRIES = 3            # failed measurements before a package is unmet
EVENT_PAGES = 5
TRANSIENT = (TRANSPORT_TIMEOUT, GAME_PAUSED, "internal")
# paused this way, a package holds every other one until the strategist resumes or cancels it: the
# body was stopped past the bridge (partner_cancel, replace) and must not go on by itself
HOLDING_REASONS = ("cancelled", "cancel_all", "evacuate")
# paused this way, a package comes back by itself once the order that cut it was taken
RETURNING_REASONS = ("urgent", "owner_order")
_POSTING_FIELDS = ("posting_from", "posting_by", "posting_at", "posting_seq")
# fields of a pause, dropped when the package runs again
_PAUSE_FIELDS = dict(paused_reason=None, paused_for=None, paused_by=None, pausing_reason=None,
                     cut_by=None, stop_seq=None)
TICK_SAVE_EVERY_S = 10.0    # s: the newest tick the save was seen at goes beside its packages file
LOST_CHECK_S = 30.0         # s: a body that answers no_helper is looked up in helper_list this often
# the roles a package's end goes to (the voice tells the owner with ``say``)
END_ROLES = (R.PILOT, R.STRATEGIST, R.VOICE)
WAIT_ROLES = (R.VOICE, R.STRATEGIST)
CANCEL_BY = ("owner", "strategist", "pilot", "server")
NAME_SAY_MAX = 60

_FAIL_TEXT = {"needs_owner_ok": "нужно твоё разрешение", "owner_forbids": "запрещено в настройках мода",
              "no_items": "не хватило предметов", "path_failed": "не нашёл дорогу",
              "reserved": "место занято другим помощником"}
_CANCEL_TEXT = {"owner": "по твоему слову", "strategist": "стратег передумал",
                "pilot": "тело не может это сделать"}
_SERVER_WHY = {"helper_lost": "тело пропало", "order_forgotten": "поручение забыто",
               "no_pilot": "у тела нет пилота"}


def _plain(v: Any, limit: int) -> str:
    """Text for the owner's chat: one line, no square brackets (chat tags), at most ``limit``."""
    s = " ".join(str(v if v is not None else "").split())
    s = s.replace("[", "(").replace("]", ")")
    return s[:limit]


def _num_text(v: Any) -> str:
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return "?"
    return str(int(v)) if float(v).is_integer() else f"{v:.1f}"


def say_name(p: dict) -> str:
    return _plain(p.get("name") or p.get("id") or "пакет", NAME_SAY_MAX) or "пакет"


def say_verified(p: dict) -> str:
    return f"Готово: {say_name(p)}."


def _check_text(c: dict) -> str:
    kind = c.get("kind")
    if c.get("error"):
        return f"не удалось измерить {_plain(kind, 20)} ({_plain(c.get('error'), 30)})"
    if kind == "ghosts":
        return f"не больше {_num_text(c.get('at_most', 0))}, есть {_num_text(c.get('value'))}"
    return (f"нужно не меньше {_num_text(c.get('at_least'))} {_plain(c.get('item'), 60)}, "
            f"есть {_num_text(c.get('value'))}")


def say_unmet(p: dict, checks: list) -> str:
    bad = next((c for c in checks if isinstance(c, dict) and not c.get("ok")), None)
    tail = _check_text(bad) if bad is not None else "проверка не сошлась"
    return f"{say_name(p)}: план прошёл, но проверка не сошлась — {tail}."


def say_failed(p: dict, code: Any, at: Any = None) -> str:
    code = code if isinstance(code, str) else "failed"
    why = _FAIL_TEXT.get(code)
    if why is None:
        why = f"шаг {at}: {_plain(code, 40)}" if _is_int(at) else _plain(code, 40)
    return f"Не вышло: {say_name(p)} — {why}."


def say_cancelled(p: dict, by: str, why: str | None = None) -> str:
    if by == "server":
        text = _SERVER_WHY.get(why or "", _plain(why or "сервер", 40))
    else:
        text = _CANCEL_TEXT.get(by, by)
    return f"Снял «{say_name(p)}»: {text}."


def say_leave_expired(p: dict) -> str:
    return f"«{say_name(p)}» ждёт: твоё «да» устарело, спрошу снова."


def say_guard(p: dict) -> str:
    return f"«{say_name(p)}» ждёт: ты велел охранять здесь, а стройка далеко."


def _xy(v: Any) -> dict | None:
    if isinstance(v, dict):
        x, y = v.get("x"), v.get("y")
    elif isinstance(v, (list, tuple)) and len(v) == 2:
        x, y = v
    else:
        return None
    ok = all(isinstance(a, (int, float)) and not isinstance(a, bool) and math.isfinite(a) for a in (x, y))
    return {"x": float(x), "y": float(y)} if ok else None


def guard_area(st: dict) -> tuple[dict, float, dict] | None:
    """The guard the owner set with his button (``state.evacuate`` with ``owner``) -> (centre,
    half-diagonal, box); None — no such guard."""
    ev = st.get("evacuate") if isinstance(st, dict) else None
    if not isinstance(ev, dict) or ev.get("owner") is not True:
        return None
    box = ev.get("box")
    if isinstance(box, dict):
        lt, rb = _xy(box.get("left_top")), _xy(box.get("right_bottom"))
    elif isinstance(box, (list, tuple)) and len(box) == 2:
        lt, rb = _xy(box[0]), _xy(box[1])
    else:
        return None
    if lt is None or rb is None:
        return None
    center = {"x": (lt["x"] + rb["x"]) / 2, "y": (lt["y"] + rb["y"]) / 2}
    radius = math.hypot(rb["x"] - lt["x"], rb["y"] - lt["y"]) / 2
    return center, radius, {"left_top": lt, "right_bottom": rb}


def _is_int(v: Any) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def _as_list(v: Any) -> list:
    return v if isinstance(v, list) else []


def resume_step(data: dict, base: int) -> int | None:
    """The step a cut plan goes on from: the cut step itself (``f`` at ``at``), else the first step
    that never began (``s``); None — every step has run."""
    marks = data.get("marks") if isinstance(data.get("marks"), str) else ""
    at = data.get("at")
    if _is_int(at) and 1 <= at <= len(marks) and marks[at - 1] == "f":
        return at
    i = marks.find("s")
    if i >= 0:
        return i + 1
    if not marks and _is_int(at):
        return at
    return None if marks else base


def _stopped_by_owner(d: dict) -> bool:
    """plan_done of a plan cut by the owner's «стоп» / «иди сюда»: the mod sends it before owner_stop."""
    texts = [d.get("text")] + [f.get("text") for f in _as_list(d.get("failures")) if isinstance(f, dict)]
    return any(isinstance(t, str) and STOP_TEXT in t for t in texts)


def _plan_summary(d: dict) -> dict:
    out = {k: d[k] for k in ("status", "code", "text", "at", "steps", "done", "failed", "skipped", "marks")
           if k in d and isinstance(d[k], (str, int, float, bool))}
    if isinstance(out.get("text"), str):
        out["text"] = out["text"][:300]
    fails = d.get("failures")
    if isinstance(fails, list):
        out["failures"] = [{k: f[k] for k in ("step", "do", "code", "text") if k in f}
                           for f in fails[:3] if isinstance(f, dict)]
    return out


class PackageBridge:
    def __init__(self, core: "Core"):
        self.core = core
        self.owner = f"{os.getpid()}-{id(self):x}"
        self.cursors: dict[str, int] = {}
        self.last_stop: dict[str, int] = {}
        self.acked: dict[str, int] = {}      # helper -> tick of the last small order taken (ack)
        self.reconcile = False
        self._state_at: dict[str, float] = {}
        self._hello_at = -1e9
        self._note_sent: dict[str, float] = {}       # helper -> time of the last strategist_note event
        self._note_pending: dict[str, str] = {}      # helper -> the latest note held back by the 30 s limit
        self._posted: dict[str, dict] = {}   # package id -> fields of a started plan not yet written
        self._duty_told: dict[str, str] = {}  # package -> duty task the strategist was told it waits for
        self._stray: dict[str, list[int]] = {}  # helper -> plan jobs the mod resumed for no waiting package
        self.last_stop_seq: dict[str, int] = {}   # helper -> seq of the owner's last «стоп» for it
        self._waits_told: dict[str, tuple] = {}    # helper -> (package, reason) the voice was told it waits for
        self._paused_told: set[str] = set()        # packages told they wait for the paused game
        self._guard_told: dict[str, str] = {}      # package -> the owner's guard it was told it waits for
        self._task_told: dict[str, str] = {}       # package -> the open task it was told it waits for
        self._last_state: dict[str, dict] = {}     # helper -> its last state read by the bridge
        self._lost_at: dict[str, float] = {}       # helper -> when helper_list was last asked about it
        self._gen = 0                              # grows with every load of the save
        self._reload_ids: set[str] | None = None   # packages open when the save was loaded
        self._reconcile_left: set[str] = set()     # helpers whose runs were not yet re-read after a load
        self._top_checked = False                  # the saved tick was compared with the game's once
        self._tick_saved_at = -1e12
        self._reconcile_begun = False
        self._lock = asyncio.Lock()

    # ------------------------------------------------------------------ helpers
    def ledger(self) -> L.Ledger:
        return self.core.ledger()

    def _tick(self) -> int | None:
        t = self.core.bridge.last_tick
        return t if _is_int(t) else None

    def notify(self, helper: str, kind: str, data: dict, roles: tuple[str, ...] = (R.PILOT, R.STRATEGIST),
               loud: bool = True) -> None:
        """A server-made event for the roles of the helper that have called the server, and for the
        shared voice and strategist; ``helper`` roles.SHARED — for the shared roles only. ``loud``
        False — handed over with the next answer of the role's wait, never wakes it."""
        ev = {"seq": self.core.bridge.last_seq, "tick": self.core.bridge.last_tick,
              "helper": None if helper == R.SHARED else helper,
              "kind": kind, "data": data, "loud": loud}
        self.core.notify_roles(helper, ev, roles)

    def _set(self, pid: str, **fields) -> dict | None:
        def fn(d):
            p = L.find(d, pid)
            if p is None:
                return None
            p.update(fields)
            return dict(p)
        return self.ledger().mutate(fn)

    @staticmethod
    def _head(p: dict) -> dict:
        return {"id": p.get("id"), "name": p.get("name")}

    # ------------------------------------------------------------------ the loop
    async def run(self, interval: float = INTERVAL) -> None:
        while True:
            try:
                await self.step()
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001
                log.exception("package bridge step failed")
            try:
                # the owner's settings and his presses in the window, even while no role calls
                await self.core.settings()
                await self.core.panel_poll()
            except asyncio.CancelledError:
                raise
            except PartnerError as e:
                log.info("settings / owner panel: %s", e.code)
            except Exception:  # noqa: BLE001
                log.exception("settings / owner panel failed")
            await asyncio.sleep(interval)

    def on_reload(self) -> None:
        """The save was loaded: the mod's seq started over and the jobs belong to the loaded save.
        Every open package stands (``paused``, reason ``reloaded``) until the strategist has looked
        at the loaded world and resumes it; a run the loaded save still has is checked at the next
        step (``_reconcile``)."""
        self._gen += 1
        self.cursors.clear()
        self.last_stop.clear()
        self.last_stop_seq.clear()
        self.acked.clear()
        self._state_at.clear()
        self._last_state.clear()
        self._waits_told.clear()
        self._paused_told.clear()
        self._stray.clear()
        for f in self._posted.values():
            # a plan sent just before the load went to the timeline that was left
            self._reconcile_left.add(f["helper"])
        self._posted.clear()
        led = self.ledger()
        try:
            ids = {p["id"] for p in led.data()["packages"]
                   if isinstance(p, dict) and isinstance(p.get("id"), str) and p.get("status") in L.OPEN}
            helpers = set(led.helpers())
        except Exception:  # noqa: BLE001
            ids, helpers = set(), set()
        self._reload_ids = (self._reload_ids or set()) | ids
        self._reconcile_left |= helpers
        self._reconcile_begun = False
        self.reconcile = True
        self._save_tick(force=True)
        for h in sorted(helpers):
            try:
                self._pause_reloaded(h)
            except PartnerError as e:
                log.info("packages of %s not paused at the load yet: %s", h, e.code)

    def _pause_reloaded(self, h: str) -> None:
        """Packages of ``h`` open at the load, other than a run (that one needs the body's state):
        ``paused`` / ``reloaded``; the owner's mark of a pause (``paused_by``) stays."""
        ids = self._reload_ids or set()
        tick = self._tick()

        handled: set[str] = set()

        def fn(d):
            out = []
            handled.clear()
            for p in d["packages"]:
                if p.get("helper") != h or p.get("id") not in ids:
                    continue
                handled.add(p["id"])
                st = p.get("status")
                if st == "queued" or (st == "paused" and p.get("paused_reason") != "reloaded") or (
                        st == "posting" and p["id"] not in self._posted):
                    for k in _POSTING_FIELDS:
                        p.pop(k, None)
                    was = p.get("paused_reason") if st == "paused" else None
                    p.update(status="paused", paused_reason="reloaded", paused_tick=tick, pausing_reason=None,
                             cut_by=None, stop_seq=None, evac_tick=None)
                    if was:
                        p["reloaded_from"] = was
                    out.append(dict(p))
            return out
        paused = self.ledger().mutate(fn)
        # paused once: a package the strategist resumes after the load is not paused again
        if self._reload_ids is not None:
            self._reload_ids -= handled
        for q in paused:
            self.notify(h, "package_paused", dict(self._head(q), reason="reloaded",
                                                  from_step=q.get("from_step", 1),
                                                  **({"paused_by": "owner"} if q.get("paused_by") == "owner" else {})))

    def note_event(self, helper: str, text: str) -> None:
        """A new note of the strategist while the owner wants to see his thoughts: the voice is woken
        (``strategist_note``), at most once per NOTE_EVERY seconds per helper; notes in between wait and
        only the latest is sent (``flush_notes``)."""
        t = L.now()
        if t - self._note_sent.get(helper, -1e12) >= NOTE_EVERY:
            self._note_pending.pop(helper, None)
            self._note_sent[helper] = t
            self.notify(helper, "strategist_note",
                        {"text": text, "helper": None if helper == R.SHARED else helper}, roles=(R.VOICE,))
        else:
            self._note_pending[helper] = text

    def drop_pending_note(self, helper: str) -> None:
        self._note_pending.pop(helper, None)

    def flush_notes(self) -> None:
        """Held-back notes whose 30 seconds have passed go out (only if the switch is still on)."""
        for h in list(self._note_pending):
            if L.now() - self._note_sent.get(h, -1e12) < NOTE_EVERY:
                continue
            text = self._note_pending.pop(h)
            if L.thoughts_on(self.ledger().data(), h, self.core._thoughts_default()):
                self.note_event(h, text)

    async def remind_questions(self) -> None:
        """A question unanswered for 10 minutes is said once more in game chat by the server itself; the
        voice sees the reminder (no wake). When the chat fails, the voice is woken to remind the owner
        (only a voice that has called the server: until then it sees the question in partner_brief)."""
        if self.core._rule_waits():
            # the owner's next message must answer the rule question, and no chat goes until then:
            # the reminders stay due for the next round
            return
        led = self.ledger()
        qs = led.data().get("questions")
        names =[h for h, v in qs.items() if isinstance(v, list) and (h == R.SHARED or L.HELPER_RE.match(h))] \
            if isinstance(qs, dict) else []
        for h in names:
            t = L.now()
            if not any(not q.get("reminded") and isinstance(q.get("at"), (int, float))
                       and t - q["at"] >= L.REMIND_AFTER for q in L.open_questions(led.data(), h)):
                continue
            for q in led.mutate(lambda d, h=h: L.due_reminders(d, h)):
                in_chat = await self.core.remind_in_chat(h, q)
                info = {"id": q["id"], "text": q["text"], "remind": True,
                        "waiting_s": int(L.now() - q["at"]), "in_chat": in_chat}
                if q.get("from") == "pilot":
                    info.update({"from": "pilot", "helper": h})
                self.notify(h, "strategist_question", info, roles=(R.VOICE,), loud=not in_chat)

    async def step(self) -> None:
        async with self._lock:
            led = self.ledger()
            try:
                await self.remind_questions()
                self.flush_notes()
            except PartnerError as e:
                log.info("question reminders: %s", e.code)
            if self.core.start_seq is not None:
                self.check_top_tick()       # without packages too: the owner's «да» and orders depend on it
            helpers = sorted(led.helpers())
            if not helpers or not led.take_lease(self.owner):
                return
            await self.core._ensure_started()
            if self.reconcile:
                # one failed helper (a write or a read that failed) is tried again next step
                if not self._reconcile_begun:
                    self._reconcile_begun = True
                    self._reconcile_left |= set(helpers)
                for h in sorted(self._reconcile_left):
                    try:
                        if h in helpers:
                            self._pause_reloaded(h)
                            await self._reconcile(h)
                        self._reconcile_left.discard(h)
                    except PartnerError as e:
                        log.info("package bridge: re-reading %s after the load: %s", h, e.code)
                if self._reconcile_left:
                    return
                self.reconcile = False
                self._reconcile_begun = False
                self._reload_ids = None
            gen = self._gen
            for h in helpers:
                if not led.take_lease(self.owner):
                    return                       # the lease went to another process: it drives now
                if gen != self._gen:
                    return                       # the save was loaded meanwhile: re-read first
                try:
                    await self._step_helper(h)
                except PartnerError as e:
                    log.info("package bridge: helper %s: %s", h, e.code)

    def _tick_path(self):
        return self.ledger().path.with_name(L.FILE + ".tick")

    def _seen_tick(self) -> int | None:
        try:
            v = json.loads(self._tick_path().read_text(encoding="utf-8")).get("tick")
        except (OSError, ValueError, AttributeError):
            return None
        return v if _is_int(v) else None

    def _save_tick(self, force: bool = False) -> None:
        """The newest game tick this save was seen at, beside its packages file (every
        TICK_SAVE_EVERY_S, and at once after a load): a later server compares it with the game."""
        tick = self._tick()
        now = time.time()
        if tick is None or (not force and now - self._tick_saved_at < TICK_SAVE_EVERY_S):
            return
        self._tick_saved_at = now
        path = self._tick_path()
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_name(path.name + f".{os.getpid()}.tmp")
            tmp.write_text(json.dumps({"tick": tick, "at": now}), encoding="utf-8")
            os.replace(tmp, path)
        except OSError as e:
            log.info("the tick of the save was not written: %s", e)

    def check_top_tick(self) -> None:
        """Once per process: the game's tick lower than the newest tick a server saw this save at
        means the save was loaded while no server watched (a restart of the server across a load)."""
        if self._top_checked:
            self._save_tick()
            return
        tick = self._tick()
        if tick is None:
            return
        self._top_checked = True
        top = self._seen_tick()
        if top is not None and tick < top:
            log.warning("the game's tick %s is older than the save was seen at (%s): the save was loaded",
                        tick, top)
            report = getattr(self.core.bridge, "report_reload", None)
            if callable(report):
                report(tick, self.core.bridge.last_seq)
            else:
                self.on_reload()
        self._save_tick(force=True)

    def _needs_events(self, h: str) -> bool:
        """A run to follow, a stop to lift (``owner_resume``) or a flight to come back from."""
        tick = self._tick()
        for p in self.ledger().open_of(h):
            st, why = p.get("status"), p.get("paused_reason")
            if st in ("running", "pausing") or (st == "paused" and why == "owner_stop"):
                return True
            if (st == "paused" and why == "cancelled" and _is_int(p.get("paused_tick")) and tick is not None
                    and tick - p["paused_tick"] <= FLEE_RETURN_TICKS):
                return True
            if st == "paused" and why == "evacuate":
                return True
        return False

    async def _step_helper(self, h: str) -> None:
        try:
            await self._finish_posts(h)
            await self._check_posting(h)
            if self._needs_events(h):
                await self._read_events(h)
                await self._cancel_stray(h)
                await self._check_running(h)
            self._expire_evacuate(h)
            await self._verify(h)
            await self._maybe_post(h)
        except PartnerError as e:
            if e.code == "no_helper":
                await self._check_lost(h)
            raise

    async def _check_lost(self, h: str) -> None:
        """The body answers ``no_helper``: dead and away bodies come back, a removed one never does —
        its packages stand (``helper_lost``) for the strategist, and a new body under the same id
        never starts them by itself."""
        now = self.core.clock()
        if now - self._lost_at.get(h, -1e9) < LOST_CHECK_S:
            return
        self._lost_at[h] = now
        try:
            listed = await self.core._mod("helper_list", {}, None)
        except PartnerError as e:
            log.info("helper_list for %s: %s", h, e.code)
            return
        rows = [r for r in _as_list(listed.get("helpers")) if isinstance(r, dict) and r.get("id") == h]
        if rows and rows[0].get("state") != "removed":
            return
        self.on_helper_lost(h)

    def on_helper_lost(self, h: str) -> list[dict]:
        """The body of ``h`` is gone for good: its open packages are paused (``helper_lost``) and the
        strategist is told; a plan the mod may still hold for it is cut with the body anyway."""
        tick = self._tick()

        def fn(d):
            out = []
            for p in d["packages"]:
                if p.get("helper") != h or p.get("status") not in ("queued", "posting", "running", "pausing", "paused"):
                    continue
                if p.get("status") == "paused" and p.get("paused_reason") == "helper_lost":
                    continue
                for k in _POSTING_FIELDS:
                    p.pop(k, None)
                p.update(status="paused", paused_reason="helper_lost", paused_tick=tick, pausing_reason=None,
                         cut_by=None, evac_tick=None)
                out.append(dict(p))
            return out
        qs = self.ledger().mutate(fn)
        for pid in [pid for pid, f in self._posted.items() if f["helper"] == h]:
            del self._posted[pid]
        for q in qs:
            self.notify(h, "package_paused", dict(self._head(q), reason="helper_lost",
                                                  from_step=q.get("from_step", 1)))
        return qs

    # ------------------------------------------------------------------ events
    async def _read_events(self, h: str) -> None:
        running = [p for p in self.ledger().open_of(h) if p.get("status") in ("running", "pausing")]
        cur = self.cursors.get(h)
        if cur is None:
            seqs = [p["seq"] for p in running if _is_int(p.get("seq"))]
            cur = min(seqs) if seqs else (self.core.start_seq or 0)
        ticket = self.core.poller.ticket()
        for i in range(EVENT_PAGES):
            # the first page is fetched after this step began (shared with the roles' waits)
            data = await self.core.poller.events(h, cur, 200, 5.0, after=ticket if i == 0 else None)
            evs = sorted((e for e in _as_list(data.get("events"))
                          if isinstance(e, dict) and _is_int(e.get("seq")) and e["seq"] > cur),
                         key=lambda e: e["seq"])
            for ev in evs:
                cur = ev["seq"]
                self._on_event(h, ev)
            if not data.get("more") or not evs:
                if not data.get("more") and _is_int(data.get("seq")) and data["seq"] > cur:
                    cur = data["seq"]
                break
        self.cursors[h] = cur

    def _on_event(self, h: str, ev: dict) -> None:
        kind, d = ev.get("kind"), ev.get("data") if isinstance(ev.get("data"), dict) else {}
        tick = ev.get("tick") if _is_int(ev.get("tick")) else self._tick()
        if kind in ("owner_stop", "owner_resume") and h not in _as_list(d.get("helpers")):
            return
        if kind == "owner_stop":
            self.last_stop[h] = tick or 0
            seq = ev.get("seq")
            self.last_stop_seq[h] = seq
            # the mod cuts the jobs first and says owner_stop after: a plan_done just before it
            # without the owner's text was the owner's stop too
            for p in self.ledger().open_of(h):
                if p.get("status") != "paused" or not _is_int(p.get("paused_tick")) or tick is None:
                    continue
                near = 0 <= tick - p["paused_tick"] <= STOP_WINDOW_TICKS
                if p.get("paused_reason") == "cancelled" and near:
                    q = self._set(p["id"], paused_reason="owner_stop", paused_by="owner", stop_seq=seq)
                    if q is not None:
                        self.notify(h, "package_paused", dict(self._head(q), reason="owner_stop",
                                                              paused_by="owner", from_step=q.get("from_step", 1)))
                elif p.get("paused_reason") == "owner_stop" and p.get("stop_seq") is None and near:
                    self._set(p["id"], stop_seq=seq)
        elif kind == "owner_resume":
            # «продолжай» brings back only what the owner's last «стоп» stopped
            stopped = [p for p in self.ledger().open_of(h)
                       if p.get("status") == "paused" and p.get("paused_reason") == "owner_stop"]
            want = self.last_stop_seq.get(h)
            if want is None:
                seqs = [p["stop_seq"] for p in stopped if _is_int(p.get("stop_seq"))]
                want = max(seqs) if seqs else None
            for p in stopped:
                if want is None or p.get("stop_seq") == want:
                    self._set(p["id"], status="queued", **_PAUSE_FIELDS)
        elif kind == "plan_done" and ev.get("helper") == h:
            for p in self.ledger().open_of(h):
                if p.get("status") in ("running", "pausing") and p.get("job") == d.get("job"):
                    self._plan_done(p, d, tick)
        elif kind == "evacuate_started" and ev.get("helper") == h:
            for p in self.ledger().open_of(h):
                st = p.get("status")
                if st in ("running", "pausing"):
                    self._set(p["id"], evac_tick=tick)      # its plan_done{cancelled} comes next
                elif (st == "paused" and p.get("paused_reason") == "cancelled" and _is_int(p.get("paused_tick"))
                        and tick is not None and 0 <= tick - p["paused_tick"] <= FLEE_RETURN_TICKS):
                    # a flight cut the plan just before: the evacuation takes its return over
                    q = self._set(p["id"], paused_reason="evacuate", paused_tick=tick)
                    if q is not None:
                        self.notify(h, "package_paused", dict(self._head(q), reason="evacuate",
                                                              from_step=q.get("from_step", 1)))
        elif kind == "reflex_resumed" and ev.get("helper") == h and d.get("type") in ("flee", "evacuate"):
            self._resumed(h, d, tick)

    def _resumed(self, h: str, d: dict, tick: int | None) -> None:
        """``reflex_resumed``: the mod posted the cut jobs again. A plan among them is the package's
        plan — the package runs again with the new job; after an evacuation a plan no package waits
        for (resumed by the strategist meanwhile, or cancelled) is cancelled, and a package the
        evacuation did not bring back goes to the strategist (``cancelled``)."""
        evac = d.get("type") == "evacuate"
        window = EVAC_RETURN_TICKS if evac else FLEE_RETURN_TICKS
        reasons = ("cancelled", "evacuate") if evac else ("cancelled",)
        plans = [j for j in _as_list(d.get("jobs")) if isinstance(j, dict) and j.get("do") == "plan"
                 and _is_int(j.get("job"))]
        matched = False
        for p in self.ledger().open_of(h):
            if (plans and p.get("status") == "paused" and p.get("paused_reason") in reasons
                    and _is_int(p.get("paused_tick")) and tick is not None
                    and 0 <= tick - p["paused_tick"] <= window):
                self._set(p["id"], **dict(_PAUSE_FIELDS, status="running", job=plans[0]["job"], evac_tick=None))
                matched = True
                break
        if not evac:
            return
        if plans and not matched:
            self._stray.setdefault(h, []).extend(j["job"] for j in plans)
        for p in self.ledger().open_of(h):
            if p.get("status") == "paused" and p.get("paused_reason") == "evacuate":
                self._back_to_strategist(p, "evacuate_ended")

    def _back_to_strategist(self, p: dict, why: str) -> None:
        """A package paused by an evacuation that will not bring it back: the strategist decides."""
        q = self._set(p["id"], paused_reason="cancelled", evac_tick=None)
        if q is not None:
            self.notify(p["helper"], "package_paused", dict(self._head(q), reason="cancelled", why=why,
                                                            from_step=q.get("from_step", 1)))

    def _expire_evacuate(self, h: str) -> None:
        tick = self._tick()
        if tick is None:
            return
        for p in self.ledger().open_of(h):
            if (p.get("status") == "paused" and p.get("paused_reason") == "evacuate"
                    and _is_int(p.get("paused_tick"))
                    and not 0 <= tick - p["paused_tick"] <= EVAC_RETURN_TICKS):
                # a pause «from the future» (a tick of a timeline the load left) counts as expired
                self._back_to_strategist(p, "evacuate_timeout")

    async def _cancel_stray(self, h: str) -> None:
        """Plans the evacuation posted again for a package that no longer waits for them."""
        for job in self._stray.pop(h, []):
            try:
                await self.core._mod("cancel", {"job": job}, h, mutating=True)
            except PartnerError as e:
                log.info("stray plan %s of %s not cancelled: %s", job, h, e.code)

    def _plan_done(self, p: dict, d: dict, tick: int | None) -> None:
        summary = _plan_summary(d)
        status, code = d.get("status"), d.get("code")
        if status == "done":
            self._set(p["id"], status="verifying", plan=summary, done_tick=tick,
                      verify_at=(tick + VERIFY_TICKS) if tick is not None else None, verify_tries=0)
            return
        if code in ("cancelled", "owner_hold"):
            nxt = resume_step(d, int(p.get("from_step") or 1))
            if nxt is None:
                # every step ran before the cut: the result is what the checks say
                self._set(p["id"], status="verifying", plan=summary, done_tick=tick,
                          verify_at=(tick + VERIFY_TICKS) if tick is not None else None, verify_tries=0)
                return
            h = p["helper"]
            stop = self.last_stop.get(h)
            extra: dict = {}
            if p.get("cut_by") == "owner":
                # the owner's «хватит» (partner_cancel{all} of the voice) cut it past the bridge: it
                # holds the others, never comes back by itself, and is marked as his
                reason = "cancelled"
                extra = {"paused_by": "owner"}
            elif p.get("status") == "pausing":
                reason = p.get("pausing_reason") if p.get("pausing_reason") in RETURNING_REASONS else "owner_order"
            elif code == "owner_hold" or _stopped_by_owner(d) or (
                    stop is not None and tick is not None and 0 <= tick - stop <= STOP_WINDOW_TICKS):
                reason = "owner_stop"
                extra = {"paused_by": "owner"}
                if stop is not None and tick is not None and 0 <= tick - stop <= STOP_WINDOW_TICKS:
                    extra["stop_seq"] = self.last_stop_seq.get(h)
            elif (_is_int(p.get("evac_tick")) and tick is not None
                  and 0 <= tick - p["evac_tick"] <= STOP_WINDOW_TICKS):
                reason = "evacuate"     # the mod brings it back after the evacuation (reflex_resumed)
            else:
                reason = "cancelled"
            q = self._set(p["id"], status="paused", paused_reason=reason, paused_tick=tick, from_step=nxt,
                          plan=summary, pausing_reason=None, cut_by=None, **extra)
            if q is not None:
                data = dict(self._head(q), reason=reason, from_step=nxt)
                if q.get("paused_for") and reason in RETURNING_REASONS:
                    data["order"] = q["paused_for"]
                if extra.get("paused_by"):
                    data["paused_by"] = "owner"
                self.notify(h, "package_paused", data)
            return
        q = self._set(p["id"], status="failed", plan=summary, done_tick=tick)
        if q is not None:
            data = dict(self._head(q), code=code if isinstance(code, str) else "failed")
            for k in ("text", "at", "failures"):
                if k in summary:
                    data[k] = summary[k]
            # the owner hears the step's own reason when the plan says only «failed»
            why = code if isinstance(code, str) and code != "failed" else None
            fails = summary.get("failures") or []
            if why is None and fails and isinstance(fails[0].get("code"), str):
                why = fails[0]["code"]
            at = summary.get("at")
            if not _is_int(at) and fails and _is_int(fails[0].get("step")):
                at = fails[0]["step"]
            data["say"] = say_failed(q, why or "failed", at)
            self.notify(p["helper"], "package_failed", data, roles=END_ROLES)

    async def _check_running(self, h: str) -> None:
        """The plan_done of a running package was not seen (events lost, a restart of the server
        while the save moved on): once the body no longer holds the job, the checks decide."""
        now = self.core.clock()
        if now - self._state_at.get(h, -1e9) < STATE_CHECK_S:
            return
        self._state_at[h] = now
        running = [p for p in self.ledger().open_of(h) if p.get("status") in ("running", "pausing")]
        if not running:
            return
        st = await self.core._mod("state", {}, h)
        job = st.get("job") if isinstance(st.get("job"), dict) else None
        queue = st.get("queue") if _is_int(st.get("queue")) else 0
        tick = self._tick()
        for p in running:
            if (job is not None and job.get("job") == p.get("job")) or queue > 0:
                continue
            log.info("package %s: its plan is gone without plan_done; checking the result", p.get("id"))
            self._set(p["id"], status="verifying", done_tick=tick, plan={"status": "unknown"},
                      verify_at=(tick + VERIFY_TICKS) if tick is not None else None, verify_tries=0)

    async def _reconcile(self, h: str) -> None:
        """After a save was loaded: a plan the loaded save still runs stays; any other run is paused
        (``reloaded``) for the strategist to resume or cancel; checks wait 2 minutes from now."""
        open_ = self.ledger().open_of(h)
        if not open_:
            return
        try:
            st = await self.core._mod("state", {}, h)
        except PartnerError:
            st = {}
        job = st.get("job") if isinstance(st.get("job"), dict) else None
        tick = self._tick()
        for p in open_:
            if p.get("status") in ("running", "pausing"):
                if job is not None and job.get("do") == "plan" and job.get("job") == p.get("job"):
                    self._set(p["id"], seq=self.core.start_seq or 0)
                    continue
                q = self._set(p["id"], status="paused", paused_reason="reloaded", paused_tick=tick,
                              pausing_reason=None, cut_by=None, evac_tick=None)
                if q is not None:
                    self.notify(h, "package_paused", dict(self._head(q), reason="reloaded",
                                                          from_step=q.get("from_step", 1)))
            elif p.get("status") == "verifying":
                self._set(p["id"], verify_at=(tick + VERIFY_TICKS) if tick is not None else None)

    # ------------------------------------------------------------------ verify
    async def _verify(self, h: str) -> None:
        waiting = [p for p in self.ledger().open_of(h) if p.get("status") == "verifying"]
        if not waiting:
            return
        if self.core.clock() - self._hello_at >= HELLO_EVERY_S:
            self._hello_at = self.core.clock()
            await self.core.bridge.request("hello", channel="poll")
        tick = self._tick()
        if tick is None:
            return
        for p in waiting:
            at = p.get("verify_at")
            if not _is_int(at):
                self._set(p["id"], verify_at=tick + VERIFY_TICKS)
                continue
            if tick < at:
                continue
            checks, broken = [], None
            for c in p.get("verify") or []:
                try:
                    checks.append(await self._measure(h, p, c))
                except PartnerError as e:
                    broken = e.code
                    checks.append(dict(c, value=None, ok=False, error=e.code))
                except (KeyError, TypeError, ValueError):
                    # a check broken by a hand edit of the file: it can never be measured
                    broken = "bad_args"
                    checks.append({"kind": str(c.get("kind"))[:20] if isinstance(c, dict) else "?",
                                   "value": None, "ok": False, "error": "bad_args"})
            if broken is not None and int(p.get("verify_tries") or 0) + 1 < VERIFY_TRIES:
                self._set(p["id"], verify_tries=int(p.get("verify_tries") or 0) + 1)
                continue
            ok = all(c.get("ok") for c in checks)
            q = self._set(p["id"], status="verified" if ok else "unmet", checks=checks, verified_tick=tick)
            if q is not None:
                say = say_verified(q) if ok else say_unmet(q, checks)
                self.notify(h, "package_verified" if ok else "package_unmet",
                            dict(self._head(q), checks=checks, say=say), roles=END_ROLES)

    async def _measure(self, h: str, p: dict, c: dict) -> dict:
        kind = c.get("kind")
        center = c.get("center") or p.get("anchor")
        if kind == "stock":
            data = await self.core._mod("stock", {"items": [c["item"]], "center": center,
                                                  "radius": c.get("radius", V.CHECK_RADIUS_DEFAULT)}, h)
            total = data.get("total") if isinstance(data.get("total"), dict) else {}
            value = total.get(c["item"], 0)
            value = value if isinstance(value, (int, float)) and not isinstance(value, bool) else 0
            return dict(c, value=value, ok=value >= c["at_least"])
        if kind == "rate":
            args: dict = {"scope": "surface", "period": "1m", "items": [c["item"]]}
            if c.get("surface"):
                args["surface"] = c["surface"]
            data = await self.core._mod("rates", args, h)
            row = None
            for group in ("items", "fluids"):
                g = data.get(group) if isinstance(data.get(group), dict) else {}
                if isinstance(g.get(c["item"]), dict):
                    row = g[c["item"]]
                    break
            made = row.get("made", 0) if row else 0
            made = made if isinstance(made, (int, float)) and not isinstance(made, bool) else 0
            return dict(c, value=made, ok=made >= c["at_least"])
        if kind == "ghosts":
            data = await self.core._mod("ghosts", {"center": center,
                                                   "radius": c.get("radius", V.CHECK_RADIUS_DEFAULT)}, h)
            count = data.get("count") if _is_int(data.get("count")) else 0
            return dict(c, value=count, ok=count <= c.get("at_most", 0))
        raise PartnerError("bad_args", f"unknown check {kind!r}")

    # ------------------------------------------------------------------ start
    def _orders_for(self, h: str) -> list[dict]:
        """The open orders of the owner that hold the packages of ``h``: its own inbox and the shared
        one (an order no body was named for holds every body, one naming bodies — those)."""
        boxes = getattr(self.core, "orders", None)
        if not isinstance(boxes, dict):
            return []
        out = [o for o in boxes.get(h, ()) if isinstance(o, dict)]
        if h != R.SHARED:
            for o in boxes.get(R.SHARED, ()):
                if not isinstance(o, dict):
                    continue
                named = o.get("helpers")
                if isinstance(named, list) and named and h not in named:
                    continue
                out.append(o)
        return out

    def _order_gate(self, h: str, pkg: dict) -> bool:
        """An open order of the owner holds new packages: a small one is the pilot's next work; a
        large one waits for its own packages (``order``) — those may go, older ones wait."""
        tick = self._tick()
        at = self.acked.get(h)
        if at is not None and tick is not None and 0 <= tick - at < ACK_GRACE_TICKS:
            return True
        for o in self._orders_for(h):
            if o.get("answer_to"):
                continue                     # an answer to the strategist's question is no new work
            ot = o.get("tick")
            if tick is not None and _is_int(ot) and not 0 <= tick - ot <= ORDER_GATE_TICKS:
                continue
            if o.get("size") == "large" and pkg.get("order") == o.get("id"):
                continue
            return True
        return False

    def _candidates(self, h: str) -> list[dict]:
        """The packages of ``h`` that may start now, in order: one paused for an urgent order first
        (it comes back once that order was taken), then the queue, then one paused for a large order
        once nothing newer waits."""
        pkgs = self.ledger().open_of(h)
        if any(p.get("status") in ("posting", "running", "pausing") for p in pkgs):
            return []
        if any(p.get("status") == "paused" and p.get("paused_reason") in HOLDING_REASONS for p in pkgs):
            return []

        def paused(why):
            return sorted((p for p in pkgs if p.get("status") == "paused" and p.get("paused_reason") == why),
                          key=lambda p: p.get("n", 0))
        queued = L.next_up(pkgs)
        out = paused("urgent") + queued
        if not queued:
            out += paused("owner_order")[:1]
        return [p for p in out if not self._order_gate(h, p) and not self._duty_holds(h, p)]

    def _candidate(self, h: str) -> dict | None:
        c = self._candidates(h)
        return c[0] if c else None

    def _duty_holds(self, h: str, pkg: dict) -> bool:
        """A standing task of the strategist with an area (``duty``) keeps the body there: a package
        that would take it farther than ``area.radius + L.DUTY_SLACK`` waits in the queue, and the
        strategist is told once (``package_paused{reason:"duty"}``). Cancelling the duty frees it."""
        t = L.duty_blocking(self.ledger().data(), h, pkg)
        pid = pkg.get("id")
        if t is None:
            self._duty_told.pop(pid, None)
            return False
        if self._duty_told.get(pid) != t.get("id"):
            self._duty_told[pid] = t.get("id")
            self.notify(h, "package_paused", dict(self._head(pkg), reason="duty", task=t.get("id"),
                                                  area=t.get("area")),
                        roles=(R.STRATEGIST,))
        return True

    def _task_holds(self, h: str, pkg: dict) -> bool:
        """An open task of the strategist (not a duty) is the pilot's work between its acts: no
        package starts on the body until the pilot reports it (the strategist is told once)."""
        t = next((t for t in L.open_tasks(self.ledger().data(), h) if t.get("duty") is not True), None)
        pid = pkg.get("id")
        if t is None:
            self._task_told.pop(pid, None)
            return False
        if self._task_told.get(pid) != t.get("id"):
            self._task_told[pid] = t.get("id")
            self.notify(h, "package_paused", dict(self._head(pkg), reason="task", task=t.get("id")),
                        roles=(R.STRATEGIST,))
        return True

    def _guard_holds(self, h: str, pkg: dict, st: dict) -> bool:
        """The owner set a guard with his button (``state.evacuate`` with ``owner``): it is his word to
        stay there, like a duty — a package that would take the body out of the area waits, and the
        strategist and the voice are told once per guard."""
        g = guard_area(st)
        pid = pkg.get("id")
        if g is None or not L.package_outside(pkg, g[0], g[1]):
            self._guard_told.pop(pid, None)
            return False
        box = g[2]
        mark = json.dumps(box, sort_keys=True)
        if self._guard_told.get(pid) != mark:
            self._guard_told[pid] = mark
            self.notify(h, "package_paused", dict(self._head(pkg), reason="guard", area=box,
                                                  say=say_guard(pkg)),
                        roles=END_ROLES)
        return True

    def _tell_waits(self, h: str, pkg: dict, reason: str, loud: bool = True, **extra) -> None:
        """``package_waits`` for the voice and the strategist: once per (package, reason) while it
        lasts; the paused game only once per package."""
        pid = pkg.get("id")
        if reason == "game_paused":
            if pid in self._paused_told:
                return
            self._paused_told.add(pid)
        elif self._waits_told.get(h) == (pid, reason):
            return
        else:
            self._waits_told[h] = (pid, reason)
        self.notify(h, "package_waits", dict({"package": pid, "name": pkg.get("name"), "reason": reason,
                                              "helper": None if h == R.SHARED else h}, **extra),
                    roles=WAIT_ROLES, loud=loud)

    async def _pilot_alive(self, h: str) -> bool:
        fn = getattr(self.core, "pilot_alive", None)
        if not callable(fn):
            return True
        r = fn(h)
        if inspect.isawaitable(r):
            r = await r
        return bool(r)

    async def _body_free(self, h: str, pkg: dict | None = None) -> bool:
        st = await self.core._mod("state", {}, h)
        self._last_state[h] = st
        job = st.get("job")
        if isinstance(job, dict):
            if pkg is not None and job.get("by") == "owner":
                # the owner's «иди ко мне»: the body follows him and no package starts meanwhile
                self._tell_waits(h, pkg, "owner_follow")
            return False
        if _is_int(st.get("queue")) and st["queue"] > 0:
            return False
        idle = st.get("idle_ticks")
        if _is_int(idle) and idle < IDLE_GRACE_TICKS:
            return False
        hold = await self.core._mod("owner_hold", {}, h)
        held = hold.get("hold") if isinstance(hold.get("hold"), dict) else {}
        if h not in held:
            self._waits_told.pop(h, None)
            return True
        if pkg is not None:
            # the owner said «стоп» / «иди сюда» and the package cannot start: he is told once, or he
            # never learns that the body stands waiting for his word
            kind = held[h].get("kind") if isinstance(held[h], dict) else None
            self._tell_waits(h, pkg, "owner_hold", hold=kind)
        return False

    async def _game_paused(self) -> bool:
        if not self.core.bridge.paused:
            return False
        # refresh the observation first: the game may have resumed
        try:
            await self.core.bridge.request("hello", channel="poll")
        except PartnerError:
            return True
        return bool(self.core.bridge.paused)

    def _leave_expired(self, data: dict, scope: str, p: dict) -> bool:
        """The owner did say an explicit «да» to the package's question, but in another timeline of
        the save or longer ago than the leave lasts: the package waits for a new question."""
        qid = p.get("approved")
        found = L.find_question(data, qid, [scope]) if isinstance(qid, str) else None
        if found is None:
            return False
        q = found[1]
        if q.get("status") != "answered" or not L.said_yes(q.get("said")):
            return False
        if q.get("epoch", 0) != L.epoch(data):
            return True
        # only its age is wrong: a «да» spent elsewhere or about another thing is no expired one
        return (L.leave_problem(data, scope, p, p.get("order_tick"), helper=p.get("helper")) is None
                and L.package_bind_problem(data, scope, qid, p.get("id")) is None)

    def _pause_leave_expired(self, h: str, p: dict) -> None:
        q = self._set(p["id"], status="paused", paused_reason="leave_expired", paused_tick=self._tick())
        if q is not None:
            self.notify(h, "package_paused", dict(self._head(q), reason="leave_expired",
                                                  from_step=q.get("from_step", 1), say=say_leave_expired(q)),
                        roles=END_ROLES)

    def _fail(self, h: str, pid: str, code: str, text: str | None, *, unclaim: bool = False) -> None:
        plan = {"status": "failed", "code": code, "text": (text or "")[:300]}
        if unclaim:
            q = self._unclaim(pid, status="failed", plan=plan)
        else:
            q = self._set(pid, status="failed", plan=plan)
        if q is not None:
            self.notify(h, "package_failed", dict(self._head(q), code=code, text=(text or "")[:300],
                                                  say=say_failed(q, code)), roles=END_ROLES)

    async def _maybe_post(self, h: str) -> None:
        gen = self._gen
        if h in self.acked:
            # the grace after an ack counts in game ticks: a fresh tick, then the grace may be over
            await self.core.bridge.request("hello", channel="poll")
            tick = self._tick()
            if tick is None or not 0 <= tick - self.acked[h] < ACK_GRACE_TICKS:
                del self.acked[h]
        cands = self._candidates(h)
        if not cands:
            return
        if await self._game_paused():
            # the owner is in the menu: nothing starts, and the pause is no failed try
            self._tell_waits(h, cands[0], "game_paused", loud=False)
            return
        if not await self._pilot_alive(h):
            self._tell_waits(h, cands[0], "no_pilot", loud=False)
            return
        if self._task_holds(h, cands[0]):
            return
        if not await self._body_free(h, cands[0]):
            return
        st = self._last_state.get(h) or {}
        p = next((c for c in cands if not self._guard_holds(h, c, st)), None)
        if p is None or gen != self._gen:
            return
        try:
            # the file can be edited by hand: what goes to the mod is checked again, like any act
            leave = bool(p.get("approved")) and bool(p.get("order"))
            steps = V.package_steps("package.steps", p.get("steps"), approved=leave)
            owner_ok = None
            if leave:
                # the owner's leave is checked again when the package goes, not only at put, and
                # lasts L.PACKAGE_LEAVE_MAX_AGE; it lifts only the keys its question asked for
                scope = p.get("leave_scope") if p.get("leave_scope") in (h, R.SHARED) else h
                data = self.ledger().data()
                why = L.leave_problem(data, scope, p, p.get("order_tick"), max_age=L.PACKAGE_LEAVE_MAX_AGE,
                                      helper=p.get("helper"))
                if why is None:
                    why = L.package_bind_problem(data, scope, p.get("approved"), p.get("id"))
                if why is not None and self._leave_expired(data, scope, p):
                    # an old «да» is no silent failure: the strategist asks again
                    self._pause_leave_expired(h, p)
                    return
                if why is not None and V.needs_leave(steps):
                    raise PartnerError("bad_args", why)
                # an empty list of keys goes as no leave at all
                owner_ok = (L.package_leave_keys(data, scope, p) or None) if why is None else None
            for i, c in enumerate(p.get("verify") or [], 1):
                V.check_package_check(f"package.verify[{i}]", c)
            on_fail = V.enum("stop", "continue")("package.on_fail", p.get("on_fail", "stop"))
            from_step = V.integer(1, len(steps))("package.from_step", p.get("from_step") or 1)
            # a stopped package goes on from the steps that bring its items, not after them: what
            # they brought may be gone while it stood (V.restart_step)
            from_step = V.restart_step(steps, from_step)
        except PartnerError as e:
            self._fail(h, p["id"], e.code, e.text)
            return
        args: dict = {"on_fail": on_fail}
        if from_step > 1:
            args["from_step"] = from_step
        was = p.get("status")
        if gen != self._gen or not self._claim(p["id"], was):
            return                                   # another process or a cancel got there first
        try:
            mod_steps = [dict(st, args=await self.core._plan_to_blob(st["do"], st.get("args") or {}))
                         for st in steps]
            if V.json_size(dict(args, steps=mod_steps)) > V.MAX_ACT_ARGS:
                # a long plan goes as a blob: the 4 KB limit of act.args holds about 60 steps
                text = json.dumps(mod_steps, ensure_ascii=True, separators=(",", ":"))
                args["blob"] = await self.core._upload_blob(text)
            else:
                args["steps"] = mod_steps
            if gen != self._gen:
                self._unclaim(p["id"], status=was)
                return
            # owner_ok: the owner's leave, checked above — the mod allows the steps at «спросить»
            data = await self.core._mod("act", {"do": "plan", "args": args, "replace": False}, h,
                                        mutating=True, owner_ok=owner_ok)
        except PartnerError as e:
            if e.code in ("owner_hold", GAME_PAUSED):
                # the owner's word or the menu: no failed try
                self._unclaim(p["id"], status=was)
                return
            tries = int(p.get("post_tries") or 0) + 1
            if e.code in TRANSIENT and tries < POST_TRIES:
                self._unclaim(p["id"], status=was, post_tries=tries)
                return
            self._fail(h, p["id"], e.code, e.text, unclaim=True)
            return
        job = data.get("job")
        if not _is_int(job):
            log.warning("package %s: act plan answered without a job", p.get("id"))
            self._unclaim(p["id"], status=was)
            return
        seq = self.core.bridge.last_seq if _is_int(self.core.bridge.last_seq) else 0
        if h not in self.cursors or self.cursors[h] > seq:
            self.cursors[h] = seq
        self._state_at[h] = self.core.clock()
        self._paused_told.discard(p["id"])
        # kept until written: a failed write leaves the package in ``posting`` with its job known,
        # and the next step writes it instead of starting the plan again
        self._posted[p["id"]] = {"helper": h, "job": job, "seq": seq, "started_tick": self._tick(),
                                 "runs": int(p.get("runs") or 0) + 1, "from_step": from_step,
                                 "steps": len(steps)}
        await self._finish_posts(h)

    def _claim(self, pid: str, was: Any) -> bool:
        """Compare-and-set ``was`` → ``posting`` in the file: only one bridge sends a package to the mod.
        ``posting_seq`` — the mod's seq before the plan went: the events after it tell whether it ran."""
        seq = self.core.bridge.last_seq if _is_int(self.core.bridge.last_seq) else None

        def fn(d):
            q = L.find(d, pid)
            if q is None or q.get("status") != was:
                return False
            q.update(status="posting", posting_from=was, posting_by=self.owner, posting_at=time.time(),
                     posting_seq=seq)
            return True
        try:
            return bool(self.ledger().mutate(fn))
        except PartnerError:
            return False

    def _unclaim(self, pid: str, **fields) -> dict | None:
        """``posting`` → ``fields`` (the plan did not start); a package cancelled meanwhile stays so."""
        def fn(d):
            q = L.find(d, pid)
            if q is None or q.get("status") != "posting":
                return None
            for k in _POSTING_FIELDS:
                q.pop(k, None)
            q.update(fields)
            return dict(q)
        return self.ledger().mutate(fn)

    async def _finish_posts(self, h: str) -> None:
        """Write the started plans: ``posting`` → ``running``. A package cancelled while its plan was
        being sent gets the plan cancelled in the mod."""
        for pid, f in list(self._posted.items()):
            if f["helper"] != h:
                continue

            def fn(d, f=f, pid=pid):
                q = L.find(d, pid)
                if q is None or q.get("status") != "posting":
                    return None
                for k in _POSTING_FIELDS:
                    q.pop(k, None)
                q.update(**dict(_PAUSE_FIELDS, status="running", job=f["job"], seq=f["seq"],
                                started_tick=f["started_tick"], post_tries=0, runs=f["runs"]))
                return dict(q)
            try:
                q = self.ledger().mutate(fn)
            except PartnerError as e:
                log.info("package %s: started as job %s, not written yet: %s", pid, f["job"], e.code)
                continue
            del self._posted[pid]
            if q is None:
                try:
                    await self.core._mod("cancel", {"job": f["job"]}, h, mutating=True)
                except PartnerError as e:
                    log.info("the plan job %s of a cancelled package was not cancelled: %s", f["job"], e.code)
                continue
            self.notify(h, "package_started", dict(self._head(q), job=f["job"], from_step=f["from_step"],
                                                    steps=f["steps"]), roles=(R.PILOT,))

    async def _check_posting(self, h: str) -> None:
        """A package left in ``posting`` by a process that died between the claim and the write: the
        body's job decides — a plan there is that package's run; on an idle body the events after
        the claim decide — a ``plan_done`` there is the end of that run (it never runs twice), none
        means it never went."""
        now = time.time()

        def stale(p):
            at = p.get("posting_at")
            return (p.get("status") == "posting" and p["id"] not in self._posted
                    and (not isinstance(at, (int, float)) or now - at > POSTING_STALE_S))
        found = [p for p in self.ledger().open_of(h) if stale(p)]
        if not found:
            return
        st = await self.core._mod("state", {}, h)
        job = st.get("job") if isinstance(st.get("job"), dict) else None
        queue = st.get("queue") if _is_int(st.get("queue")) else 0
        p = found[0]
        if job is not None and job.get("do") == "plan" and _is_int(job.get("job")):
            log.info("package %s: found its plan as job %s", p["id"], job["job"])
            self._unclaim(p["id"], status="running", job=job["job"], seq=self.core.start_seq or 0,
                          started_tick=self._tick())
        elif job is None and queue == 0:
            done = await self._posted_plan_done(h, p)
            if done is not None:
                d, tick = done
                log.info("package %s: its plan %s ended while no process watched", p["id"], d.get("job"))
                q = self._unclaim(p["id"], status="running", job=d.get("job"), seq=self.core.start_seq or 0)
                if q is not None:
                    self._plan_done(q, d, tick)
                return
            self._unclaim(p["id"], status=p.get("posting_from") or "queued")

    async def _posted_plan_done(self, h: str, p: dict) -> tuple[dict, int | None] | None:
        """The ``plan_done`` of the body after the package's claim (``posting_seq``), if the mod has it."""
        since = p.get("posting_seq")
        if not _is_int(since):
            return None
        try:
            data = await self.core.poller.events(h, since, 200, 5.0)
        except PartnerError as e:
            log.info("events of %s after the claim of %s: %s", h, p.get("id"), e.code)
            return None
        n = len(p["steps"]) if isinstance(p.get("steps"), list) else None
        for ev in _as_list(data.get("events")):
            d = ev.get("data") if isinstance(ev, dict) and isinstance(ev.get("data"), dict) else None
            if (d is not None and ev.get("kind") == "plan_done" and ev.get("helper") == h
                    and _is_int(ev.get("seq")) and ev["seq"] > since and _is_int(d.get("job"))
                    # a plan of another length is the pilot's own, not this package's
                    and (n is None or not _is_int(d.get("steps")) or d["steps"] == n)):
                return d, ev.get("tick") if _is_int(ev.get("tick")) else self._tick()
        return None

    # ------------------------------------------------------------------ the owner's orders, cancel
    async def _pause_at_boundary(self, h: str, order: dict, why: str) -> None:
        for p in self.ledger().open_of(h):
            if p.get("status") != "running" or not _is_int(p.get("job")):
                continue
            try:
                await self.core._mod("cancel", {"job": p["job"], "at_boundary": True}, h, mutating=True)
            except PartnerError as e:
                log.info("package %s: cannot stop at the step boundary: %s", p.get("id"), e.code)
                continue
            job = p["job"]

            def mark(d, pid=p["id"], job=job):
                for q in d["packages"]:     # the run may have ended while the mod answered
                    if q.get("id") == pid and q.get("status") == "running" and q.get("job") == job:
                        q.update(status="pausing", paused_for=order.get("id"), pausing_reason=why)
            self.ledger().mutate(mark)

    async def on_large_order(self, box: str, order: dict) -> None:
        """A new large order: the running package finishes its step and pauses (the new one first).
        An order in the shared inbox (``box`` roles.SHARED) pauses the packages of every body it is
        for (``order.helpers``, or all)."""
        if box == R.SHARED:
            named = order.get("helpers")
            helpers = sorted(set(named) if isinstance(named, list) and named else self.ledger().helpers())
        else:
            helpers = [box]
        for h in helpers:
            if isinstance(h, str) and L.HELPER_RE.match(h):
                await self._pause_at_boundary(h, order, "owner_order")

    async def on_urgent_order(self, h: str, order: dict) -> None:
        """An urgent small order for ``h``: the running package finishes its step and pauses
        (``urgent``); it comes back by itself once the pilot took the order and the body is idle
        again — before the queue."""
        await self._pause_at_boundary(h, order, "urgent")

    def on_hold_released(self, h: str, order_id: str | None) -> list[dict]:
        """A new order of the owner lifted his hold on ``h``: the packages his «стоп» stopped do not
        come back with a later «продолжай» — they are ``replaced`` by the order, and the strategist
        decides (resume or cancel). ``paused_tick`` stays the tick of his stop: this very order, said
        after it, lets the strategist resume."""

        def fn(d):
            out = []
            for p in d["packages"]:
                if (p.get("helper") == h and p.get("status") == "paused"
                        and p.get("paused_reason") == "owner_stop"):
                    p.update(paused_reason="replaced", paused_for=order_id, stop_seq=None)
                    out.append(dict(p))
            return out
        qs = self.ledger().mutate(fn)
        for q in qs:
            data = dict(self._head(q), reason="replaced", from_step=q.get("from_step", 1), paused_by="owner")
            if order_id:
                data["order"] = order_id
            self.notify(h, "package_paused", data)
        return qs

    def on_small_ack(self, h: str) -> None:
        """A small order left the inbox: the pilot's first act for it has a moment before a package."""
        tick = self._tick()
        if tick is not None:
            self.acked[h] = tick

    def on_cancel_all(self, h: str, *, by: str | None = None) -> None:
        """``partner_cancel{all:true}`` of any role (the voice carries out a free-form «хватит»): the
        waiting packages stand too — none starts on the freed body until the strategist resumes it.
        ``by`` "owner" (the voice) marks the pause as the owner's (``paused_by``): the strategist may
        not resume it without a new order of his."""
        tick = self._tick()
        owner = by == "owner"

        def fn(d):
            out = []
            for p in d["packages"]:
                if p.get("helper") != h:
                    continue
                st = p.get("status")
                if st == "queued" or (st == "paused" and p.get("paused_reason") in RETURNING_REASONS):
                    p.update(status="paused", paused_reason="cancel_all", paused_tick=tick, pausing_reason=None)
                    if owner:
                        p["paused_by"] = "owner"
                    out.append(dict(p))
                elif st in ("running", "pausing") and owner:
                    p["cut_by"] = "owner"        # its plan_done{cancelled} comes next
                elif (owner and st == "paused" and p.get("paused_reason") == "cancelled"
                      and p.get("paused_by") != "owner" and tick is not None and _is_int(p.get("paused_tick"))
                      and 0 <= tick - p["paused_tick"] <= STOP_WINDOW_TICKS):
                    # its plan_done{cancelled} was read before this call came: the cut was his too
                    p["paused_by"] = "owner"
                    out.append(dict(p))
            return out
        for q in self.ledger().mutate(fn):
            data = dict(self._head(q), reason=q.get("paused_reason") or "cancel_all",
                        from_step=q.get("from_step", 1))
            if owner:
                data["paused_by"] = "owner"
            self.notify(h, "package_paused", data)

    async def cancel(self, h: str, pid: str, *, by: str = "strategist", why: str | None = None) -> dict:
        """``partner_ledger{action:"cancel"}`` and the server's own cancels: the package leaves; its
        running plan is cancelled now; ``package_cancelled`` tells the roles and the owner who did it."""
        by = by if by in CANCEL_BY else "server"

        def fn(d):
            p = L.find(d, pid)
            if p is None or p.get("helper") != h or p.get("status") not in L.OPEN:
                # an ended package stays as it ended: no second end, no «Снял» for the owner
                raise PartnerError("not_found", f"id: no open package {pid}")
            before = p.get("status")
            p["status"] = "cancelled"
            p["cancelled_by"] = by
            return dict(p, was=before)
        p = self.ledger().mutate(fn)
        out = {"cancelled": pid, "was": p["was"]}
        if p["was"] in ("running", "pausing") and _is_int(p.get("job")):
            try:
                await self.core._mod("cancel", {"job": p["job"]}, h, mutating=True)
                out["job"] = p["job"]
            except PartnerError as e:
                out["warning"] = f"the plan job {p['job']} was not cancelled: {e.code}"
        data = dict(self._head(p), by=by, was=p["was"], say=say_cancelled(p, by, why))
        if p.get("order"):
            data["order"] = p["order"]
        if why:
            data["why"] = why
        self.notify(h, "package_cancelled", data, roles=END_ROLES)
        return out
