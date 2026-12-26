"""The packages file: the owner's answers, the terms and the binding of his «да», the order ids
that outlive a restart, the kept inboxes, the timeline of the save, the places a package takes the
body to, and a broken file put aside."""
import json

import pytest

from factorio_partner import ledger as L
from factorio_partner.errors import PartnerError


@pytest.fixture(autouse=True)
def notes_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("FP_NOTES_DIR", str(tmp_path / "notes"))


_said = iter(range(1000, 10**6))


def answered(data, helper, q, said="да", at=None):
    """Close question ``q`` with the owner's words ``said`` (each time a new message)."""
    L.answer(data, helper, q["id"], None, said=said, said_seq=next(_said))
    if at is not None:
        L.find_question(data, q["id"], [helper])[1]["answered_at"] = at
    return L.find_question(data, q["id"], [helper])[1]


def call_q(data, helper="h1", do="deconstruct", target="u7", order=None, task=None, perm=("deconstruct_owner",)):
    return L.ask(data, helper, "разобрать печь?", 10, order, "pilot", list(perm), seq=5, use="call",
                 bind={"helper": helper, "do": do, "target": target}, task=task)


# ---------------------------------------------------------------- the owner's answer
@pytest.mark.parametrize("text", ["да", "Да!", "ок", "ага, бери", "да, пожалуйста", "можно", "+", "угу",
                                  "да конечно", "давай же", "yes", "забирай"])
def test_a_short_yes_is_yes(text):
    assert L.answer_kind(text) == "yes" and L.said_yes(text) and not L.said_no(text)


@pytest.mark.parametrize("text", ["да нет", "конечно нет", "давай не сейчас", "можно позже", "нет",
                                  "неа", "не бери", "не трогай", "потом", "подожди", "погоди", "рано",
                                  "да, но потом", "стоп", "отмена", "не надо", "Нет, не надо", "no",
                                  "ок, но не сейчас"])
def test_any_refusal_is_no(text):
    assert L.answer_kind(text) == "no" and L.said_no(text) and not L.said_yes(text)


@pytest.mark.parametrize("text", ["конечно", "ну да", "да бери все печи и сундуки тоже", "что?", "",
                                  "посмотрим", None, 5])
def test_anything_else_is_no_yes(text):
    assert L.answer_kind(text) == "other" and not L.said_yes(text)


# ---------------------------------------------------------------- the terms of a «да»
def test_terms_have_one_source():
    assert L.APPROVED_MAX_AGE == L.LEAVE_TERMS["call"]["max_age_s"] == 1800.0
    assert L.CALL_LEAVE_USES == L.LEAVE_TERMS["call"]["uses"] == 3
    assert L.PACKAGE_LEAVE_MAX_AGE == L.LEAVE_TERMS["package"]["max_age_s"] == 3600.0
    t = L.leave_terms("call")
    t["uses"] = 99
    assert L.LEAVE_TERMS["call"]["uses"] == 3            # a copy
    assert L.leave_terms_text("call") == "«да» — на 30 минут, 3 действия"
    assert L.leave_terms_text("package") == "«да» — на 60 минут, один пакет"
    with pytest.raises(PartnerError) as e:
        L.leave_terms("forever")
    assert e.value.code == "bad_args"


# ---------------------------------------------------------------- order ids
def test_order_ids_go_on_after_a_restart():
    data = L._empty()
    assert L.next_order_id(data) == "o1"
    assert L.next_order_id(data) == "o2"
    assert data["onext"] == 3


def test_order_ids_never_fall_behind_the_file():
    data = L._empty()
    data["packages"].append({"id": "pk1", "order": "o7", "paused_for": "o12"})
    data["history"].append({"id": "pk0", "order": "o3"})
    data["questions"] = {"h1": [{"id": "q1", "order": "o15", "answer": "o4"}]}
    assert L.next_order_id(data) == "o16"
    data["onext"] = 2                                     # an older counter loses to the file
    data["orders"] = {"inbox": {"*": [{"id": "o40"}]}, "taken": {}}
    assert L.next_order_id(data) == "o41"
    data["onext"] = 100                                   # a counter ahead stays ahead
    assert L.next_order_id(data) == "o100"


