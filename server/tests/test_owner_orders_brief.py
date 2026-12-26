"""The owner's hold in partner_brief, where his orders go (held bodies, names, live pilots), orders
that outlive a restart and a load of the save, «забудь» of a taken order, the owner's «да» bound to
one body, action and target, rule questions, the mod's settings and the helper name."""
import json

import pytest

from factorio_partner import address
from factorio_partner import core as C
from factorio_partner import ledger as L
from factorio_partner import roles as R
from factorio_partner import savenotes
from factorio_partner.core import Core
from factorio_partner.errors import PartnerError

from conftest import make_bridge
from fake_rcon import FakeModError
from test_ledger import Body

VKEY = "v" * 40
SKEY = "s" * 40
P1 = "a" * 40
P2 = "b" * 40
CHEST = {"name": "iron-chest", "pos": {"x": 10.5, "y": 20.5}}
TAKE_LINES = {"items": {"iron-plate": 50}, "from_lines": True}


@pytest.fixture(autouse=True)
def env(tmp_path, monkeypatch):
    monkeypatch.setenv("FP_NOTES_DIR", str(tmp_path / "notes"))
    monkeypatch.setenv("FP_SAVE_NAME", "stand")
    monkeypatch.delenv("FP_CHAT_SETTLE", raising=False)
    monkeypatch.delenv("FP_HELPER_NAME", raising=False)


@pytest.fixture
def home(home):
    (home / "helpers.json").write_text(json.dumps({
        "*": {"voice": VKEY, "strategist": SKEY}, "h1": {"pilot": P1}, "h2": {"pilot": P2},
    }), encoding="utf-8")
    return home


@pytest.fixture
def body(fake):
    return Body(fake.mod)


async def refused(coro) -> PartnerError:
    with pytest.raises(PartnerError) as ei:
        await coro
    return ei.value


def owner_said(fake, text, **extra):
    return fake.mod.emit("player_said", {"player": "Owner", "owner": True, "text": text, **extra},
                         helper=None)["seq"]


async def register(core):
    for k, h in ((VKEY, "h1"), (SKEY, "h1"), (P1, "h1"), (P2, "h2")):
        await core.op_brief(h, k)


def says(fake, since=0):
    return [(r.get("helper"), r["args"]["text"]) for r in fake.mod.requests[since:] if r.get("op") == "say"]


async def events(core, h, key, kind=None):
    evs = (await core.op_wait(h, key, timeout=0))["events"]
    return [e for e in evs if kind is None or e["kind"] == kind]


def pkg(steps=None, **kw):
    p = {"name": "буры", "anchor": {"x": 10, "y": 20},
         "steps": steps or [{"do": "walk", "args": {"to": {"x": 1, "y": 2}}}],
         "verify": [{"kind": "stock", "item": "iron-plate", "at_least": 10}]}
    p.update(kw)
    return p


# ---------------------------------------------------------------- the owner's hold in partner_brief

async def test_a_held_body_is_held_in_the_brief_never_idle(core, fake, body):
    await register(core)
    tick = fake.mod.tick
    body.hold = {"h1": {"kind": "come", "tick": tick - 1200 * 60, "seq": 3, "named": False, "by": "chat",
                        "failed": "other_surface"}}
    b = await core.op_brief("h1", VKEY)
    assert b["work"]["body"]["do"] == "held"
    h = b["work"]["body"]["hold"]
    assert h["kind"] == "come" and h["named"] is False and h["by"] == "chat" and h["failed"] == "other_surface"
    assert h["ago_s"] >= 1200
    row = {r["helper"]: r for r in b["bodies"]["helpers"]}
    assert row["h1"]["do"] == "held" and row["h1"]["hold"]["kind"] == "come"
    assert row["h2"]["do"] is None and "hold" not in row["h2"]
    # the follow «иди ко мне» started: the job shows, the hold with it
    body.job = {"job": 4, "do": "follow", "by": "owner"}
    work = (await core.op_brief("h1", P1))["work"]
    assert work["body"]["do"] == "follow" and work["body"]["hold"]["kind"] == "come"
    assert work["body"]["by"] == "owner"


