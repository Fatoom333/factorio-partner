-- Разрешения хозяина у collect, get_items, insert: спрашивают только за постройки хозяина,
-- свои склады помощника берутся свободно; автоснабжение insert проверяется.
local S = require("stubs")
local C = require("stubs_c")

local function action_mod(name) return require("scripts.actions." .. name) end

local function chest_inv(ch) return ch.get_inventory(defines.inventory.chest) end

--- Склад, поставленный этим помощником (запись own_built), и склад хозяина (без записи).
local function own_chest(pos, items)
  local e = C.chest(pos, items)
  require("scripts.core.perms").mark_own(e, "h1")
  return e
end
local function owner_chest(pos, items) return C.chest(pos, items) end

local function ask_mode(mode)
  S.owner_ok = nil
  settings.global["partner-perm-take-chests"] = { value = mode }
end

S.suite("hands_perms", {
  { "collect: свой склад помощника — без разрешения, склад хозяина — нужно «да» (или запрет)", function()
      local W = C.setup()
      ask_mode("ask")
      local mine = own_chest({ x = 5.5, y = 0.5 }, { coal = 5 })
      local d, kind = C.wait(S.okr(C.act("collect", { items = { coal = 5 } })).job)
      S.eq(kind, "job_done", S.dump(d))
      S.eq(C.counts(W.main), { coal = 5 })
      S.eq(C.counts(chest_inv(mine)), {})
      -- склад хозяина с нужным предметом: спросить
      local theirs = owner_chest({ x = 6.5, y = 0.5 }, { stone = 5 })
      S.err(C.act("collect", { items = { stone = 5 } }), "needs_owner_ok")
      -- склад хозяина без нужного предмета не мешает
      local d2, k2 = C.wait(S.okr(C.act("collect", { items = { coal = 1 } })).job)
      S.eq(k2, "job_failed", "угля больше нет, но вопроса о разрешении не было: " .. S.dump(d2))
      S.eq(d2.code, "no_items")
      S.owner_ok = { "take-chests" }
      local d3, k3 = C.wait(S.okr(C.act("collect", { items = { stone = 5 } })).job)
      S.eq(k3, "job_done", S.dump(d3))
      S.eq(C.counts(chest_inv(theirs)), {})
      -- запрет: склад хозяина отказ, свой склад можно
      ask_mode("deny")
      owner_chest({ x = 8.5, y = 0.5 }, { ["iron-plate"] = 3 })
      own_chest({ x = 9.5, y = 0.5 }, { ["copper-plate"] = 3 })
      S.err(C.act("collect", { items = { ["iron-plate"] = 3 } }), "owner_forbids")
      local d4, k4 = C.wait(S.okr(C.act("collect", { items = { ["copper-plate"] = 3 } })).job)
      S.eq(k4, "job_done", S.dump(d4))
  end },

  { "collect: склад хозяина появился после постановки — обходится стороной, берётся из своего", function()
      local W = C.setup()
      ask_mode("ask")
      local mine = own_chest({ x = 30.5, y = 0.5 }, { coal = 5 })
      local job = S.okr(C.act("collect", { items = { coal = 5 } })).job
      local theirs = owner_chest({ x = 3.5, y = 0.5 }, { coal = 5 })
      local d, kind = C.wait(job)
      S.eq(kind, "job_done", S.dump(d))
      S.eq(C.counts(W.main), { coal = 5 })
      S.eq(C.counts(chest_inv(theirs)), { coal = 5 }, "чужое не тронуто")
      S.eq(C.counts(chest_inv(mine)), {})
      S.eq(d.detail.refused, "take-chests")
  end },

  { "collect: из-за отказа ничего не собрано — failed с кодом разрешения, а не «ничего нет»", function()
      C.setup()
      ask_mode("ask")
      local mine = own_chest({ x = 30.5, y = 0.5 }, { stone = 1 })
      local job = S.okr(C.act("collect", { items = { coal = 5, stone = 1 } })).job
      mine.destroy()
      owner_chest({ x = 3.5, y = 0.5 }, { coal = 5 })
      local d, kind = C.wait(job)
      S.eq({ kind, d.code }, { "job_failed", "needs_owner_ok" }, S.dump(d))
  end },

  { "get_items: ключи разрешений — только за склады хозяина с нужными предметами; запрос на склад хозяина спрашивает", function()
      local W = C.setup()
      ask_mode("ask")
      local perms = action_mod("get_items").perms
      local ctx = { entity = W.h, helper_id = "h1" }
      own_chest({ x = 5.5, y = 0.5 }, { ["iron-plate"] = 10 })
      S.eq(perms({ items = { ["iron-plate"] = 10 }, radius = 64 }, ctx), {}, "свой склад — ключей нет")
      owner_chest({ x = 6.5, y = 0.5 }, { coal = 4 })
      S.eq(perms({ items = { ["iron-plate"] = 10 }, radius = 64 }, ctx), {}, "склад хозяина без этого предмета не в счёт")
      S.eq(perms({ items = { coal = 4 }, radius = 64 }, ctx), { "perm-take-chests" })
      S.eq(perms({ items = { coal = 4 }, radius = 3 }, ctx), {}, "вне радиуса")
      S.err(C.act("get_items", { items = { coal = 4 } }), "needs_owner_ok")
      ask_mode("deny")
      S.err(C.act("get_items", { items = { coal = 4 } }), "owner_forbids")
  end },

  { "insert: без автоснабжения разрешения не нужны; с автоснабжением — как у снабжения (склады хозяина)", function()
      local W = C.setup{ items = { coal = 3 } }
      ask_mode("deny")
      local target = own_chest({ x = 4.5, y = 0.5 }, {})
      local d, kind = C.wait(S.okr(C.act("insert", { target = { unit_number = target.unit_number }, items = { coal = 3 } })).job)
      S.eq(kind, "job_done", S.dump(d))
      -- автоснабжение может задеть склад хозяина: при запрете — отказ, при «спросить» — нужно «да»
      S.err(C.act("insert", { target = { unit_number = target.unit_number }, items = { coal = 3 }, auto_supply = true }),
        "owner_forbids")
      ask_mode("ask")
      S.err(C.act("insert", { target = { unit_number = target.unit_number }, items = { coal = 3 }, auto_supply = true }),
        "needs_owner_ok")
      S.owner_ok = { "take-chests" }
      S.okr(C.act("insert", { target = { unit_number = target.unit_number }, items = { coal = 3 }, auto_supply = true }))
      S.ok(W.main ~= nil)
  end },
})