def test_order_counter_and_inboxes_do_not_move_rev(tmp_path):
    led = L.Ledger("s1")
    led.mutate(lambda d: L.add(d, "h1", {"name": "p", "steps": []}, 1))
    rev = led.data()["rev"]
    oid = led.mutate(L.next_order_id)
    led.mutate(lambda d: L.save_orders(d, {"h1": [{"id": oid, "text": "уголь"}]}, {}))
    led.mutate(lambda d: L.new_epoch(d, 5))
    assert led.data()["rev"] == rev
    # a fresh process reads the counter from the file
    assert L.Ledger("s1").mutate(L.next_order_id) == "o2"


# ---------------------------------------------------------------- the kept inboxes
def test_orders_kept_in_the_file_come_back():
    data = L._empty()
    inbox = {"h1": [{"id": "o1", "text": "уголь"}], "*": [{"id": "o2", "text": "печи"}], "BAD KEY": [{"id": "o3"}]}
    taken = {"h1": [{"id": f"o{i}"} for i in range(30)]}
    L.save_orders(data, inbox, taken)
    inbox["h1"][0]["text"] = "changed"                   # the file keeps its own copy
    got_in, got_taken = L.load_orders(data)
    assert got_in == {"h1": [{"id": "o1", "text": "уголь"}], "*": [{"id": "o2", "text": "печи"}]}
    assert len(got_taken["h1"]) == L.ORDERS_TAKEN_KEEP and got_taken["h1"][-1] == {"id": "o29"}
    got_in["h1"].clear()
    assert L.load_orders(data)[0]["h1"]                  # load gives copies


def test_orders_of_another_timeline_are_not_loaded():
    data = L._empty()
    L.save_orders(data, {"h1": [{"id": "o1"}]}, {})
    L.new_epoch(data, 100)
    assert L.load_orders(data) == ({}, {})
    data["orders"] = "broken"
    assert L.load_orders(data) == ({}, {})
    assert L.load_orders(L._empty()) == ({}, {})


# ---------------------------------------------------------------- the question's text and binding
def test_question_text_is_what_the_owner_reads():
    data = L._empty()
    q = L.ask(data, "h1", "ставить печи у [gps=10,20]?", 1)
    assert q["text"] == "ставить печи у [gps=10,20]?" and q["use"] == "package" and q["epoch"] == 0
    for bad in ("x" * (L.QUESTION_MAX + 1), "печи [item=iron-plate]?", "печи]?", "две\nстроки", "  "):
        with pytest.raises(PartnerError) as e:
            L.ask(data, "h1", bad, 1)
        assert e.value.code == "bad_args"
    assert len(L.open_questions(data, "h1")) == 1        # a refused question takes no number either
    assert data["qnext"] == 2


def test_call_question_needs_body_and_action():
    data = L._empty()
    for kw in ({"use": "call"}, {"use": "call", "bind": {"helper": "h1"}},
               {"bind": {"helper": "h1"}, "asker": "pilot"}, {"use": "sometimes"},
               {"use": "call", "bind": {"helper": "H 1", "do": "mine"}},
               {"use": "call", "bind": {"helper": "h1", "do": "rm -rf"}},
               {"use": "call", "bind": {"helper": "h1", "do": "mine", "target": "x" * 81}},
               {"use": "call", "bind": {"helper": "h1", "do": "mine", "extra": 1}},
               {"task": "x1"}):
        asker = kw.pop("asker", None)
        with pytest.raises(PartnerError) as e:
            L.ask(data, "h1", "можно?", 1, asker=asker, **kw)
        assert e.value.code == "bad_args", kw
    q = call_q(data, task="t3")
    assert q["use"] == "call" and q["bind"] == {"helper": "h1", "do": "deconstruct", "target": "u7"}
    assert q["task"] == "t3"
    # the pilot's question is about single calls: without the body and the action it is refused
    with pytest.raises(PartnerError) as e:
        L.ask(data, "h1", "можно?", 1, "o1", "pilot", ["take_lines"])
    assert e.value.code == "bad_args"