async def test_a_body_the_game_does_not_answer_for_is_still_held(core, fake, body):
    await register(core)

    def state(a, e):
        if e.get("helper") == "h2":
            raise FakeModError("helper_dead", "dead")
        return {"job": None, "queue": 0, "body": "character", "module_errors": 0,
                "reflexes": ["flee", "evacuate"], "flee": {"since_tick": fake.mod.tick - 6000},
                "evacuate": {"owner": True, "phase": "watch", "held": 0,
                             "box": {"left_top": {"x": 0, "y": 0}, "right_bottom": {"x": 9, "y": 9}}}}
    fake.mod.handlers["state"] = state
    body.hold = {"h2": {"kind": "stop", "tick": fake.mod.tick, "named": True, "by": "panel"}}
    b = await core.op_brief("h1", VKEY)
    row = {r["helper"]: r for r in b["bodies"]["helpers"]}
    assert row["h2"]["do"] == "held" and row["h2"]["hold"]["named"] is True and "body_missing" in row["h2"]
    assert row["h2"]["hold"]["by"] == "panel"
    w = b["work"]["body"]
    assert w["reflexes"] == ["flee", "evacuate"] and w["flee"]["since_s"] >= 90
    assert w["evacuate"] == {"owner": True, "phase": "watch", "held": 0}       # no box for the voice


# ---------------------------------------------------------------- where an order goes

async def test_a_word_the_mod_answered_is_no_order(core, fake, body):
    await register(core)
    seq = owner_said(fake, "что делаешь?", word={"kind": "status", "helpers": ["h1"]})
    e = await refused(core.op_order("h1", VKEY, seq, "что делаешь", "small", to="h1"))
    assert e.code == "bad_args" and "owner's word" in e.text


async def test_an_order_naming_no_body_keeps_a_hold_said_by_name(core, fake, body):
    await register(core)
    body.hold = {"h1": {"kind": "stop", "named": True}, "h2": {"kind": "stop"}}
    n = len(fake.mod.requests)
    await core.op_order("h1", VKEY, owner_said(fake, "строим оборону"), "оборона", "large")
    lifted = [r["helper"] for r in fake.mod.requests[n:] if r.get("op") == "owner_hold"
              and r["args"].get("release")]
    assert lifted == ["h2"]
    # an order naming the body lifts its hold
    n = len(fake.mod.requests)
    await core.op_order("h1", VKEY, owner_said(fake, "Claude, принеси угля"), "уголь", "small")
    lifted = [r["helper"] for r in fake.mod.requests[n:] if r.get("op") == "owner_hold"
              and r["args"].get("release")]
    assert lifted == ["h1"]


async def test_an_order_the_voice_sends_to_a_body_lifts_its_named_hold_only_if_the_owner_named_it(
        core, fake, body):
    await register(core)
    body.hold = {"h1": {"kind": "stop", "named": True}}
    n = len(fake.mod.requests)
    await core.op_order("h1", VKEY, owner_said(fake, "принеси угля"), "уголь", "small", to="h1")
    assert not [r for r in fake.mod.requests[n:] if r.get("op") == "owner_hold" and r["args"].get("release")]
    n = len(fake.mod.requests)
    await core.op_order("h1", VKEY, owner_said(fake, "Claude, принеси камня"), "камень", "small", to="h1")
    lifted = [r["helper"] for r in fake.mod.requests[n:] if r.get("op") == "owner_hold"
              and r["args"].get("release")]
    assert lifted == ["h1"]


async def test_large_orders_pause_the_packages_of_the_bodies_they_are_for(core, fake, body, monkeypatch):
    await register(core)
    calls = []

    async def large(box, order):
        calls.append(("large", box, order["id"]))

    async def urgent(h, order):
        calls.append(("urgent", h, order["id"]))
    monkeypatch.setattr(core.packages, "on_large_order", large)
    monkeypatch.setattr(core.packages, "on_urgent_order", urgent, raising=False)
    a = (await core.op_order("h1", VKEY, owner_said(fake, "бросайте всё, строим оборону"), "оборона",
                             "large"))["order"]
    b = (await core.op_order("h1", VKEY, owner_said(fake, "Claude h2, построй печи"), "печи", "large"))["order"]
    c = (await core.op_order("h1", VKEY, owner_said(fake, "срочно патроны"), "патроны", "small", urgent=True,
                             to="h1"))["order"]
    assert calls == [("large", R.SHARED, a["id"]), ("large", "h2", b["id"]), ("urgent", "h1", c["id"])]
    assert b["helper"] is None and b["helpers"] == ["h2"]


