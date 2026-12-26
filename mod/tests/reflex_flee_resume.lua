-- Возврат к делу после отступления: у задач свой остаток (craft, collect, plan), у остальных — те же
-- аргументы; если прогресс неизвестен — false (задача не возвращается молча).
local S = require("stubs")
local C = require("stubs_c")

local function craft(args) return S.okr(C.act("craft", args)).job end
local function action(name) return require("scripts.actions." .. name) end
local function jobs() return require("scripts.core.jobs") end

S.suite("reflex_flee_resume", {
  { "craft: остаток count по сделанному; не начат — как есть; всё сделано — nil; базы нет — false", function()
      local W = C.setup{ items = { ["iron-plate"] = 30 } }
      local job = craft{ recipe = "iron-gear-wheel", count = 10 }
      C.run(65)
      local gears = W.main.get_item_count("iron-gear-wheel")
      S.ok(gears >= 1 and gears < 10, "часть сделана: " .. gears)
      local task = jobs().active("h1")
      S.eq(task.job, job)
      local a = action("craft").resume_args(task)
      S.eq(a, { recipe = "iron-gear-wheel", count = 10 - gears, wait = true })
      -- в очереди и не начата
      S.eq(action("craft").resume_args({ args = { recipe = "iron-gear-wheel", count = 4, wait = true } }),
        { recipe = "iron-gear-wheel", count = 4, wait = true })
      -- задача шла, а базы для подсчёта нет
      S.eq(action("craft").resume_args({ args = { recipe = "x", count = 4 }, started_tick = 3 }), false)
      -- всё сделано
      local done = { args = { recipe = "iron-gear-wheel", count = gears }, started_tick = 3, helper = "h1",
        product = "iron-gear-wheel", base = 0, amount = 1, progress = { done = gears, total = gears } }
      S.eq(action("craft").resume_args(done), nil)
  end },

  { "collect: ищем только остаток; ничего не собрано — всё; собрано всё — nil; учёта нет — false", function()
      C.setup()
      local f = action("collect").resume_args
      local base = { items = { coal = 10, stone = 4 }, radius = 64, from_lines = false }
      S.eq(f({ args = base }), base, "не начата")
      local r = f({ args = base, started_tick = 5, collected = { coal = 6 } })
      S.eq(r.items, { coal = 4, stone = 4 })
      S.eq(r.radius, 64)
      S.eq(base.items, { coal = 10, stone = 4 }, "исходные аргументы не тронуты")
      S.eq(f({ args = base, started_tick = 5, collected = {} }).items, { coal = 10, stone = 4 })
      S.eq(f({ args = base, started_tick = 5, collected = { coal = 10, stone = 9 } }), nil)
      S.eq(f({ args = base, started_tick = 5 }), false)
  end },

  { "collect вживую: после первого склада остаток равен недобранному", function()
      local W = C.setup()
      C.chest({ x = 5.5, y = 0.5 }, { coal = 4 })
      C.chest({ x = 70.5, y = 0.5 }, { coal = 20 })
      local job = S.okr(C.act("collect", { items = { coal = 12 }, radius = 100 })).job
      local got
      for _ = 1, 600 do
        C.run(1)
        local t = jobs().active("h1")
        if t ~= nil and t.job == job and t.collected ~= nil and (t.collected.coal or 0) >= 4 then
          got = action("collect").resume_args(t)
          break
        end
      end
      S.ok(got ~= nil, "первый склад собран")
      S.eq(got.items, { coal = 12 - W.main.get_item_count("coal") })
  end },

  { "plan: текущий шаг продолжается с остатком своего модуля, закончившийся — со следующего", function()
      local W = C.setup{ items = { ["iron-plate"] = 30 } }
      S.okr(C.act("plan", { steps = {
        { ["do"] = "craft", args = { recipe = "iron-gear-wheel", count = 10 } },
        { ["do"] = "wait", args = { seconds = 5 } },
      } }))
      C.run(65)
      local gears = W.main.get_item_count("iron-gear-wheel")
      S.ok(gears >= 1 and gears < 10, "часть сделана: " .. gears)
      local plan = jobs().active("h1")
      local a = action("plan").resume_args(plan)
      S.eq(a.from_step, 1)
      S.eq(a.steps[1].args.count, 10 - gears)
      S.eq(plan.args.steps[1].args.count, 10, "исходный план не тронут")
      S.eq(a.steps[2].args.seconds, 5)
  end },

  { "plan: шаг неизвестного прогресса — false; шаг без своего resume_args — аргументы как были", function()
      C.setup()
      pcall(jobs().register, {
        name = "opaque", schema = {}, start = function() return nil end, tick = function() return nil end,
        stop = function() end, resume_args = function() return false end,
      })
      S.okr(C.act("plan", { steps = { { ["do"] = "opaque", args = {} }, { ["do"] = "wait", args = { seconds = 1 } } } }))
      C.run(3)
      S.eq(action("plan").resume_args(jobs().active("h1")), false)
      S.okr(S.req("cancel", { job = jobs().active("h1").job }, "h1"))
      S.okr(C.act("plan", { steps = { { ["do"] = "wait", args = { seconds = 30 } }, { ["do"] = "wait", args = { seconds = 1 } } } }))
      C.run(3)
      local a = action("plan").resume_args(jobs().active("h1"))
      S.eq({ a.from_step, a.steps[1].args.seconds }, { 1, 30 })
  end },

  { "insert, get_items, extract, pickup: те же аргументы (перенос за один тик, цель get_items — итог в карманах)", function()
      C.setup()
      local cases = {
        { "insert", { target = { unit_number = 5 }, items = { coal = 3 }, auto_supply = true } },
        { "get_items", { items = { ["iron-plate"] = 10 }, radius = 64, from_lines = false } },
        { "extract", { target = { unit_number = 5 }, items = { coal = 3 }, equip = false } },
        { "pickup", { corpse = true } },
      }
      for _, c in ipairs(cases) do
        local task = { args = c[2], started_tick = 4 }
        local r = action(c[1]).resume_args(task)
        S.eq(r, c[2], c[1])
        S.ok(r ~= c[2], c[1] .. ": копия, а не те же таблицы")
      end
      for _, c in ipairs(cases) do S.eq(action(c[1]).resume_args({}), false, c[1] .. ": без аргументов") end
  end },

  { "отступление со снимком: возвращённые задачи — с остатком, а flee.pending_jobs отдаёт второй список", function()
      C.setup{ items = { ["iron-plate"] = 30 } }
      local flee = require("scripts.reflexes.flee")
      pcall(jobs().register, {
        name = "opaque", schema = {}, start = function() return nil end, tick = function() return nil end,
        stop = function() end, resume_args = function() return false end,
      })
      S.okr(C.act("craft", { recipe = "iron-gear-wheel", count = 10 }))
      S.okr(C.act("opaque", {}))
      C.run(65)
      local gears = C.counts(C.W.main)["iron-gear-wheel"]
      local list, dropped = flee.pending_jobs("h1")
      S.eq(#list, 1)
      S.eq(list[1]["do"], "craft")
      S.eq(list[1].args.count, 10 - gears)
      S.eq(dropped, { { ["do"] = "opaque", why = "progress_unknown" } })
  end },
})