def test_call_target_names_what_a_call_acts_on():
    assert L.call_target("deconstruct", {"target": {"unit_number": 42, "pos": {"x": 1, "y": 2}}}) == "u42"
    assert L.call_target("rotate", {"target": {"name": "inserter", "pos": {"x": 1.5, "y": -2.4}}}) == "inserter@2,-2"
    assert L.call_target("insert", {"target": "armor"}) == "armor"
    assert L.call_target("walk", {"to": {"x": 1, "y": 2}}) is None
    assert L.call_target("walk", None) is None
    assert len(L.call_target("x", {"target": {"name": "a" * 100, "pos": {"x": 0, "y": 0}}})) == L.BIND_TARGET_MAX


# ---------------------------------------------------------------- the leave of single calls
def test_a_call_leave_is_for_its_body_action_target_order_and_task():
    data = L._empty()
    data["tasks"] = {"h1": [{"id": "t3", "status": "open"}]}
    q = call_q(data, order="o1", task="t3")
    answered(data, "h1", q)
    ok = {"helper": "h1", "do": "deconstruct", "target": "u7", "task": "t3"}
    assert L.call_leave_problem(data, ["h1"], q["id"], "o1", **ok) is None
    for k, v in (("helper", "h2"), ("do", "mine"), ("target", "u8"), ("task", "t4")):
        assert L.call_leave_problem(data, ["h1"], q["id"], "o1", **dict(ok, **{k: v})) is not None, k
    assert "o2" in L.call_leave_problem(data, ["h1"], q["id"], "o2", **ok)
    data["tasks"]["h1"][0]["status"] = "done"
    assert "закрыто" in L.call_leave_problem(data, ["h1"], q["id"], "o1", **ok)


def test_a_call_leave_without_order_or_task_binds_to_the_body():
    data = L._empty()
    q = call_q(data, target=None)
    answered(data, "h1", q)
    assert L.call_leave_problem(data, ["h1"], q["id"], helper="h1", do="deconstruct", target="u99") is None
    assert L.call_leave_problem(data, ["h1"], q["id"], helper="h2", do="deconstruct") is not None


def test_a_package_question_gives_no_call_leave():
    data = L._empty()
    q = L.ask(data, "h1", "разобрать?", 1, "o1", None, ["deconstruct_owner"],
              bind={"helper": "h1", "do": "deconstruct"})
    answered(data, "h1", q)
    why = L.call_leave_problem(data, ["h1"], q["id"], "o1", helper="h1", do="deconstruct")
    assert why is not None and "отдельных" in why


def test_a_call_leave_is_used_up_and_comes_back_when_the_mod_did_not_take_it():
    data = L._empty()
    q = call_q(data)
    answered(data, "h1", q)
    ok = {"helper": "h1", "do": "deconstruct", "target": "u7"}
    for _ in range(L.CALL_LEAVE_USES):
        assert L.take_call_leave(data, ["h1"], q["id"], **ok) == ["deconstruct_owner"]
    assert isinstance(L.take_call_leave(data, ["h1"], q["id"], **ok), str)
    assert L.give_back_call_leave(data, ["h1"], q["id"]) is True
    q2 = L.find_question(data, q["id"], ["h1"])[1]
    assert q2["uses"] == L.CALL_LEAVE_USES - 1 and q2["returned"] == 1
    assert L.take_call_leave(data, ["h1"], q["id"], **ok) == ["deconstruct_owner"]
    # never below zero, an unknown question gives nothing back
    fresh = call_q(data)
    assert L.give_back_call_leave(data, ["h1"], fresh["id"]) is False
    assert L.give_back_call_leave(data, ["h1"], "q999") is False