async def test_the_small_and_the_large_part_of_one_message(core, fake, body):
    await register(core)
    seq = owner_said(fake, "Claude h2, принеси железа, а потом постройте печи")
    small = await core.op_order("h1", VKEY, seq, "принеси железа", "small")
    large = await core.op_order("h1", VKEY, seq, "постройте печи", "large")
    assert small["to"]["helper"] == "h2" and large["to"]["role"] == "strategist"
    assert large["said_for"] == ["h2", "strategist"]


async def test_a_body_without_a_live_pilot_gets_no_orders_or_tasks(core, fake, body):
    await register(core)
    clock = {"t": 10_000.0}
    core.clock = lambda: clock["t"]
    core._born = 0.0
    core._pilot_seen = {"h1": clock["t"]}
    assert core.pilot_alive("h1") and not core.pilot_alive("h2")
    r = await core.op_order("h1", VKEY, owner_said(fake, "принеси угля"), "уголь", "small")
    assert r["to"]["helper"] == "h1"
    e = await refused(core.op_order("h1", VKEY, owner_said(fake, "Claude h2, принеси угля"), "уголь", "small"))
    assert e.code == "not_found" and "нет пилота" in e.text
    e = await refused(core.op_task("h1", SKEY, "give", to="h2", text="дежурь у буров"))
    assert e.code == "not_found" and "нет пилота" in e.text
    clock["t"] += C.PILOT_ALIVE_S + 1
    assert not core.pilot_alive("h1")
    core._pilot_waits["h1"] = 1                         # a pilot that waits is alive
    assert core.pilot_alive("h1")


async def test_a_body_launched_without_a_pilot_is_not_alive_from_the_start(cfg, fake, body, home, monkeypatch):
    monkeypatch.setenv("FP_HELPERS", "h1")
    c2 = Core(cfg, make_bridge(cfg), poll_interval=0.01, forge_module="tests_no_such_forge_module")
    try:
        assert c2.pilot_alive("h1") and not c2.pilot_alive("h2")
    finally:
        await c2.close()


async def test_a_replaced_package_resumes_on_the_very_order_that_lifted_the_stop(core, fake, body):
    await register(core)
    p = (await core.op_ledger("h1", SKEY, "put", package=pkg()))["package"]

    def stop(d):
        q = next(x for x in d["packages"] if x["id"] == p["id"])
        q.update(status="paused", paused_reason="owner_stop", paused_by="owner", paused_tick=fake.mod.tick - 1)
    core.ledger().mutate(stop)
    e = await refused(core.op_ledger("h1", SKEY, "resume", id=p["id"]))
    assert e.code == "bad_args"
    o = (await core.op_order("h1", VKEY, owner_said(fake, "принеси железо, потом достраивай"), "железо", "small",
                             to="h1"))["order"]
    core.packages.on_hold_released("h1", o["id"])
    assert (await core.op_ledger("h1", SKEY, "resume", id=p["id"]))["package"]["status"] == "queued"


async def test_an_order_that_was_not_written_can_be_given_again(core, fake, body, monkeypatch):
    await register(core)
    seq = owner_said(fake, "принеси угля")
    led, real = core.ledger(), core.ledger().mutate

    def busy(fn):
        raise PartnerError("internal", "busy")
    monkeypatch.setattr(led, "mutate", busy)
    assert (await refused(core.op_order("h1", VKEY, seq, "уголь", "small", to="h1"))).code == "internal"
    monkeypatch.setattr(led, "mutate", real)
    assert (await core.op_order("h1", VKEY, seq, "уголь", "small", to="h1"))["order"]["text"] == "уголь"


# ---------------------------------------------------------------- orders on disk

async def test_orders_and_their_ids_outlive_a_restart(cfg, core, fake, body):
    await register(core)
    first = (await core.op_order("h1", VKEY, owner_said(fake, "принеси угля"), "уголь", "small",
                                 to="h1"))["order"]
    c2 = Core(cfg, make_bridge(cfg), poll_interval=0.01, forge_module="tests_no_such_forge_module")
    try:
        for k, h in ((VKEY, "h1"), (P1, "h1")):
            await c2.op_brief(h, k)
        assert [o["id"] for o in (await c2.op_inbox("h1", P1))["orders"]] == [first["id"]]
        nxt = (await c2.op_order("h1", VKEY, owner_said(fake, "и камня"), "камень", "small", to="h1"))["order"]
        assert int(nxt["id"][1:]) > int(first["id"][1:])
    finally:
        await c2.close()


