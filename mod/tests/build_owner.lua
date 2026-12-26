-- Стройка и чьё это: построенное по своему призраку — своё (запись мода), по призраку хозяина —
-- хозяйское; build_layout строит только свои призраки блока; отложенное под охрану стройка не
-- тратит; снабжение берёт со складов хозяина только с его разрешения.
local S = require("stubs")
local C = require("stubs_c")
local F = require("stubs_f")
local K = require("stubs_k")

-- у подмены vis из stubs_f нет «глаз» viewer, которые нужны складам (stock.scan): всё видно
local pre = package.preload["scripts.core.vis"]
package.preload["scripts.core.vis"] = function()
  local m = pre()
  m.viewer = function() return function() return true end end
  return m
end

local A = { x = 20, y = 0 }
local function P() return require("scripts.core.perms") end
local function set_perm(key, value) settings.global["partner-perm-" .. key] = { value = value } end

S.suite("build_owner", {
  { "build_ghosts: призрак без строителя-игрока — постройка своя; призрак хозяина — хозяйская", function()
      F.setup{ items = { ["iron-chest"] = 2 } }
      F.ghost("iron-chest", { x = 9.5, y = 0.5 })
      local theirs = F.ghost("iron-chest", { x = 11.5, y = 0.5 })
      rawset(theirs, "last_user", { name = "Tartaluga" })
      local d, kind = F.wait(F.job("build_ghosts", { radius = 30, mode = "hand" }))
      S.eq(kind, "job_done", S.dump(d))
      local own = F.built("iron-chest", { x = 9.5, y = 0.5 })[1]
      local owner = F.built("iron-chest", { x = 11.5, y = 0.5 })[1]
      S.ok(own ~= nil and owner ~= nil)
      S.eq({ P().owner_built(own), P().owner_built(owner) }, { false, true })
  end },

  { "откат постройки по призраку хозяина: возвращённый призрак остаётся хозяйским", function()
      F.setup{ items = { ["iron-chest"] = 1 } }
      local who = { name = "Tartaluga" }
      local theirs = F.ghost("iron-chest", { x = 9.5, y = 0.5 })
      rawset(theirs, "last_user", who)
      F.remove_fails = true
      F.wait(F.job("build_ghosts", { radius = 30, mode = "hand" }))
      S.ok(F.ghost_restored >= 1)
      local gs = F.ghosts()
      S.eq(#gs, 1)
      S.ok(gs[1].last_user == who, "последний строитель призрака сохранён")
      F.remove_fails = false
      local d, kind = F.wait(F.job("build_ghosts", { radius = 30, mode = "hand" }))
      S.eq(kind, "job_done", S.dump(d))
      S.eq(P().owner_built(F.built("iron-chest", { x = 9.5, y = 0.5 })[1]), true, "постройка хозяйская")
  end },

  { "build_layout: призрак хозяина в рамке блока не строится; постройки блока — свои", function()
      K.setup{ items = { ["iron-chest"] = 3 } }
      local theirs = F.ghost("iron-chest", { x = 21.5, y = 0.5 })
      rawset(theirs, "last_user", { name = "Tartaluga" })
      local d, kind = F.wait(K.job{ anchor = A, mode = "hand", entities = {
        { name = "iron-chest", dx = 0, dy = 0 }, { name = "iron-chest", dx = 2, dy = 0 },
      } })
      S.eq(kind, "job_done", S.dump(d))
      S.ok(theirs.valid, "призрак хозяина остался призраком")
      S.eq(#K.built("iron-chest"), 2, "построены только постройки блока")
      for _, e in ipairs(K.built("iron-chest")) do S.eq(P().owner_built(e), false, "своя постройка") end
      S.eq(C.counts(F.W.main), { ["iron-chest"] = 1 })
  end },

  { "build_layout: отложенное под охрану не тратится — нехватка; задача охраны тратит", function()
      K.setup{ items = { ["iron-chest"] = 1 } }
      require("scripts.core.reserve").keep_items("h1", "evacuate", { ["iron-chest"] = 1 })
      local d, kind = F.wait(K.job{ anchor = A, mode = "hand", entities = { { name = "iron-chest", dx = 0, dy = 0 } } })
      S.eq({ kind, d.code }, { "job_failed", "no_items" }, S.dump(d))
      S.eq(d.detail.missing, { ["iron-chest"] = 1 })
      S.eq(C.counts(F.W.main), { ["iron-chest"] = 1 })
  end },

  { "auto_supply: «Брать из сундуков = нельзя» — сундук хозяина цел, честный отказ; свой сундук помощника — берётся", function()
      local W = F.setup()
      prototypes.item["iron-plate"].fuel_value = 0
      set_perm("take-chests", "deny")
      S.owner_ok = nil
      local ch = C.chest({ x = 6.5, y = 0.5 }, { ["iron-chest"] = 1 })
      local d, kind = F.wait(F.job("place", { item = "iron-chest", pos = { x = 3.5, y = 0.5 }, auto_supply = true }))
      S.eq({ kind, d.code }, { "job_failed", "owner_forbids" }, S.dump(d))
      S.eq(C.counts(ch.get_inventory(defines.inventory.chest))["iron-chest"], 1, "из сундука хозяина ничего не взято")
      P().mark_own(ch, "h1")
      local d2, kind2 = F.wait(F.job("place", { item = "iron-chest", pos = { x = 3.5, y = 0.5 }, auto_supply = true }))
      S.eq(kind2, "job_done", S.dump(d2))
      S.eq(C.counts(ch.get_inventory(defines.inventory.chest))["iron-chest"], nil, "свой сундук помощника взят")
      S.ok(W.h.valid)
  end },

  { "get_items: отложенное под охрану не в счёт — добывают столько, сколько просили, сверх него", function()
      F.setup{ items = { ["iron-chest"] = 1 } }
      prototypes.item["iron-plate"].fuel_value = 0
      require("scripts.core.reserve").keep_items("h1", "evacuate", { ["iron-chest"] = 1 })
      local ch = C.chest({ x = 6.5, y = 0.5 }, { ["iron-chest"] = 3 })
      P().mark_own(ch, "h1")
      local d, kind = F.wait(F.job("get_items", { items = { ["iron-chest"] = 2 } }))
      S.eq(kind, "job_done", S.dump(d))
      S.eq(C.counts(F.W.main), { ["iron-chest"] = 3 }, "два на дело и один под охраной")
      S.eq(C.counts(ch.get_inventory(defines.inventory.chest))["iron-chest"], 1, "взяты два")
  end },

  { "place и insert не тратят отложенное под охрану", function()
      F.setup{ items = { ["iron-chest"] = 1 } }
      require("scripts.core.reserve").keep_items("h1", "evacuate", { ["iron-chest"] = 1 })
      local d, kind = F.wait(F.job("place", { item = "iron-chest", pos = { x = 3.5, y = 0.5 } }))
      S.eq({ kind, d.code }, { "job_failed", "no_items" }, S.dump(d))
      C.chest({ x = 6.5, y = 0.5 }, {})
      local d2, kind2 = F.wait(F.job("insert", { target = { name = "iron-chest", pos = { x = 6.5, y = 0.5 } },
        items = { ["iron-chest"] = 1 } }))
      S.eq({ kind2, d2.code }, { "job_failed", "no_items" }, S.dump(d2))
      S.eq(C.counts(F.W.main), { ["iron-chest"] = 1 })
  end },

  { "своя постройка исчезла не от рук помощника — запись «своя» уходит", function()
      F.setup{}
      local ch = C.chest({ x = 6.5, y = 0.5 }, {})
      P().mark_own(ch, "h1")
      local unit = ch.unit_number
      S.eq(P().own_unit(unit), "h1")
      ch.destroy()
      F.run(2)
      S.eq(P().own_unit(unit), nil)
  end },
})