def test_a_call_leave_needs_a_yes_in_time():
    data = L._empty()
    q = call_q(data)
    answered(data, "h1", q, said="да нет")
    assert "не явное" in L.call_leave_problem(data, ["h1"], q["id"], helper="h1", do="deconstruct", target="u7")
    q = call_q(data)
    answered(data, "h1", q, at=1000.0)
    ok = {"helper": "h1", "do": "deconstruct", "target": "u7"}
    assert L.call_leave_problem(data, ["h1"], q["id"], at=1000.0 + L.APPROVED_MAX_AGE - 1, **ok) is None
    assert "старше" in L.call_leave_problem(data, ["h1"], q["id"], at=1000.0 + L.APPROVED_MAX_AGE + 1, **ok)


def test_a_call_leave_without_the_body_and_the_action_gives_nothing():
    data = L._empty()
    q = call_q(data, order="o1")
    answered(data, "h1", q)
    for kw in ({}, {"helper": "h1"}, {"do": "deconstruct"}, {"target": "u7"}):
        assert L.call_leave_problem(data, ["h1"], q["id"], "o1", **kw) is not None, kw
        assert isinstance(L.take_call_leave(data, ["h1"], q["id"], "o1", **kw), str), kw
    assert "uses" not in L.find_question(data, q["id"], ["h1"])[1]
    # a question bound to no action (an old file) gives no leave to single calls either
    L.find_question(data, q["id"], ["h1"])[1].pop("bind")
    assert L.call_leave_problem(data, ["h1"], q["id"], "o1", helper="h1", do="deconstruct",
                                target="u7") is not None


def test_a_call_leave_used_for_calls_gives_no_package_and_back():
    data = L._empty()
    q = call_q(data, order="o1")
    answered(data, "h1", q)
    assert L.take_call_leave(data, ["h1"], q["id"], "o1", helper="h1", do="deconstruct", target="u7")         == ["deconstruct_owner"]
    assert "отдельных" in L.package_bind_problem(data, "h1", q["id"], None)
    p = L.ask(data, "h1", "взять?", 1, "o1", None, ["take_chests"])
    answered(data, "h1", p)
    L.bind_package(data, "h1", p["id"], "pk1")
    assert L.call_leave_problem(data, ["h1"], p["id"], "o1", helper="h1", do="collect") is not None


# ---------------------------------------------------------------- the leave of a package
def pkg(order="o1", approved="q1"):
    return {"order": order, "approved": approved, "anchor": {"x": 0, "y": 0}, "steps": []}


def test_a_package_question_without_perm_gives_no_leave():
    data = L._empty()
    q = L.ask(data, "h1", "построить печи?", 1, "o1")
    answered(data, "h1", q)
    assert "perm" in L.leave_problem(data, "h1", pkg(approved=q["id"]), None)
    assert L.package_leave_keys(data, "h1", pkg(approved=q["id"])) == []
    q = L.ask(data, "h1", "взять из сундуков?", 1, "o1", None, ["take_chests"])
    answered(data, "h1", q)
    assert L.leave_problem(data, "h1", pkg(approved=q["id"]), None) is None
    assert L.package_leave_keys(data, "h1", pkg(approved=q["id"])) == ["take_chests"]


def test_a_package_leave_is_not_a_call_leave_nor_another_bodys():
    data = L._empty()
    q = call_q(data, order="o1")
    answered(data, "h1", q)
    assert "не о пакете" in L.leave_problem(data, "h1", pkg(approved=q["id"]), None)
    q = L.ask(data, "*", "взять?", 1, "o1", None, ["take_chests"], bind={"helper": "h2"})
    answered(data, "*", q)
    assert "другом помощнике" in L.leave_problem(data, "*", pkg(approved=q["id"]), None, helper="h1")
    assert L.leave_problem(data, "*", pkg(approved=q["id"]), None, helper="h2") is None