async def test_a_load_of_the_save_drops_the_orders_and_says_which(cfg, core, fake, body):
    await register(core)
    await core.op_order("h1", VKEY, owner_said(fake, "принеси угля"), "уголь", "small", to="h1")
    core._on_reload(5, fake.mod.seq)
    ev = [e for e in await events(core, "h1", VKEY) if e["kind"] == "orders_dropped"]
    assert ev and ev[0]["data"]["reason"] == "reloaded" and "уголь" in ev[0]["data"]["say"]
    assert [o["text"] for o in ev[0]["data"]["orders"]] == ["уголь"]
    assert (await events(core, "h1", P1, "orders_dropped"))
    assert L.load_orders(core.ledger().data()) == ({}, {})


async def test_a_done_order_reads_done(core, fake, body):
    await register(core)
    o = (await core.op_order("h1", VKEY, owner_said(fake, "принеси угля"), "уголь", "small", to="h1"))["order"]
    await core.op_inbox("h1", P1, ack=[o["id"]])
    work = (await core.op_brief("h1", P1))["work"]
    assert [x["state"] for x in work["orders"]] == ["taken"]
    out = await core.op_inbox("h1", P1, done=[o["id"]])
    assert out["done"] == [o["id"]]
    work = (await core.op_brief("h1", P1))["work"]
    assert [x["state"] for x in work["orders"]] == ["done"]
    _inbox, taken = L.load_orders(core.ledger().data())     # «готово» outlives a restart
    assert [o.get("done") for o in taken["h1"]] == [True]
    assert (await refused(core.op_inbox("h1", P1, done=["o999"]))).code == "bad_args"
    assert (await refused(core.op_inbox("h1", VKEY, done=[o["id"]]))).code == "not_allowed"


# ---------------------------------------------------------------- «забудь»

async def test_forget_reaches_a_small_order_the_pilot_took(core, fake, body):
    await register(core)
    o = (await core.op_order("h1", VKEY, owner_said(fake, "копай уголь"), "уголь", "small", to="h1"))["order"]
    await core.op_inbox("h1", P1, ack=[o["id"]])
    await events(core, "h1", P1)
    out = await core.op_ledger("h1", VKEY, "forget", said_seq=owner_said(fake, "забудь про уголь"),
                               what={"order": o["id"]})
    assert out["forgot"][0]["id"] == o["id"] and out["forgot"][0]["taken"] is True
    ev = await events(core, "h1", P1, "owner_forgot")
    assert ev and ev[0]["data"]["order"] == o["id"] and ev[0]["data"]["text"] == "уголь"
    work = (await core.op_brief("h1", P1))["work"]
    assert [x["state"] for x in work["orders"]] == ["forgotten"]


async def test_a_package_for_a_forgotten_order_is_refused(core, fake, body):
    await register(core)
    o = (await core.op_order("h1", VKEY, owner_said(fake, "построй печи"), "печи", "large"))["order"]
    await core.op_inbox("h1", SKEY, ack=[o["id"]])
    await core.op_ledger("h1", VKEY, "forget", said_seq=owner_said(fake, "забудь про печи"),
                         what={"all_of_order": o["id"]})
    e = await refused(core.op_ledger("h1", SKEY, "put", pkg(order=o["id"])))
    assert e.code == "bad_args" and "снял" in e.text


# ---------------------------------------------------------------- one message: an answer or an order

async def test_one_message_is_an_answer_or_an_order_never_both(core, fake, body):
    await register(core)
    q = (await core.op_ledger("h1", SKEY, "ask", text="ставить печи?"))["question"]
    yes = owner_said(fake, "да, и принеси угля")
    await core.op_ledger("h1", SKEY, "answer", id=q["id"], said_seq=yes)
    e = await refused(core.op_order("h1", VKEY, yes, "уголь", "small", to="h1"))
    assert e.code == "bad_args" and "it is no order" in e.text
    q2 = (await core.op_ledger("h1", SKEY, "ask", text="а шину?"))["question"]
    seq = owner_said(fake, "принеси камня")
    await core.op_order("h1", VKEY, seq, "камень", "small", to="h1")
    e = await refused(core.op_order("h1", VKEY, seq, "да", "large", answer_to=q2["id"]))
    assert e.code == "bad_args" and "answers no question" in e.text


