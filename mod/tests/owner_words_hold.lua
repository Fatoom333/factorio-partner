-- Слова хозяина: запись hold, снятие вместе с «иди ко мне», слово по имени, «что делаешь» без «свободен»,
-- «иди ко мне» без хозяина, стоп мёртвому телу, одна общая строка ответа.
local S = require("stubs")
local B = require("stubs_b")

local function words() return require("scripts.core.owner_words") end
local jobs = function() return require("scripts.core.jobs") end

local function lines() return game.printed end

local function last_of(kind)
  local r
  for _, e in ipairs(B.events()) do if e.kind == kind then r = e end end
  return r
end

local function count_of(kind)
  local n = 0
  for _, e in ipairs(B.events()) do if e.kind == kind then n = n + 1 end end
  return n
end

local function two_helpers()
  local p, h = B.setup()
  S.okr(S.req("helper_limit", { max = 2 }))
  S.okr(S.req("helper_spawn", {}, "h2"))
  return p, h
end

S.suite("owner_words_hold", {
  { "запись hold: kind, tick, seq, named, by; «иди ко мне» помнит задачу follow", function()
      B.setup()
      S.chat(1, "стоп")
      local ps = last_of("player_said")
      local h = storage.owner_hold.h1
      S.eq({ h.kind, h.seq, h.named, h.by, h.job, h.failed }, { "stop", ps.seq, false, "chat", nil, nil })
      S.eq(h.tick, game.tick)
      S.chat(1, "иди ко мне")
      B.tick(2)
      h = storage.owner_hold.h1
      S.eq({ h.kind, h.named, h.by }, { "come", false, "chat" })
      S.eq(h.job, jobs().active("h1").job)
      local q = S.okr(S.req("owner_hold", {}, "h1"))
      S.eq(q.hold.h1.job, h.job)
  end },

  { "по имени: hold помнит это, событие тоже", function()
      two_helpers()
      S.chat(1, "Claude h2, стоп")
      S.eq(storage.owner_hold.h1, nil)
      S.eq(storage.owner_hold.h2.named, true)
      S.eq(last_of("owner_stop").data.named, true)
      S.eq(last_of("owner_stop").data.by, "chat")
  end },

  { "«продолжай» отменяет и слежку «иди ко мне», тело не плетётся за хозяином", function()
      B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      S.eq(jobs().active("h1")["do"], "follow")
      S.chat(1, "продолжай")
      S.eq(storage.owner_hold.h1, nil)
      S.eq(jobs().active("h1"), nil, "слежка снята")
      S.eq(count_of("come_failed"), 0, "отмена — не провал «иди ко мне»")
      local lines_ = lines()
      S.eq(lines_[#lines_], "Claude: Больше не иду за тобой. Жду задания.")
  end },

  { "новое поручение (owner_hold release) тоже снимает слежку", function()
      B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      S.chat(1, "построй печь у железа")
      local order = last_of("player_said").seq
      S.eq(S.okr(S.req("owner_hold", { release = true, seq = order }, "h1")).released, { "h1" })
      S.eq(jobs().active("h1"), nil)
      S.okr(S.req("act", { ["do"] = "wait", args = { seconds = 1 } }, "h1"))
  end },

  { "hold по имени снимает только сообщение с этим именем", function()
      two_helpers()
      S.chat(1, "Claude h2, стоп")
      S.chat(1, "строй оборону")
      local plain = last_of("player_said").seq
      local e = S.err(S.req("owner_hold", { release = true, seq = plain }, "h2"), "bad_args")
      S.ok(tostring(e.text or e.error and e.error.text):find("by name", 1, true), S.dump(e))
      S.ok(storage.owner_hold.h2 ~= nil)
      S.chat(1, "Claude h2, неси уголь")
      local named = last_of("player_said").seq
      S.eq(S.okr(S.req("owner_hold", { release = true, seq = named }, "h2")).released, { "h2" })
      -- безымянный hold снимается безымянным сообщением
      S.chat(1, "стоп")
      S.chat(1, "строй оборону")
      S.eq(S.okr(S.req("owner_hold", { release = true, seq = last_of("player_said").seq }, "h2")).released, { "h2" })
  end },

  { "«что делаешь»: без метки автоответа, пустой — молчит, с задачей — mod_said", function()
      B.setup()
      local before = #lines()
      S.chat(1, "что делаешь?")
      local ps = last_of("player_said")
      S.eq(ps.data.word, { kind = "status", helpers = { "h1" } })
      S.eq(ps.data.auto_reply, nil)
      S.eq(ps.data.mod_said, nil)
      S.eq(#lines(), before, "про «свободен» мод молчит")
      B.act("wait", { seconds = 600 })
      B.tick(3)
      S.chat(1, "чем занят")
      ps = last_of("player_said")
      S.eq(ps.data.mod_said, "Сейчас: жду.")
      S.eq(lines()[#lines()], "Claude: Сейчас: жду.")
      S.chat(1, "стоп")
      S.chat(1, "статус")
      S.eq(last_of("player_said").data.mod_said, "Стою по твоему слову.")
      S.eq(words().status_text("h1"), "Стою по твоему слову.")
  end },

  { "текст статуса: действия по-русски, неизвестное не светит код", function()
      B.setup()
      B.act("wait", { seconds = 600 })
      B.tick(3)
      jobs().active("h1")["do"] = "very_new_action"
      S.eq(words().status_text("h1"), "Сейчас: выполняю задачу.")
      jobs().active("h1")["do"] = "connect_entities"
      S.eq(words().status_text("h1"), "Сейчас: соединяю постройки.")
  end },

  { "статус показывает отступление и охрану", function()
      B.setup()
      storage.reflex_state = { h1 = { flee = { started = 5, threat = { name = "small-biter", pos = { x = 1, y = 1 } } } } }
      S.eq(words().status_text("h1"), "Отступаю от врага.")
      storage.reflex_state = {}
      local ev = require("scripts.reflexes.evacuate")
      local keep = ev.summary
      ev.summary = function() return { phase = "away", held = 12, waiting = "owner_hold" } end
      S.eq(words().status_text("h1"), "Держу постройки в карманах (12), жду возврата. Жду твоего слова.")
      ev.summary = keep
  end },

  { "«иди ко мне» без хозяина на карте: честный ответ, follow нет, come_failed, hold помнит причину", function()
      local p = B.setup()
      rawset(p, "character", nil)
      S.chat(1, "иди ко мне")
      B.tick(2)
      S.eq(jobs().active("h1"), nil)
      S.eq(lines()[#lines()], "Claude: Не могу подойти: тебя нет на карте. Стою.")
      local h = storage.owner_hold.h1
      S.eq({ h.kind, h.failed, h.job }, { "come", "owner_no_body", nil })
      local cf = last_of("come_failed")
      S.eq(cf.data, { reason = "owner_no_body", said = true })
      S.eq({ cf.helper, cf.loud }, { "h1", true })
      S.eq(last_of("owner_stop").data.follow_failed, { "h1" })
      for _, l in ipairs(lines()) do S.eq(l:find("Иду", 1, true), nil, l) end
  end },

  { "«иди ко мне», пока хозяин на другой планете", function()
      local p = B.setup()
      local other = S.surface{ name = "vulcanus" }
      rawset(p.character, "surface", other)
      S.chat(1, "иди ко мне")
      S.eq(jobs().active("h1"), nil)
      S.eq(storage.owner_hold.h1.failed, "other_surface")
      S.eq(lines()[#lines()], "Claude: Не могу подойти: ты на другой планете. Стою.")
      S.eq(last_of("come_failed").data.reason, "other_surface")
  end },

  { "слежка оборвалась позже (хозяин ушёл из игры): come_failed с причиной, hold помнит", function()
      local p = B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      S.ok(jobs().active("h1") ~= nil)
      p.connected = false
      B.tick(130)
      local cf = last_of("come_failed")
      S.ok(cf ~= nil, "событие должно прийти")
      S.eq(cf.data.reason, "owner_no_body")
      S.eq({ cf.data.said, cf.data.follow_job ~= nil }, { true, true })
      S.eq(storage.owner_hold.h1.failed, "owner_no_body")
      S.eq(count_of("come_failed"), 1, "один раз")
      S.eq(lines()[#lines()], "Claude: Не могу идти за тобой: тебя нет на карте. Стою.")
  end },

  { "слежка оборвалась после сотен других событий: провал всё равно замечен", function()
      local p = B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      local events = require("scripts.core.events")
      for i = 1, 150 do events.emit(nil, "noise", { i = i }) end
      B.tick(61)
      for i = 1, 150 do events.emit(nil, "noise", { i = i }) end
      p.connected = false
      B.tick(250)
      S.eq(storage.owner_hold.h1.failed, "owner_no_body")
      -- B.events видит только первые 200 событий: смотрим хвост буфера
      local tail = events.query(math.max(0, events.last_seq() - 100), nil, 200)
      local n = 0
      for _, e in ipairs(tail) do if e.kind == "come_failed" then n = n + 1 end end
      S.eq(n, 1)
  end },

  { "провал пути follow сказал сам: вторая строка в чат не идёт, событие есть", function()
      local p = B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      local other = S.surface{ name = "vulcanus" }
      rawset(p.character, "surface", other)
      local before = #lines()
      B.tick(130)
      S.eq(storage.owner_hold.h1.failed, "other_surface")
      S.eq(count_of("come_failed"), 1)
      local said = 0
      for i = before + 1, #lines() do
        if lines()[i]:find("Стою", 1, true) then said = said + 1 end
      end
      S.eq(said, 1, S.dump(lines()))
  end },

  { "несколько тел: «Стою.» одной строкой, а не пять раз", function()
      two_helpers()
      local before = #lines()
      S.chat(1, "стоп")
      S.eq(#lines(), before + 1)
      S.eq(lines()[#lines()], "Claude: Стоят: Claude, Claude h2.")
      S.eq(last_of("owner_stop").data.helpers, { "h1", "h2" })
      before = #lines()
      S.chat(1, "продолжай")
      S.eq(#lines(), before + 1)
      S.eq(lines()[#lines()], "Claude: Снял стоп: Claude, Claude h2. Жду задания.")
  end },

  { "слово слышит и мёртвое тело: hold ставится, после возрождения он держит", function()
      B.setup()
      storage.helpers.h1.entity.die()
      S.eq(storage.helpers.h1.state, "dead")
      S.chat(1, "стоп")
      S.eq(storage.owner_hold.h1.kind, "stop")
      S.eq(last_of("owner_stop").data.helpers, { "h1" })
      -- мёртвый говорит
      S.eq(lines()[#lines()], "Claude: Стою.")
      B.tick(require("scripts.reflexes.death").RESPAWN_TICKS + 120)
      S.eq(storage.helpers.h1.state, "alive")
      S.err(S.req("act", { ["do"] = "wait", args = { seconds = 1 } }, "h1"), "owner_hold")
      -- «иди ко мне» мёртвому: тела нет — честно, hold с причиной
      storage.helpers.h1.entity.die()
      S.chat(1, "иди ко мне")
      S.eq(storage.owner_hold.h1.failed, "dead")
      S.eq(last_of("come_failed").data.reason, "dead")
  end },

  { "стоп-слово в начале короткой фразы не глотает поручение", function()
      B.setup()
      local W = words()
      local function kind(t) return W.classify(W.tokens(t)) end
      for _, t in ipairs({ "Отмена, ставь печи", "остановись и копай", "отмена ставь печь", "ладно отмена копай" }) do
        S.eq(kind(t), nil, t)
      end
      for _, t in ipairs({ "отмена", "ладно, отмена", "отмена пожалуйста", "остановись немедленно", "стоп" }) do
        S.eq(kind(t), "stop", t)
      end
      B.act("wait", { seconds = 600 })
      B.tick(3)
      S.chat(1, "Отмена, ставь печи")
      S.ok(jobs().active("h1") ~= nil)
      S.eq(storage.owner_hold and storage.owner_hold.h1, nil)
  end },

  { "срок слежки «иди ко мне» вышел: статус не говорит «иду за тобой»", function()
      B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      S.eq(words().status_text("h1"), "Иду за тобой по твоему слову.")
      jobs().op_cancel({ job = storage.owner_hold.h1.job }, { helper_id = "h1", entity = storage.helpers.h1.entity })
      S.ok(storage.owner_hold.h1 ~= nil)
      S.eq(words().status_text("h1"), "Стою по твоему слову «иди ко мне».")
  end },

  { "«что делаешь» мёртвому телу под hold: мод говорит про hold, слово не уходит агенту как поручение", function()
      B.setup()
      S.chat(1, "стоп")
      storage.helpers.h1.entity.die()
      S.chat(1, "что делаешь")
      local ps = last_of("player_said")
      S.eq(ps.data.word, { kind = "status", helpers = { "h1" } })
      S.eq(ps.data.mod_said, "Стою по твоему слову.")
      S.err(S.req("owner_hold", { release = true, seq = ps.seq }, "h1"), "bad_args")
  end },

  { "owner_hold читает и снимает hold у мёртвого тела", function()
      B.setup()
      S.chat(1, "стоп")
      storage.helpers.h1.entity.die()
      S.eq(S.okr(S.req("owner_hold", {}, "h1")).hold.h1.kind, "stop")
      S.chat(1, "строй оборону")
      S.eq(S.okr(S.req("owner_hold", { release = true, seq = last_of("player_said").seq }, "h1")).released, { "h1" })
      S.okr(S.req("helper_remove", {}, "h1"))
      S.err(S.req("owner_hold", {}, "h1"), "no_helper")
  end },

  { "say работает у мёртвого тела без метки его поверхности и не работает у убранного", function()
      B.setup()
      storage.helpers.h1.entity.die()
      S.okr(S.req("say", { text = "Погиб у (3, 4)." }, "h1"))
      S.eq(lines()[#lines()], "Claude: Погиб у [gps=3,4].")
      S.okr(S.req("helper_remove", {}, "h1"))
      S.err(S.req("say", { text = "тут?" }, "h1"), "no_helper")
  end },
})
