"""The package bridge (docs/MCP.md «Пакеты стройки»): what it says when a package ends, what holds a
package back (the paused game, the owner's guard and follow, open orders of the shared inbox, open
tasks, a body without a pilot), urgent orders, the owner's «стоп» / «продолжай» / «хватит», loads of
the save and bodies that are gone."""
import json

import pytest

from factorio_partner import ledger as L
from factorio_partner import orders as O
from factorio_partner import roles as R
from factorio_partner import validate as V
from factorio_partner.bridge import Bridge
from factorio_partner.errors import PartnerError

from conftest import KEY
from fake_rcon import FakeModError

VKEY = "v" * 40
SKEY = "s" * 40
CHEST = {"name": "iron-chest", "pos": {"x": 10.5, "y": 20.5}}


@pytest.fixture(autouse=True)
def notes_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("FP_NOTES_DIR", str(tmp_path / "notes"))
    monkeypatch.setenv("FP_SAVE_NAME", "stand")


@pytest.fixture
def home(home):
    (home / "helpers.json").write_text(json.dumps({
        "*": {"voice": VKEY, "strategist": SKEY},
        "h1": {"pilot": KEY},
        "h2": {"pilot": "p" * 40},
    }), encoding="utf-8")
    return home


class Body:
    """What the fake mod says about the bodies: job, queue, idle time, the owner's hold, the guard."""

    def __init__(self, mod):
        self.job = {}
        self.queue = 0
        self.idle = 600
        self.hold = {}
        self.evacuate = None
        self.stock = {}
        self.acts = []
        self.cancels = []
        self.gone = set()
        self.listed = {}

        def state(a, e):
            h = e.get("helper")
            if h in self.gone:
                raise FakeModError("no_helper", "no helper")
            out = {"helper": h, "job": self.job.get(h), "queue": self.queue, "idle_ticks": self.idle,
                   "body": "character", "module_errors": 0}
            if self.evacuate is not None:
                out["evacuate"] = self.evacuate
            return out
        mod.handlers["state"] = state
        mod.handlers["owner_hold"] = lambda a, e: {"hold": self.hold}
        mod.handlers["helper_list"] = lambda a, e: {"helpers": [dict(r, id=k) for k, r in self.listed.items()]}
        mod.handlers["stock"] = lambda a, e: {"containers": [], "total": {k: v for k, v in self.stock.items()
                                                                          if k in a.get("items", [])}}
        mod.handlers["ghosts"] = lambda a, e: {"count": 0}

        def act(a, e):
            job = mod.next_job
            mod.next_job += 1
            self.acts.append((e.get("helper"), job, a))
            return {"job": job, "queued_before": 0}

        def cancel(a, e):
            self.cancels.append((e.get("helper"), dict(a)))
            return {"cancelled": [a.get("job")]}
        mod.handlers["act"] = act
        mod.handlers["cancel"] = cancel


@pytest.fixture
def body(fake):
    return Body(fake.mod)


@pytest.fixture
def told(core):
    """Every event the bridge makes: (kind, data, roles, loud)."""
    out = []
    real = core.packages.notify

    def rec(helper, kind, data, roles=(R.PILOT, R.STRATEGIST), loud=True):
        out.append((kind, dict(data), tuple(roles), loud))
        return real(helper, kind, data, roles, loud)
    core.packages.notify = rec
    return out


def kinds(told, kind):
    return [x for x in told if x[0] == kind]


def walk(x, y=0):
    return {"do": "walk", "args": {"to": {"x": x, "y": y}}}


def spec(name="печи", anchor=(10, 20), steps=None, **kw):
    p = {"name": name, "anchor": {"x": anchor[0], "y": anchor[1]},
         "steps": steps or [walk(anchor[0]), walk(anchor[0] + 1, anchor[1])],
         "verify": [{"kind": "stock", "item": "iron-plate", "at_least": 100}]}
    p.update(kw)
    return p


def put(core, helper="h1", **kw) -> dict:
    clean = V.check_package(spec(**kw))
    return core.ledger().mutate(lambda d: dict(L.add(d, helper, clean, core.bridge.last_tick)))


def pk(core, pid):
    return L.find(core.ledger().data(), pid) or next(
        (p for p in core.ledger().data()["history"] if p.get("id") == pid), None)


def setp(core, pid, **fields):
    def fn(d):
        L.find(d, pid).update(fields)
    core.ledger().mutate(fn)