# ---------------------------------------------------------------- the owner's «да» for one call

async def pilot_leave(core, fake, do="get_items", target=None, perm="take_lines", order=True):
    o = None
    if order:
        o = (await core.op_order("h1", VKEY, owner_said(fake, "принеси плит"), "плиты", "small",
                                 to="h1"))["order"]
    q = (await core.op_ledger("h1", P1, "ask", text="можно взять?", order=o["id"] if o else None,
                              perm=perm, do=do, target=target))["question"]
    await core.op_ledger("h1", P1, "answer", id=q["id"], said_seq=owner_said(fake, "да"))
    return o, q


async def test_a_yes_is_for_one_target(core, fake, body):
    await register(core)
    o, q = await pilot_leave(core, fake, do="deconstruct", target={"unit_number": 5}, perm="deconstruct_owner")
    assert q["bind"] == {"helper": "h1", "do": "deconstruct", "target": "u5"}
    assert "(постройка №5)" in q["text"]
    e = await refused(core.op_act("h1", P1, "deconstruct", {"target": {"unit_number": 6}},
                                  approved=q["id"], order=o["id"]))
    assert e.code == "bad_args" and "u5" in e.text
    await core.op_act("h1", P1, "deconstruct", {"target": {"unit_number": 5}}, approved=q["id"], order=o["id"])
    act = [r for r in fake.mod.requests if r.get("op") == "act"][-1]
    assert act["owner_ok"] == ["deconstruct_owner"]


async def test_a_pilot_question_needs_the_action(core, fake, body):
    await register(core)
    e = await refused(core.op_ledger("h1", P1, "ask", text="можно?", perm="take_lines"))
    assert e.code == "bad_args" and "bind" in e.text
    e = await refused(core.op_ledger("h1", P1, "ask", text="можно?", perm="take_lines", do="get_items", to="h2"))
    assert e.code == "bad_args" and "own body" in e.text
    e = await refused(core.op_ledger("h1", P1, "ask", text="можно?", do="get_items", target={"x": 1}))
    assert e.code == "bad_args" and "target" in e.text
    e = await refused(core.op_ledger("h1", SKEY, "note", text="иду", do="get_items"))
    assert e.code == "bad_args" and "only with action=ask" in e.text


async def test_asking_for_the_same_leave_again_closes_the_older_question(core, fake, body):
    await register(core)
    ids = [(await core.op_ledger("h1", P1, "ask", text="можно?", perm="take_lines", do="get_items"))["question"]["id"]
           for _ in range(L.QUESTIONS_OPEN_MAX + 2)]
    assert [q["id"] for q in L.open_questions(core.ledger().data(), "h1")] == ids[-1:]
    await core.op_ledger("h1", P1, "answer", id=ids[-1], said_seq=owner_said(fake, "да"))
    e = await refused(core.op_act("h1", P1, "get_items", TAKE_LINES, approved=ids[0]))
    assert e.code == "bad_args"
    await core.op_act("h1", P1, "get_items", TAKE_LINES, approved=ids[-1])


async def test_a_question_without_a_target_says_any(core, fake, body):
    await register(core)
    ask = lambda **k: core.op_ledger("h1", P1, "ask", text="можно?", perm="deconstruct_owner", **k)  # noqa: E731
    assert "(любая цель)" in (await ask(do="deconstruct"))["question"]["text"]
    assert "(каждый целиком)" in (await ask(do="plan"))["question"]["text"]
    assert (await refused(ask(do="plan", target={"unit_number": 5}))).code == "bad_args"


async def test_a_leave_does_not_go_into_a_save_loaded_during_a_pause(core, fake, body):
    await register(core)
    o, q = await pilot_leave(core, fake)
    core.bridge.paused, core.bridge.last_tick = True, 10**7      # the reply will bring a lower tick
    e = await refused(core.op_act("h1", P1, "get_items", TAKE_LINES, approved=q["id"], order=o["id"]))
    assert e.code == "bad_args" and not [r for r in fake.mod.requests if r.get("op") == "act"]