def test_a_bound_package_question_needs_the_body_to_check():
    data = L._empty()
    q = L.ask(data, "*", "взять?", 1, "o1", None, ["take_chests"], bind={"helper": "h2"})
    answered(data, "*", q)
    assert "другом помощнике" in L.leave_problem(data, "*", pkg(approved=q["id"]), None)


def test_one_yes_is_one_package_even_after_it_finished():
    data = L._empty()
    q = L.ask(data, "h1", "взять?", 1, "o1", None, ["take_chests"])
    answered(data, "h1", q)
    assert L.package_bind_problem(data, "h1", q["id"], None) is None
    p = L.add(data, "h1", {"name": "a", "steps": []}, 1)
    L.bind_package(data, "h1", q["id"], p["id"])
    p.update(job=5, runs=1)
    assert L.package_bind_problem(data, "h1", q["id"], p["id"]) is None
    p["status"] = "verified"
    L._prune(data)
    assert "один пакет" in L.package_bind_problem(data, "h1", q["id"], None)
    assert L.package_bind_problem(data, "h1", q["id"], "pk9") is not None
    # a package cancelled after its plan went to the mod keeps the «да» too
    data["history"][-1].update(status="cancelled")
    assert "один пакет" in L.package_bind_problem(data, "h1", q["id"], None)
    # one cancelled before it was ever sent frees it for its corrected copy
    data["history"][-1] = {"id": p["id"], "helper": "h1", "status": "cancelled"}
    assert L.package_bind_problem(data, "h1", q["id"], None) is None
    data["history"][-1]["posting_at"] = 1.0             # it was being sent when cancelled
    assert L.package_bind_problem(data, "h1", q["id"], None) is not None
    data["history"].clear()                             # no record of it: counts as one that ran
    assert L.package_bind_problem(data, "h1", q["id"], None) is not None


def test_a_package_leave_wants_a_whole_yes():
    data = L._empty()
    for said in ("давай не сейчас", "можно позже", "конечно нет"):
        q = L.ask(data, "h1", "взять?", 1, "o1", None, ["take_chests"])
        answered(data, "h1", q, said=said)
        assert "не явное" in L.leave_problem(data, "h1", pkg(approved=q["id"]), None)


# ---------------------------------------------------------------- the timeline of the save
def test_a_load_of_the_save_asks_open_questions_again_and_voids_old_answers():
    data = L._empty()
    old = L.ask(data, "h1", "взять?", 1, "o1", None, ["take_chests"], seq=3)
    answered(data, "h1", old)
    q = L.ask(data, "h1", "ещё?", 2, "o1", None, ["take_chests"], seq=4)
    L.mark_asked(data, "h1", q["id"], 6, 50, True)
    assert L.new_epoch(data, 30) == 1 and L.epoch(data) == 1 and data["epoch_tick"] == 30
    again = L.reask_list(data, "h1")
    assert [x["id"] for x in again] == [q["id"]]
    assert not {"seq", "tick", "chat_n", "chat_seq"} & set(again[0])
    assert "до загрузки" in L.leave_problem(data, "h1", pkg(approved=old["id"]), None)
    # said again in the new timeline, then answered: the «да» counts
    L.mark_asked(data, "h1", q["id"], 2, 40, True)
    got = L.find_question(data, q["id"], ["h1"])[1]
    assert "reask" not in got and got["epoch"] == 1 and got["seq"] == 2 and got["tick"] == 40
    assert L.reask_list(data, "h1") == []
    answered(data, "h1", got)
    assert L.leave_problem(data, "h1", pkg(approved=q["id"]), None) is None
    # a new question carries the new epoch
    assert L.ask(data, "h1", "и это?", 41)["epoch"] == 1


def test_a_question_not_said_again_after_a_load_takes_no_answer():
    data = L._empty()
    q = L.ask(data, "h1", "взять?", 1, "o1", None, ["take_chests"], seq=3)
    L.new_epoch(data, 5)
    with pytest.raises(PartnerError) as e:
        L.answer(data, "h1", q["id"], None, said="да", said_seq=9)
    assert e.value.code == "bad_args" and "loaded" in e.value.text
    assert L.find_question(data, q["id"], ["h1"])[1]["status"] == "open"
    L.mark_asked(data, "h1", q["id"], 10, 6, True)
    assert L.answer(data, "h1", q["id"], None, said="да", said_seq=11)["status"] == "answered"