def plan_done(fake, job, helper="h1", status="done", **extra):
    d = {"job": job, "do": "plan", "status": status, "steps": 2, "done": 2, "failed": 0, "skipped": 0,
         "marks": "dd"}
    d.update(extra)
    return fake.mod.emit("plan_done", d, helper=helper)


async def run_one(core, fake, body, helper="h1", **kw) -> tuple[dict, int]:
    p = put(core, helper, **kw)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["status"] == "running", q
    return q, q["job"]


# ---------------------------------------------------------------- what the owner hears at the end

def test_say_texts_have_no_square_brackets():
    p = {"id": "pk1", "name": "печи [gps=1,2] " + "x" * 80}
    for s in (O.say_verified(p), O.say_failed(p, "no_items"), O.say_cancelled(p, "owner"),
              O.say_leave_expired(p), O.say_guard(p), O.say_unmet(p, [{"kind": "stock", "ok": False}])):
        assert "[" not in s and "]" not in s
    assert len(O.say_name(p)) == O.NAME_SAY_MAX
    assert O.say_failed({"name": "a"}, "path_failed") == "Не вышло: a — не нашёл дорогу."
    assert O.say_failed({"name": "a"}, "odd", 3) == "Не вышло: a — шаг 3: odd."
    assert O.say_failed({"name": "a"}, "needs_owner_ok") == "Не вышло: a — нужно твоё разрешение."
    assert O.say_cancelled({"name": "a"}, "server", "helper_lost") == "Снял «a»: тело пропало."
    assert O.say_cancelled({"name": "a"}, "strategist") == "Снял «a»: стратег передумал."
    assert O.say_unmet({"name": "a"}, [{"kind": "stock", "item": "iron-plate", "at_least": 100, "value": 40,
                                        "ok": False}]) == \
        "a: план прошёл, но проверка не сошлась — нужно не меньше 100 iron-plate, есть 40."
    assert O.say_unmet({"name": "a"}, [{"kind": "ghosts", "at_most": 0, "value": 3, "ok": False}]) == \
        "a: план прошёл, но проверка не сошлась — не больше 0, есть 3."