async def test_a_plain_pilot_question_needs_no_action_and_gives_no_leave(core, fake, body):
    await register(core)
    q = (await core.op_ledger("h1", P1, "ask", text="куда нести плиты?"))["question"]
    assert q["from"] == "pilot" and "perm" not in q and not q["text"].startswith("Разрешить")
    await core.op_ledger("h1", P1, "answer", id=q["id"], said_seq=owner_said(fake, "да"))
    e = await refused(core.op_act("h1", P1, "get_items", TAKE_LINES, approved=q["id"]))
    assert e.code == "bad_args"
    assert not [r for r in fake.mod.requests if r.get("op") == "act"]


async def test_the_question_head_is_never_cut(core, fake, body):
    await register(core)
    long = "можно взять плиты из ленты у печей, а то сундуки пустые и стройка стоит " * 4
    q = (await core.op_ledger("h1", P1, "ask", text=long[:200], perm=["take_lines", "take_chests"],
                              do="get_items"))["question"]
    assert q["text"].startswith("Разрешить Claude: брать из выходов линий и машин хозяина; брать из свободных")
    assert L.leave_terms_text("call") in q["text"] and len(q["text"]) <= L.QUESTION_MAX
    assert q["text"].endswith("…")


async def test_a_use_comes_back_when_the_mod_does_not_take_the_call(core, fake, body, monkeypatch):
    await register(core)
    o, q = await pilot_leave(core, fake)

    def no(a, e):
        raise FakeModError("needs_owner_ok", "x")
    fake.mod.handlers["act"] = no
    await refused(core.op_act("h1", P1, "get_items", TAKE_LINES, approved=q["id"], order=o["id"]))
    got = L.find_question(core.ledger().data(), q["id"], ["h1"])[1]
    assert got["uses"] == 0 and got["returned"] == 1
    # a lost answer: the mod may have done it — nothing comes back
    real = core._mod

    async def lost(op, *a, **kw):
        if op == "act":
            raise PartnerError("transport_timeout", "x")
        return await real(op, *a, **kw)
    monkeypatch.setattr(core, "_mod", lost)
    await refused(core.op_act("h1", P1, "get_items", TAKE_LINES, approved=q["id"], order=o["id"]))
    assert L.find_question(core.ledger().data(), q["id"], ["h1"])[1]["uses"] == 1


async def test_a_yes_about_a_task_needs_no_order(core, fake, body):
    await register(core)
    t = (await core.op_task("h1", SKEY, "give", to="h1", text="принеси плиты к печам"))["task"]
    q = (await core.op_ledger("h1", SKEY, "ask", text="можно с ленты?", perm="take_lines", use="call",
                              to="h1", do="get_items", task=t["id"]))["question"]
    assert q["task"] == t["id"] and q["bind"]["helper"] == "h1"
    await core.op_ledger("h1", SKEY, "answer", id=q["id"], said_seq=owner_said(fake, "да"))
    await core.op_act("h1", P1, "get_items", TAKE_LINES, approved=q["id"])
    assert [r for r in fake.mod.requests if r.get("op") == "act"][-1]["owner_ok"] == ["take_lines"]
    await core.op_task("h1", SKEY, "cancel", id=t["id"])
    e = await refused(core.op_act("h1", P1, "get_items", TAKE_LINES, approved=q["id"]))
    assert e.code == "bad_args" and "закрыто" in e.text
    # the order alone is no leave
    assert (await refused(core.op_act("h1", P1, "walk", {"to": "player"}, order="o1"))).code == "bad_args"


# ---------------------------------------------------------------- the owner's rules

async def test_a_rule_is_removed_only_on_the_owners_yes(core, fake, body):
    await register(core)
    savenotes.op("stand", "rules", "add", "уголь не трогать")
    out = await core.op_notes("h1", VKEY, "rules", "remove", n=1, said_seq=owner_said(fake, "убери правило 1"))
    assert out["pending_remove"] == 1 and len(savenotes.load("stand", "rules")) == 1
    assert "Удалить правило 1: «уголь не трогать" in says(fake)[-1][1]
    e = await refused(core.op_notes("h1", VKEY, "rules", "confirm", said_seq=owner_said(fake, "да нет")))
    assert e.code == "bad_args" and len(savenotes.load("stand", "rules")) == 1
    assert says(fake)[-1][1] == C.RULE_DROPPED_SAY["no"]
    await core.op_notes("h1", VKEY, "rules", "remove", n=1, said_seq=owner_said(fake, "убери правило"))
    out = await core.op_notes("h1", VKEY, "rules", "confirm", said_seq=owner_said(fake, "да"))
    assert out["removed"] == 1 and savenotes.load("stand", "rules") == []