def test_an_old_timeline_call_leave_is_refused():
    data = L._empty()
    q = call_q(data)
    answered(data, "h1", q)
    L.new_epoch(data, 1)
    assert "до загрузки" in L.call_leave_problem(data, ["h1"], q["id"], helper="h1", do="deconstruct",
                                                 target="u7")


# ---------------------------------------------------------------- where a package takes the body
def duty(radius=10):
    return {"tasks": {"h1": [{"id": "t1", "status": "open", "duty": True,
                              "area": {"center": {"x": 0, "y": 0}, "radius": radius}}]}}


def test_every_step_place_counts_for_a_duty():
    data = duty()
    lim = 10 + L.DUTY_SLACK
    for step in ({"do": "place", "args": {"pos": {"x": lim + 5, "y": 0}}},
                 {"do": "build_layout", "args": {"anchor": {"x": 0, "y": lim + 5}}},
                 {"do": "build_ghosts", "args": {"area": {"left_top": {"x": -5, "y": -5},
                                                          "right_bottom": {"x": lim + 1, "y": 5}}}},
                 {"do": "connect_entities", "args": {"from": {"pos": {"x": 0, "y": 0}},
                                                     "to": {"pos": {"x": -lim - 3, "y": 0}}}},
                 {"do": "rotate", "args": {"target": {"name": "belt", "pos": {"x": lim + 2, "y": 0}}}},
                 {"do": "collect", "args": {"items": {"coal": 5}, "center": {"x": lim + 9, "y": 0}}}):
        p = {"anchor": {"x": 0, "y": 0}, "steps": [step]}
        assert L.duty_blocking(data, "h1", p)["id"] == "t1", step
    near = {"anchor": {"x": 0, "y": 0}, "steps": [{"do": "place", "args": {"pos": {"x": 5, "y": 0}}},
                                                  {"do": "craft", "args": {"recipe": "gear", "count": 5}}]}
    assert L.duty_blocking(data, "h1", near) is None
    # relative cells of a layout are no places on the map
    lay = {"anchor": {"x": 0, "y": 0}, "steps": [{"do": "build_layout", "args": {
        "anchor": {"x": 1, "y": 1}, "entities": [{"name": "x", "pos": {"x": 500, "y": 500}}]}}]}
    assert L.duty_blocking(data, "h1", lay) is None


def test_get_items_counts_its_search_circle():
    data = duty(radius=100)
    small = {"anchor": {"x": 0, "y": 0}, "steps": [{"do": "get_items", "args": {"items": {"coal": 5}, "radius": 20}}]}
    assert L.duty_blocking(data, "h1", small) is None
    wide = {"anchor": {"x": 0, "y": 0}, "steps": [{"do": "get_items", "args": {"items": {"coal": 5}, "radius": 128}}]}
    assert L.duty_blocking(data, "h1", wide)["id"] == "t1"
    default = {"anchor": {"x": 50, "y": 0}, "steps": [{"do": "get_items", "args": {"items": {"coal": 5}}}]}
    assert L.duty_blocking(data, "h1", default)["id"] == "t1"     # 50 + 64 > 110


def test_steps_to_the_owner_and_mining_count_for_a_duty():
    data = duty(radius=30)
    for step in ({"do": "walk", "args": {"to": "player"}},
                 {"do": "approach", "args": {"to": "player"}},
                 {"do": "mine", "args": {"item": "stone", "count": 5}},
                 {"do": "mine", "args": {"resource": "coal", "near": {"x": 10, "y": 0}, "count": 5}},
                 {"do": "get_items", "args": {"items": {"coal": 5}, "radius": 5}}):
        p = {"anchor": {"x": 0, "y": 0}, "steps": [step]}
        assert L.duty_blocking(data, "h1", p)["id"] == "t1", step
    one = {"anchor": {"x": 0, "y": 0}, "steps": [{"do": "mine", "args": {
        "target": {"name": "rock", "pos": {"x": 3, "y": 3}}, "count": 1}}]}
    assert L.duty_blocking(data, "h1", one) is None