async def test_verified_and_unmet_tell_the_voice(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    plan_done(fake, job)
    await core.packages.step()
    fake.mod.tick += O.VERIFY_TICKS + 10
    core.packages._hello_at = -1e9
    body.stock = {"iron-plate": 150}
    await core.packages.step()
    ev = kinds(told, "package_verified")
    assert ev and ev[0][1]["say"] == "Готово: печи." and R.VOICE in ev[0][2]
    p2, job2 = await run_one(core, fake, body, name="склад")
    plan_done(fake, job2)
    await core.packages.step()
    fake.mod.tick += O.VERIFY_TICKS + 10
    core.packages._hello_at = -1e9
    body.stock = {"iron-plate": 40}
    await core.packages.step()
    ev = kinds(told, "package_unmet")
    assert ev and "есть 40" in ev[0][1]["say"] and R.VOICE in ev[0][2]


async def test_failed_plan_tells_the_voice_the_steps_reason(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    plan_done(fake, job, status="failed", code="failed", at=2, marks="df",
              failures=[{"step": 2, "do": "walk", "code": "path_failed", "text": "no path"}])
    await core.packages.step()
    ev = kinds(told, "package_failed")
    assert ev[0][1]["code"] == "failed"
    assert ev[0][1]["say"] == "Не вышло: печи — не нашёл дорогу." and R.VOICE in ev[0][2]


async def test_cancel_says_who_cancelled(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    out = await core.packages.cancel("h1", p["id"], by="owner", why="order_forgotten")
    assert out["was"] == "running" and body.cancels[-1] == ("h1", {"job": job})
    ev = kinds(told, "package_cancelled")[0]
    assert ev[1]["by"] == "owner" and ev[1]["why"] == "order_forgotten" and ev[1]["was"] == "running"
    assert ev[1]["say"] == "Снял «печи»: по твоему слову." and set(ev[2]) == {R.PILOT, R.STRATEGIST, R.VOICE}
    q = put(core, name="второй")
    await core.packages.cancel("h1", q["id"])                  # the strategist by default
    assert kinds(told, "package_cancelled")[1][1]["by"] == "strategist"
    q = put(core, name="третий")
    await core.packages.cancel("h1", q["id"], by="anyone")     # an unknown actor is the server
    assert kinds(told, "package_cancelled")[2][1]["by"] == "server"


# ---------------------------------------------------------------- the paused game

async def test_paused_game_is_no_failed_try(core, fake, body, told):
    put(core)
    await core._ensure_started()
    fake.mod.tick_step = 0
    core.bridge.pause_after = 0.0
    await core.bridge.request("hello")
    await core.bridge.request("hello")
    assert core.bridge.paused
    for _ in range(O.POST_TRIES + 2):
        await core.packages.step()
    p = core.ledger().open_of("h1")[0]
    assert p["status"] == "queued" and not p.get("post_tries") and not body.acts
    waits = [x for x in kinds(told, "package_waits") if x[1]["reason"] == "game_paused"]
    assert len(waits) == 1 and waits[0][3] is False                  # once, quiet
    fake.mod.tick_step = 1
    await core.packages.step()
    assert len(body.acts) == 1


async def test_game_paused_answer_of_the_act_is_no_failed_try(core, fake, body, monkeypatch):
    put(core)
    real = core._mod

    async def mod(op, args, helper, *a, **kw):
        if op == "act":
            raise PartnerError("game_paused", "paused")
        return await real(op, args, helper, *a, **kw)
    monkeypatch.setattr(core, "_mod", mod)
    for _ in range(O.POST_TRIES + 2):
        await core.packages.step()
    p = core.ledger().open_of("h1")[0]
    assert p["status"] == "queued" and not p.get("post_tries")


# ---------------------------------------------------------------- what holds a package back

async def test_body_without_pilot_waits_quietly(core, fake, body, told):
    put(core)
    core.pilot_alive = lambda h: False
    await core.packages.step()
    await core.packages.step()
    assert not body.acts
    waits = [x for x in kinds(told, "package_waits") if x[1]["reason"] == "no_pilot"]
    assert len(waits) == 1 and waits[0][3] is False
    core.pilot_alive = lambda h: True
    await core.packages.step()
    assert len(body.acts) == 1


async def test_owner_follow_holds_and_is_told_once(core, fake, body, told):
    put(core)
    body.job["h1"] = {"job": 7, "do": "follow", "by": "owner"}
    await core.packages.step()
    await core.packages.step()
    assert not body.acts
    waits = [x for x in kinds(told, "package_waits") if x[1]["reason"] == "owner_follow"]
    assert len(waits) == 1 and set(waits[0][2]) == {R.VOICE, R.STRATEGIST}
    body.job.pop("h1")
    await core.packages.step()
    assert len(body.acts) == 1


async def test_owner_guard_holds_a_far_package(core, fake, body, told):
    body.evacuate = {"owner": True, "phase": "watch",
                     "box": {"left_top": {"x": -50, "y": -50}, "right_bottom": {"x": 50, "y": 50}}}
    far = put(core, name="далеко", anchor=(400, 0))
    await core.packages.step()
    await core.packages.step()
    assert not body.acts and pk(core, far["id"])["status"] == "queued"
    g = [x for x in kinds(told, "package_paused") if x[1]["reason"] == "guard"]
    assert len(g) == 1 and g[0][1]["say"].endswith("а стройка далеко.") and R.VOICE in g[0][2]
    assert g[0][1]["area"]["left_top"] == {"x": -50.0, "y": -50.0}
    near = put(core, name="рядом", anchor=(5, 5))
    await core.packages.step()
    assert len(body.acts) == 1 and pk(core, near["id"])["status"] == "running"


async def test_guard_of_an_agent_holds_nothing(core, fake, body):
    body.evacuate = {"owner": False, "phase": "watch",
                     "box": {"left_top": {"x": -5, "y": -5}, "right_bottom": {"x": 5, "y": 5}}}
    put(core, anchor=(400, 0))
    await core.packages.step()
    assert len(body.acts) == 1


async def test_open_task_holds_packages(core, fake, body, told):
    core.ledger().mutate(lambda d: L.give_task(d, "h1", "принеси броню", False, None, 0))
    put(core)
    await core.packages.step()
    await core.packages.step()
    assert not body.acts
    assert len([x for x in kinds(told, "package_paused") if x[1]["reason"] == "task"]) == 1
    core.ledger().mutate(lambda d: L.report_task(d, "h1", "t1", "done", "", 0))
    await core.packages.step()
    assert len(body.acts) == 1


async def test_shared_order_holds_every_body(core, fake, body):
    put(core, "h1")
    put(core, "h2", name="второй")
    await core._ensure_started()
    core.orders[R.SHARED] = [{"id": "o5", "size": "large", "tick": core.bridge.last_tick, "text": "оборона"}]
    await core.packages.step()
    assert not body.acts
    core.orders[R.SHARED] = [{"id": "o6", "size": "small", "tick": core.bridge.last_tick, "helpers": ["h2"],
                              "text": "уголь"}]
    await core.packages.step()
    assert [a[0] for a in body.acts] == ["h1"]                 # an order naming h2 holds only h2


async def test_shared_large_order_pauses_every_running_package(core, fake, body):
    p1 = put(core, "h1")
    p2 = put(core, "h2", name="второй")
    await core.packages.step()
    j1, j2 = pk(core, p1["id"])["job"], pk(core, p2["id"])["job"]
    await core.packages.on_large_order(R.SHARED, {"id": "o9", "size": "large"})
    assert ("h1", {"job": j1, "at_boundary": True}) in body.cancels
    assert ("h2", {"job": j2, "at_boundary": True}) in body.cancels
    assert pk(core, p1["id"])["status"] == pk(core, p2["id"])["status"] == "pausing"


# ---------------------------------------------------------------- an urgent order

async def test_urgent_order_pauses_and_the_package_comes_back_first(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    later = put(core, name="потом")
    order = {"id": "o3", "size": "small", "urgent": True, "tick": core.bridge.last_tick, "text": "патроны"}
    core.orders["h1"] = [order]
    await core.packages.on_urgent_order("h1", order)
    assert body.cancels[-1] == ("h1", {"job": job, "at_boundary": True})
    plan_done(fake, job, status="failed", code="cancelled", marks="ds", done=1, skipped=1, at=1)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["status"] == "paused" and q["paused_reason"] == "urgent" and q["from_step"] == 2
    ev = [x for x in kinds(told, "package_paused") if x[1]["reason"] == "urgent"]
    assert ev and ev[0][1]["order"] == "o3"
    await core.packages.step()
    assert len(body.acts) == 1                                # the order is not taken yet
    core.orders["h1"] = []                                    # the pilot took it and did it
    await core.packages.step()
    assert len(body.acts) == 2 and pk(core, p["id"])["status"] == "running"
    assert body.acts[1][2]["args"]["from_step"] == 2
    assert pk(core, later["id"])["status"] == "queued"
    assert pk(core, p["id"]).get("paused_reason") is None


# ---------------------------------------------------------------- the owner's words

async def test_hold_released_by_an_order_replaces_the_stopped_package(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    plan_done(fake, job, status="failed", code="owner_hold", marks="ds", at=1)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["paused_reason"] == "owner_stop" and q["paused_by"] == "owner"
    core.packages.on_hold_released("h1", "o4")
    q = pk(core, p["id"])
    assert q["paused_reason"] == "replaced" and q["paused_for"] == "o4"
    ev = [x for x in kinds(told, "package_paused") if x[1]["reason"] == "replaced"]
    assert ev and ev[0][1]["order"] == "o4" and R.STRATEGIST in ev[0][2]
    fake.mod.emit("owner_resume", {"seq": 1, "helpers": ["h1"]}, helper=None)
    await core.packages.step()
    assert pk(core, p["id"])["status"] == "paused" and len(body.acts) == 1


async def test_resume_brings_back_only_the_last_stop(core, fake, body):
    old = put(core, name="старый")
    new = put(core, name="новый")
    earlier = fake.mod.emit("owner_stop", {"kind": "stop", "helpers": ["h1"]}, helper=None)
    setp(core, old["id"], status="paused", paused_reason="owner_stop", paused_by="owner",
         stop_seq=earlier["seq"], paused_tick=1)
    setp(core, new["id"], status="paused", paused_reason="owner_stop", paused_by="owner", paused_tick=1)
    await core._ensure_started()
    stop = fake.mod.emit("owner_stop", {"kind": "stop", "helpers": ["h1"]}, helper=None)
    setp(core, new["id"], paused_tick=fake.mod.tick)
    await core.packages.step()
    assert pk(core, new["id"])["stop_seq"] == stop["seq"]
    fake.mod.emit("owner_resume", {"helpers": ["h1"]}, helper=None)
    await core.packages.step()
    assert pk(core, new["id"])["status"] in ("queued", "running")
    assert pk(core, new["id"]).get("paused_by") is None
    q = pk(core, old["id"])
    assert q["status"] == "paused" and q["paused_reason"] == "owner_stop"


async def test_owners_enough_marks_the_pause_as_his(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    waiting = put(core, name="ждёт")
    core.packages.on_cancel_all("h1", by="owner")
    assert pk(core, waiting["id"])["paused_reason"] == "cancel_all"
    assert pk(core, waiting["id"])["paused_by"] == "owner"
    plan_done(fake, job, status="failed", code="cancelled", marks="ds", at=1)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["paused_reason"] == "cancelled" and q["paused_by"] == "owner"
    await core.packages.step()
    assert len(body.acts) == 1                                 # it holds the others
    assert all(x[1].get("paused_by") == "owner" for x in kinds(told, "package_paused"))
    other = put(core, "h2", name="чужой")
    core.packages.on_cancel_all("h2")                          # a role's own cancel: no owner mark
    assert pk(core, other["id"]).get("paused_by") is None


# ---------------------------------------------------------------- loads of the save

async def test_load_pauses_every_open_package(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    q = put(core, name="в очереди")
    fake.mod.tick = 50                                         # the loaded save is older
    await core.bridge.request("hello")
    assert pk(core, q["id"])["status"] == "paused" and pk(core, q["id"])["paused_reason"] == "reloaded"
    after = put(core, "h2", name="после загрузки")
    await core.packages.step()
    assert pk(core, p["id"])["paused_reason"] == "reloaded"   # the loaded save does not run its plan
    assert pk(core, after["id"])["status"] in ("queued", "running")   # a package put after the load goes
    assert len([x for x in kinds(told, "package_paused") if x[1]["reason"] == "reloaded"]) == 2


async def test_evacuate_pause_from_another_timeline_expires(core, fake, body):
    p = put(core)
    await core._ensure_started()
    setp(core, p["id"], status="paused", paused_reason="evacuate", paused_tick=fake.mod.tick + 10**6)
    core.packages._expire_evacuate("h1")
    assert pk(core, p["id"])["paused_reason"] == "cancelled"


async def test_a_load_is_found_without_any_package(core, fake, body):
    await core.packages.step()
    path = core.ledger().path.with_name(L.FILE + ".tick")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"tick": 10**7}), encoding="utf-8")
    core.ledger().mutate(lambda d: L.save_orders(d, {"h1": [{"id": "o1", "text": "уголь"}]}, {}))
    before = L.epoch(core.ledger().data())
    await core._ensure_started()
    assert L.epoch(core.ledger().data()) == before + 1
    assert core.orders.get("h1") in (None, []) and core._lost_at_start["h1"][0]["id"] == "o1"


async def test_load_while_no_server_watched_is_found(core, fake, body):
    p = put(core)
    path = core.ledger().path.with_name(L.FILE + ".tick")
    path.write_text(json.dumps({"tick": 10**7}), encoding="utf-8")   # a server saw a later game
    seen = []
    core.bridge.on_reload(lambda t, s: seen.append(t))
    await core.packages.step()
    assert seen and pk(core, p["id"])["paused_reason"] == "reloaded" and not body.acts
    assert json.loads(path.read_text(encoding="utf-8"))["tick"] < 10**7


async def test_restart_on_the_same_timeline_is_no_load(core, fake, body):
    put(core)
    seen = []
    core.bridge.on_reload(lambda t, s: seen.append(t))
    await core.packages.step()
    path = core.ledger().path.with_name(L.FILE + ".tick")
    assert json.loads(path.read_text(encoding="utf-8"))["tick"] <= fake.mod.tick
    core.packages._top_checked = False                         # as a new process would
    await core.packages.step()
    assert seen == []


async def test_reconcile_is_tried_again_after_a_failure(core, fake, body, monkeypatch):
    put(core)
    core.packages.on_reload()
    real = core.packages._reconcile
    calls = []

    async def flaky(h):
        calls.append(h)
        if len(calls) == 1:
            raise PartnerError("internal", "the file cannot be written now")
        return await real(h)
    monkeypatch.setattr(core.packages, "_reconcile", flaky)
    await core.packages.step()
    assert core.packages.reconcile
    await core.packages.step()
    assert not core.packages.reconcile and calls == ["h1", "h1"]


async def test_stale_posting_whose_plan_ended_does_not_run_twice(core, fake, body):
    p = put(core)
    await core._ensure_started()
    seq = fake.mod.seq
    setp(core, p["id"], status="posting", posting_from="queued", posting_by="dead", posting_at=0,
         posting_seq=seq)
    plan_done(fake, 41)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["status"] == "verifying" and q["job"] == 41 and not body.acts


async def test_stale_posting_that_never_went_is_queued_again(core, fake, body):
    p = put(core)
    await core._ensure_started()
    setp(core, p["id"], status="posting", posting_from="queued", posting_by="dead", posting_at=0,
         posting_seq=fake.mod.seq)
    await core.packages.step()
    await core.packages.step()
    assert len(body.acts) == 1


# ---------------------------------------------------------------- a body that is gone

async def test_removed_body_stops_its_packages(core, fake, body, told):
    p = put(core)
    body.gone.add("h1")
    body.listed = {"h1": {"state": "removed"}}
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["status"] == "paused" and q["paused_reason"] == "helper_lost"
    assert kinds(told, "package_paused")[0][1]["reason"] == "helper_lost"
    body.gone.clear()                                          # a new body under the same id
    await core.packages.step()
    assert not body.acts


async def test_dead_body_keeps_its_packages(core, fake, body):
    p = put(core)
    body.gone.add("h1")
    body.listed = {"h1": {"state": "dead"}}
    await core.packages.step()
    assert pk(core, p["id"])["status"] == "queued"
    body.gone.clear()
    await core.packages.step()
    assert len(body.acts) == 1


# ---------------------------------------------------------------- the owner's leave

def leave_package(core, answered_at, epoch=0):
    clean = V.check_package(spec(steps=[{"do": "extract", "args": {"target": CHEST,
                                                                   "items": {"iron-plate": 10}}}],
                                 order="o1", approved="q1"))

    def fn(d):
        p = L.add(d, "h1", clean, 0)
        d.setdefault("questions", {})["h1"] = [{
            "id": "q1", "text": "можно взять?", "status": "answered", "said": "да", "order": "o1",
            "perm": ["take_chests"], "use": "package", "answered_at": answered_at, "epoch": epoch,
            "package": p["id"], "at": answered_at}]
        return dict(p)
    return core.ledger().mutate(fn)


async def test_old_yes_pauses_the_package_and_asks_again(core, fake, body, told):
    p = leave_package(core, L.now() - L.PACKAGE_LEAVE_MAX_AGE - 60)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["status"] == "paused" and q["paused_reason"] == "leave_expired" and not body.acts
    ev = [x for x in kinds(told, "package_paused") if x[1]["reason"] == "leave_expired"][0]
    assert ev[1]["say"] == "«печи» ждёт: твоё «да» устарело, спрошу снова." and R.VOICE in ev[2]
    assert not kinds(told, "package_failed")


async def test_yes_of_another_timeline_pauses_the_package(core, fake, body):
    p = leave_package(core, L.now(), epoch=0)
    core.ledger().mutate(lambda d: d.update(epoch=1))
    await core.packages.step()
    assert pk(core, p["id"])["paused_reason"] == "leave_expired"


async def test_fresh_yes_sends_only_its_keys(core, fake, body):
    leave_package(core, L.now())
    await core.packages.step()
    assert len(body.acts) == 1
    env = fake.mod.requests[-1] if fake.mod.requests[-1]["op"] == "act" else \
        next(r for r in reversed(fake.mod.requests) if r["op"] == "act")
    assert env["owner_ok"] == ["take_chests"]


# ---------------------------------------------------------------- the two channels of RCON

def test_late_reply_is_no_reload():
    b = Bridge(connections={"cmd": None, "poll": None})
    seen = []
    b.on_reload(lambda t, s: seen.append((t, s)))
    first = b._seen
    b._observe({"tick": 100, "seq": 5}, first)
    newer = b._seen
    b._observe({"tick": 101, "seq": 6}, newer)
    b._observe({"tick": 99, "seq": 4}, newer)                  # sent before tick 101 was seen
    assert seen == [] and b.reloads == 0 and b.last_tick == 101 and b.last_seq == 6
    b._observe({"tick": 50, "seq": 1}, b._seen)                # sent after: a real load
    assert seen == [(50, 1)] and b.reloads == 1 and b.last_seq == 1


def test_report_reload_runs_the_callbacks():
    b = Bridge(connections={"cmd": None, "poll": None})
    seen = []
    b.on_reload(lambda t, s: seen.append((t, s)))
    b.report_reload(7, 3)
    assert seen == [(7, 3)] and b.reloads == 1


async def test_late_stored_answer_after_a_retry_is_no_reload(bridge, fake):
    await bridge.request("hello")
    issued = bridge._seen
    await bridge.request("hello")
    bridge._observe({"tick": 1, "seq": 0, "ok": True, "v": 1}, issued - 1)
    assert bridge.reloads == 0


# ---------------------------------------------------------------- narrower cases

async def test_owners_enough_after_the_cut_was_read_is_still_his(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    plan_done(fake, job, status="failed", code="cancelled", marks="ds", at=1)
    await core.packages.step()                                 # the bridge saw the cut first
    assert pk(core, p["id"])["paused_reason"] == "cancelled"
    core.packages.on_cancel_all("h1", by="owner")
    q = pk(core, p["id"])
    assert q["paused_reason"] == "cancelled" and q["paused_by"] == "owner"
    ev = kinds(told, "package_paused")[-1][1]
    assert ev["reason"] == "cancelled" and ev["paused_by"] == "owner"


async def test_a_package_resumed_after_the_load_is_not_paused_again(core, fake, body, monkeypatch):
    p = put(core)
    put(core, "h2", name="второе тело")
    await core._ensure_started()
    core.packages.on_reload()
    assert pk(core, p["id"])["paused_reason"] == "reloaded"
    real = core.packages._reconcile
    calls = []

    async def flaky(h):
        calls.append(h)
        if h == "h1" and calls.count("h1") == 1:
            raise PartnerError("internal", "the file cannot be written now")
        return await real(h)
    monkeypatch.setattr(core.packages, "_reconcile", flaky)
    await core.packages.step()                                 # h1 failed: the re-read goes on
    assert core.packages.reconcile
    setp(core, p["id"], status="queued", paused_reason=None)   # the strategist resumed it
    await core.packages.step()
    assert not core.packages.reconcile
    assert pk(core, p["id"])["status"] in ("queued", "running")


async def test_a_yes_spent_elsewhere_is_no_expired_one(core, fake, body, told):
    p = leave_package(core, L.now() - L.PACKAGE_LEAVE_MAX_AGE - 60)

    def spent(d):
        d["questions"]["h1"][0]["uses"] = 1
    core.ledger().mutate(spent)
    await core.packages.step()
    q = pk(core, p["id"])
    assert q["status"] == "failed" and not body.acts
    assert not [x for x in kinds(told, "package_paused") if x[1]["reason"] == "leave_expired"]


async def test_stale_posting_does_not_take_a_plan_of_another_length(core, fake, body):
    p = put(core)
    await core._ensure_started()
    setp(core, p["id"], status="posting", posting_from="queued", posting_by="dead", posting_at=0,
         posting_seq=fake.mod.seq)
    plan_done(fake, 41, steps=5, done=5, marks="ddddd")       # the pilot's own plan
    await core.packages.step()
    await core.packages.step()
    q = pk(core, p["id"])
    assert q.get("job") != 41 and len(body.acts) == 1


def test_late_reply_from_the_left_timeline_does_not_fake_a_second_load():
    b = Bridge(connections={"cmd": None, "poll": None})
    seen = []
    b.on_reload(lambda t, s: seen.append((t, s)))
    b._observe({"tick": 1000, "seq": 90}, b._seen)
    before_load = b._seen                                      # a request goes before the load
    b._observe({"tick": 500, "seq": 10}, b._seen)              # the loaded save answers first
    assert seen == [(500, 10)]
    b._observe({"tick": 1001, "seq": 91}, before_load)         # the old timeline's late answer
    assert b.last_tick == 500 and b.last_seq == 10
    b._observe({"tick": 505, "seq": 11}, b._seen)
    assert seen == [(500, 10)] and b.reloads == 1 and b.last_tick == 505


async def test_an_ended_package_cannot_be_cancelled_again(core, fake, body, told):
    p, job = await run_one(core, fake, body)
    plan_done(fake, job, status="failed", code="no_items", at=1, marks="f")
    await core.packages.step()
    assert pk(core, p["id"])["status"] == "failed"
    with pytest.raises(PartnerError) as e:
        await core.packages.cancel("h1", p["id"], by="strategist")
    assert e.value.code == "not_found"
    assert pk(core, p["id"])["status"] == "failed" and not kinds(told, "package_cancelled")