async def test_a_word_the_mod_answered_does_not_drop_the_rule_question(core, fake, body):
    await register(core)
    await core.op_notes("h1", VKEY, "rules", "add", "мусор — в бак", said_seq=owner_said(fake, "запомни"))
    word = owner_said(fake, "что делаешь?", word={"kind": "status", "helpers": ["h1"]})
    e = await refused(core.op_notes("h1", VKEY, "rules", "confirm", said_seq=word))
    assert e.code == "bad_args" and "still waits" in e.text
    await core.op_notes("h1", VKEY, "rules", "confirm", said_seq=owner_said(fake, "да"))
    assert savenotes.listing("stand", "rules")[0]["text"].startswith("мусор — в бак")


async def test_a_rule_question_past_its_time_says_so(core, fake, body):
    await register(core)
    await core.op_notes("h1", VKEY, "rules", "add", "мусор — в бак", said_seq=owner_said(fake, "запомни"))
    fake.mod.tick += C.RULE_CONFIRM_MAX_AGE + 100
    await core.op_state("h1", P1)
    n = len(fake.mod.requests)
    await core.panel_poll()
    assert [t for _, t in says(fake, n)] == [C.RULE_DROPPED_SAY["timeout"]]
    assert not core._rule_waits()


async def test_rules_keep_no_brackets_but_a_place(core, fake, body):
    with pytest.raises(PartnerError):
        savenotes.clean_rule("мусор [item=stone] в бак")
    assert savenotes.clean_rule("мусор в бак у [gps=10,20]") == "мусор в бак у [gps=10,20]"


async def test_auto_on_its_own_needs_the_owner_to_ask_for_it(core, fake, body):
    fake.mod.handlers["settings"] = lambda a, e: {"perms": {"auto": "auto"}}
    await register(core)
    out = await core.op_notes("h1", VKEY, "rules", "add", "AUTO", said_seq=owner_said(fake, "запомни это"))
    assert out.get("auto") != "written" and out["pending"] == "AUTO"
    assert savenotes.auto_state("stand")["on"] is False
    # a bare «сам» in other words is no request for AUTO; «работай сам» is
    out = await core.op_notes("h1", VKEY, "rules", "add", "AUTO", said_seq=owner_said(fake, "сам принеси железо"))
    assert out.get("auto") != "written"
    for text in ("автоматизируй красную науку", "поставь автомат у стены", "не включай auto"):
        out = await core.op_notes("h1", VKEY, "rules", "add", "AUTO", said_seq=owner_said(fake, text))
        assert out.get("auto") != "written", text
    out = await core.op_notes("h1", VKEY, "rules", "add", "AUTO", said_seq=owner_said(fake, "работай сам"))
    assert out["auto"] == "written" and savenotes.auto_state("stand")["on"] is True


# ---------------------------------------------------------------- the mod's settings and the helper name

async def test_a_failed_read_keeps_the_last_good_settings(core, fake, body):
    fake.mod.handlers["settings"] = lambda a, e: {"perms": {"auto": "deny"}}
    assert (await core.settings())["perms"]["auto"] == "deny"

    def broken(a, e):
        raise FakeModError("internal", "boom")
    fake.mod.handlers["settings"] = broken
    assert (await core.settings(fresh=True))["perms"]["auto"] == "deny"


async def test_panel_auto_turns_nothing_on_when_the_settings_do_not_read(core, fake, body):
    fake.mod.handlers["settings"] = lambda a, e: {"perms": {"auto": "ask"}}
    await register(core)
    await core.settings()

    def broken(a, e):
        raise FakeModError("internal", "boom")
    fake.mod.handlers["settings"] = broken
    fake.mod.emit("owner_panel", {"action": "auto", "on": True}, helper=None)
    n = len(fake.mod.requests)
    await core.panel_poll()
    assert savenotes.auto_state("stand")["on"] is False
    assert any(t.startswith("AUTO не включён") for _, t in says(fake, n))