def test_package_outside_any_circle():
    p = {"anchor": {"x": 0, "y": 0}, "steps": [{"do": "walk", "args": {"to": {"x": 30, "y": 40}}}]}
    assert L.package_outside(p, {"x": 0, "y": 0}, 49) is True
    assert L.package_outside(p, {"x": 0, "y": 0}, 51) is False
    assert L.package_outside(p, {"bad": 1}, 51) is False


# ---------------------------------------------------------------- a broken file
def test_a_broken_file_is_put_aside_and_the_backup_comes_back():
    led = L.Ledger("s2")
    led.mutate(lambda d: L.add(d, "h1", {"name": "first", "steps": []}, 1))
    led.mutate(lambda d: L.add(d, "h1", {"name": "second", "steps": []}, 2))
    bak = led.path.with_name(L.FILE + ".bak")
    assert [p["name"] for p in json.loads(bak.read_text(encoding="utf-8"))["packages"]] == ["first"]
    led.path.write_text("{ not json", encoding="utf-8")
    fresh = L.Ledger("s2")
    assert [p["name"] for p in fresh.data()["packages"]] == ["first"]
    got = fresh.take_recovered()
    assert got["from"] == "bak" and got["bad"].startswith(L.FILE + ".bad-")
    assert (led.path.parent / got["bad"]).read_text(encoding="utf-8") == "{ not json"
    assert fresh.take_recovered() is None
    # the next change goes on from the recovered copy
    fresh.mutate(lambda d: L.add(d, "h1", {"name": "third", "steps": []}, 3))
    assert [p["name"] for p in L.Ledger("s2").data()["packages"]] == ["first", "third"]


def test_a_broken_file_without_backup_starts_empty_and_is_kept():
    led = L.Ledger("s3")
    led.path.parent.mkdir(parents=True, exist_ok=True)
    led.path.write_text(json.dumps({"packages": "nope"}), encoding="utf-8")
    assert led.data()["packages"] == []
    assert led.recovered["from"] == "empty"
    assert len(list(led.path.parent.glob(L.FILE + ".bad-*"))) == 1


def test_a_broken_file_that_cannot_be_put_aside_is_never_written_over(monkeypatch):
    led = L.Ledger("s4")
    led.mutate(lambda d: L.add(d, "h1", {"name": "first", "steps": []}, 1))
    led.path.write_text("garbage", encoding="utf-8")
    real = L.os.replace

    def replace(src, dst):
        if str(src) == str(led.path):
            raise PermissionError("busy")
        return real(src, dst)
    monkeypatch.setattr(L.os, "replace", replace)
    with pytest.raises(PartnerError) as e:
        led.mutate(lambda d: L.add(d, "h1", {"name": "second", "steps": []}, 2))
    assert e.value.code == "internal"
    assert led.path.read_text(encoding="utf-8") == "garbage"


def test_a_file_that_cannot_be_read_is_never_written_over(monkeypatch):
    led = L.Ledger("s5")
    led.mutate(lambda d: L.add(d, "h1", {"name": "first", "steps": []}, 1))
    before = led.path.read_bytes()
    fresh = L.Ledger("s5")          # knows nothing of the file yet
    real = type(led.path).read_bytes

    def read_bytes(self):
        if str(self) == str(led.path):
            raise PermissionError("busy")
        return real(self)
    monkeypatch.setattr(type(led.path), "read_bytes", read_bytes)
    with pytest.raises(PartnerError) as e:
        fresh.mutate(lambda d: L.add(d, "h1", {"name": "second", "steps": []}, 2))
    assert e.value.code == "internal"
    monkeypatch.undo()
    assert led.path.read_bytes() == before
