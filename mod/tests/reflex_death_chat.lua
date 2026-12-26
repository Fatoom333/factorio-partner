-- Смерть, возрождение и отступление говорят хозяину в чат; крючки died и corpse_taken; возврат к делу
-- после отступления не теряет задачи с неизвестным прогрессом.
local S = require("stubs")
local B = require("stubs_b")
local H = require("stubs_h")

local function death_mod() return require("scripts.reflexes.death") end

local function said(fragment)
  local n = 0
  for _, m in ipairs(game.printed) do
    if m:find(fragment, 1, true) then n = n + 1 end
  end
  return n
end

S.suite("reflex_death_chat", {
  { "смерть: строка в чат с меткой места трупа и временем возрождения, said в событии", function()
      local _, h = H.setup()
      S.move(h, { x = 20.26, y = -7.04 })
      B.tick(15)
      H.damage(h, 300, H.enemy({ x = 21, y = -7 }))
      S.eq(said("Погиб у [gps=20,-7,nauvis]. Вернусь через 10 с."), 1, S.dump(game.printed))
      local d = B.events("died")[1].data
      S.eq({ d.said, d.surface, d.respawn_s }, { true, "nauvis", 10 })
  end },

  { "возрождение: строка «Вернулся» с меткой трупа; забранный труп не называется", function()
      local _, h = H.setup()
      h.force.set_spawn_position({ x = -50.5, y = 12.5 }, S.nauvis)
      S.move(h, { x = 20, y = 0 })
      B.tick(15)
      H.damage(h, 300, H.enemy({ x = 21, y = 0 }))
      B.tick(610)
      S.eq(said("Вернулся. Мой труп — [gps=20,0,nauvis]."), 1, S.dump(game.printed))
      local r = B.events("respawned")[1].data
      S.eq(r.corpse, { pos = { x = 20, y = 0 }, surface = "nauvis" })
      S.eq(r.said, true)
      -- второй раз: труп уже забран — в строке его нет
      death_mod().corpse_taken("h1")
      local body = H.body()
      S.move(body, { x = -40, y = 12 })
      B.tick(15)
      H.damage(body, 300, H.enemy({ x = -39, y = 12 }))
      B.tick(700)
      S.eq(B.events("respawned")[2].data.corpse, { pos = { x = -40, y = 12 }, surface = "nauvis" },
        "новая смерть — новый труп")
  end },

  { "вторая смерть по дороге к трупу: первый труп остаётся своим", function()
      local _, h = H.setup()
      S.move(h, { x = 20, y = 0 })
      B.tick(15)
      H.damage(h, 300, H.enemy({ x = 21, y = 0 }))
      B.tick(700)
      local body = H.body()
      S.move(body, { x = -40, y = 12 })
      B.tick(15)
      H.damage(body, 300, H.enemy({ x = -39, y = 12 }))
      B.tick(5)
      local list = storage.reflex_state.h1.corpses
      S.eq(#list, 2)
      S.eq(list[1].pos, { x = 20, y = 0 })
      S.eq(death_mod().last_corpse("h1").pos, { x = -40, y = 12 })
      death_mod().corpse_taken("h1")
      S.eq(death_mod().last_corpse("h1").pos, { x = 20, y = 0 }, "забран последний — очередь первого")
  end },

  { "возрождение без трупа в записи: просто «Вернулся.»", function()
      local _, h = H.setup()
      B.tick(5)
      H.damage(h, 300, H.enemy({ x = 3, y = 0 }))
      death_mod().corpse_taken("h1")
      B.tick(700)
      S.eq(said("Вернулся."), 1)
      S.eq(said("Мой труп"), 0)
      S.eq(B.events("respawned")[1].data.corpse, nil)
  end },

  { "отступление: «Отхожу от …» раз за эпизод, а не на каждый переход", function()
      local _, h = H.setup()
      H.set{ { type = "flee" } }
      B.tick(5)
      local foe = H.enemy({ x = h.position.x + 10, y = h.position.y })
      H.wait("reflex_fired")
      S.eq(said("Отхожу от small-biter."), 1, S.dump(game.printed))
      foe.destroy()
      H.wait("reflex_done")
      B.tick(80)
      local foe2 = H.enemy({ x = h.position.x + 10, y = h.position.y })
      H.wait("reflex_fired", 2)
      S.eq(#B.events("reflex_fired"), 2, "второе отступление началось")
      S.eq(said("Отхожу от"), 1, "тот же эпизод — молчим")
      foe2.destroy()
      H.wait("reflex_done", 2)
      B.tick(2000)
      H.enemy({ x = h.position.x + 10, y = h.position.y })
      H.wait("reflex_fired", 3)
      S.eq(said("Отхожу от"), 2, "новый эпизод — снова одна строка")
  end },

  { "крючок died: вызывается при смерти до смены состояния; упавший крючок смерть не ломает", function()
      local _, h = H.setup()
      local d = death_mod()
      local calls = {}
      d.hooks.died.a_fail = function() error("сломался") end
      d.hooks.died.b_ok = function(id, info)
        calls[#calls + 1] = { id = id, info = info, state = storage.helpers.h1.state }
      end
      local before = require("scripts.core.err").module_errors()
      S.move(h, { x = 5.2, y = 1 })
      B.tick(7)
      H.damage(h, 300, H.enemy({ x = 6, y = 1 }))
      S.eq(#calls, 1)
      S.eq(calls[1].id, "h1")
      S.eq(calls[1].state, "alive", "тело ещё alive")
      S.eq(calls[1].info.tick, 7)
      S.eq(calls[1].info.pos, { x = 5.2, y = 1 })
      S.eq(calls[1].info.surface, S.nauvis.index)
      S.eq(require("scripts.core.err").module_errors(), before + 1, "ошибка крючка посчитана")
      S.eq(#B.events("died"), 1)
      d.hooks.died.a_fail, d.hooks.died.b_ok = nil, nil
  end },

  { "corpse_taken: complete=false труп не закрывает, без info — как complete=true; крючок получает флаг", function()
      local _, h = H.setup()
      local d = death_mod()
      local got = {}
      d.hooks.corpse_taken.t = function(id, info) got[#got + 1] = { id = id, info = info } end
      B.tick(9)
      H.damage(h, 300, H.enemy({ x = 3, y = 0 }))
      d.corpse_taken("h1", { complete = false })
      S.eq(d.last_corpse("h1").taken, nil, "частично — труп не забран")
      S.eq(got[1].info.complete, false)
      S.eq(got[1].info.surface, S.nauvis.index)
      S.eq(got[1].info.pos, d.last_corpse("h1").pos)
      d.corpse_taken("h1", { complete = true })
      S.eq(d.last_corpse("h1").taken, true)
      d.last_corpse("h1").taken = nil
      d.corpse_taken("h1")
      S.eq(d.last_corpse("h1").taken, true, "старый вызов без info — как complete=true")
      S.eq(got[3].info.complete, true)
      d.hooks.corpse_taken.t = nil
  end },

  { "возврат к делу: задача с неизвестным прогрессом не возвращается молча, а названа в dropped", function()
      local _, h = H.setup()
      local jobs = require("scripts.core.jobs")
      pcall(jobs.register, {
        name = "opaque", schema = {}, start = function() return nil end, tick = function() return nil end,
        stop = function() end, resume_args = function() return false end,
      })
      H.set{ { type = "flee" } }
      local o = { x = h.position.x, y = h.position.y }
      B.act("walk", { to = { x = o.x + 40, y = o.y } })
      B.act("opaque", {})
      B.tick(5)
      local foe = H.enemy({ x = h.position.x + 10, y = h.position.y })
      H.wait("reflex_fired")
      foe.destroy()
      H.wait("reflex_done")
      local r = H.wait("reflex_resumed")
      S.eq(#r.data.jobs, 1, S.dump(r.data))
      S.eq(r.data.jobs[1]["do"], "walk")
      S.eq(r.data.dropped, { { ["do"] = "opaque", why = "progress_unknown" } })
  end },

  { "возврат к делу: вернуть нечего, но есть неизвестные — reflex_resumed{progress_unknown, dropped}", function()
      local _, h = H.setup()
      local jobs = require("scripts.core.jobs")
      pcall(jobs.register, {
        name = "opaque", schema = {}, start = function() return nil end, tick = function() return nil end,
        stop = function() end, resume_args = function() return false end,
      })
      H.set{ { type = "flee" } }
      B.act("opaque", {})
      B.tick(5)
      local foe = H.enemy({ x = h.position.x + 10, y = h.position.y })
      H.wait("reflex_fired")
      foe.destroy()
      H.wait("reflex_done")
      local r = H.wait("reflex_resumed")
      S.eq(r.data.jobs, {})
      S.eq(r.data.reason, "progress_unknown")
      S.eq(r.data.dropped, { { ["do"] = "opaque", why = "progress_unknown" } })
  end },
})