async def test_the_helper_name_comes_from_the_mod(core, fake, body):
    fake.mod.handlers["settings"] = lambda a, e: {"helper_name": "Боб"}
    await register(core)
    r = await core.op_order("h1", VKEY, owner_said(fake, "Боб2, принеси угля"), "уголь", "small")
    assert r["to"] == {"helper": "h2", "role": "pilot", "by": "name"}
    assert core.body_name("h2") == "Боб h2"


async def test_a_save_without_a_name_is_told(core, fake, body, monkeypatch):
    monkeypatch.delenv("FP_SAVE_NAME")
    b = await core.op_brief("h1", P1)
    assert b["save"] == "default" and "FP_SAVE_NAME" in b["save_unnamed"]


# ---------------------------------------------------------------- who speaks, what wakes the voice

async def test_the_shared_voice_speaks_under_a_living_body(core, fake, body):
    fake.mod.handlers["helper_list"] = lambda a, e: {"helpers": [{"id": "h1", "state": "dead"},
                                                                 {"id": "h2", "state": "alive"}]}
    await register(core)
    n = len(fake.mod.requests)
    out = await core.op_say("h1", VKEY, "вернусь через минуту")
    assert says(fake, n) == [("h2", "вернусь через минуту")] and out["said_by"] == "h2"
    fake.mod.handlers["helper_list"] = lambda a, e: {"helpers": [{"id": "h1", "state": "dead"},
                                                                 {"id": "h2", "state": "removed"}]}
    n = len(fake.mod.requests)
    await core.op_say("h2", VKEY, "я тут")
    assert says(fake, n) == [("h1", "я тут")]


def test_the_voice_wakes_on_how_work_ended_and_on_the_body():
    for kind in ("package_verified", "package_failed", "package_cancelled", "package_paused", "died",
                 "respawned", "helper_lost", "come_failed", "evacuate_waiting", "orders_dropped",
                 "ledger_recovered", "reflex_blocked"):
        assert R.keep(R.VOICE, {"kind": kind, "loud": True}) == "wake", kind
    for kind in ("respawned", "package_failed", "package_cancelled", "orders_dropped"):
        assert R.keep(R.STRATEGIST, {"kind": kind, "loud": True}) == "wake", kind
    assert R.capability("partner_inbox", {"done": ["o1"]}) == "partner_inbox.write"


# ---------------------------------------------------------------- after a load of the save

async def test_after_a_load_a_question_is_said_again_before_it_is_answered(core, fake, body):
    await register(core)
    q = (await core.op_ledger("h1", SKEY, "ask", text="ставить печи?"))["question"]
    core._on_reload(5, fake.mod.seq)
    await register(core)
    e = await refused(core.op_ledger("h1", SKEY, "answer", id=q["id"], said_seq=owner_said(fake, "да")))
    assert e.code == "bad_args"
    n = len(fake.mod.requests)
    await core.panel_poll()
    assert [t for _, t in says(fake, n)] == ["ставить печи?"]
    out = await core.op_ledger("h1", SKEY, "answer", id=q["id"], said_seq=owner_said(fake, "да"))
    assert out["question"]["status"] == "answered"


async def test_a_broken_packages_file_is_told(core, fake, body):
    await register(core)
    path = L.path_for("stand")
    core.ledger().mutate(lambda d: L.set_note(d, "h1", "иду", 1))
    core.ledger().mutate(lambda d: L.set_note(d, "h1", "иду дальше", 2))     # the first copy goes to .bak
    path.write_text("{broken", encoding="utf-8")
    await core.panel_poll()
    ev = await events(core, "h1", VKEY, "ledger_recovered")
    assert ev and ev[0]["data"]["from"] == "bak" and "резервную копию" in ev[0]["data"]["say"]


# ---------------------------------------------------------------- «запусти N» in the owner's words

@pytest.mark.parametrize("words,now,n", [
    ("запусти двух помощников", 1, 2), ("добавь одного", 2, 3), ("убери одного", 3, 2),
    ("запусти ещё 2", 1, 3), ("оставь одного", 4, 1), ("добавь пятерых", 3, 5), ("запусти помощников", 2, None),
])
def test_scale_reads_the_number_from_the_owners_words(words, now, n):
    assert C._scale_n(words, now) == n


def test_address_takes_the_mods_name_before_the_environment(monkeypatch):
    monkeypatch.setenv("FP_HELPER_NAME", "Env")
    assert address.base_name("Боб") == "Боб" and address.base_name(None) == "Env"
