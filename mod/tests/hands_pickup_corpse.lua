-- Подбор трупа: только свой, с качеством, труп «забран» лишь когда пуст; extract из чужого трупа отказ.
local S = require("stubs")
local C = require("stubs_c")

local function pickup(args) return S.okr(C.act("pickup", args)).job end
local function extract(args) return S.okr(C.act("extract", args)).job end
local function death() return require("scripts.reflexes.death") end

local function corpse(pos, items, tick)
  local e = S.nauvis.create_entity{ name = "character-corpse", position = pos, force = "player" }
  e.inventories = { [defines.inventory.character_corpse] = C.inventory{ size = 20, items = items } }
  e.character_corpse_tick_of_death = tick
  return e
end

--- Запись «последний труп» — как её оставляет рефлекс смерти.
local function record(pos, tick)
  storage.reflex_state = storage.reflex_state or {}
  storage.reflex_state.h1 = storage.reflex_state.h1 or {}
  storage.reflex_state.h1.corpse = { pos = pos, surface = S.nauvis.index, tick = tick }
end

local function cinv(c) return c.get_inventory(defines.inventory.character_corpse) end

local function setup(opts)
  local W = C.setup(opts)
  prototypes.quality.rare = { name = "rare", level = 1 }
  return W
end

S.suite("hands_pickup_corpse", {
  { "pickup{corpse}: предметы всех качеств переезжают с качеством, вещи с данными — стаком, труп забран", function()
      local W = setup{ size = 20 }
      local c = corpse({ x = 20.5, y = 0.5 }, {
        { name = "coal", count = 5 },
        { name = "iron-plate", count = 7, quality = "rare" },
        { name = "modular-armor", count = 1, quality = "rare", data = "grid-R" },
      }, 100)
      record({ x = 20.5, y = 0.5 }, 100)
      local d, kind = C.wait(pickup{ corpse = true })
      S.eq(kind, "job_done", S.dump(d))
      S.eq(d.detail.picked, { coal = 5, ["iron-plate@rare"] = 7, ["modular-armor@rare"] = 1 })
      S.ok(cinv(c).is_empty(), "труп пуст")
      S.eq(C.counts(W.main)["iron-plate@rare"], 7, "качество сохранилось")
      S.eq(C.data_destroyed, 0)
      S.eq(death().last_corpse("h1").taken, true)
  end },

  { "pickup{corpse}: не всё влезло — труп не забран, крючок получает complete=false; потом добрали — забран", function()
      local W = setup{ size = 2, items = { ["iron-plate"] = 1 } }
      local got = {}
      death().hooks.corpse_taken.t = function(id, info) got[#got + 1] = info end
      local c = corpse({ x = 5.5, y = 0.5 }, {
        { name = "coal", count = 50 }, { name = "stone", count = 50 }, { name = "iron-ore", count = 5, quality = "rare" },
      }, 100)
      record({ x = 5.5, y = 0.5 }, 100)
      local d, kind = C.wait(pickup{ corpse = true })
      S.eq({ kind, d.code }, { "job_failed", "no_space" })
      S.ok(next(d.detail.left) ~= nil, S.dump(d.detail))
      S.eq(death().last_corpse("h1").taken, nil, "труп остался в списке")
      S.eq(#got, 1)
      S.eq(got[1].complete, false)
      -- освободили карманы — повтор добирает остальное и закрывает труп
      W.main.clear()
      local d2, k2 = C.wait(pickup{ corpse = true })
      S.eq(k2, "job_done", S.dump(d2))
      S.ok(cinv(c).is_empty())
      S.eq(death().last_corpse("h1").taken, true)
      S.eq(got[#got].complete, true)
      death().hooks.corpse_taken.t = nil
  end },

  { "два своих трупа: забираются оба, последний первым; крючок знает, что остался ещё один", function()
      local W = setup()
      local got = {}
      death().hooks.corpse_taken.t = function(_, info) got[#got + 1] = info end
      local first = corpse({ x = 5.5, y = 0.5 }, { coal = 3 }, 100)
      local second = corpse({ x = 12.5, y = 0.5 }, { stone = 5 }, 200)
      record({ x = 12.5, y = 0.5 }, 200)
      local st = storage.reflex_state.h1
      st.corpses = { { pos = { x = 5.5, y = 0.5 }, surface = S.nauvis.index, tick = 100 }, st.corpse }
      local d, kind = C.wait(pickup{ corpse = true })
      S.eq(kind, "job_done", S.dump(d))
      S.ok(cinv(second).is_empty() and not cinv(first).is_empty())
      S.eq({ got[1].complete, got[1].more }, { true, true })
      local d2, k2 = C.wait(pickup{ corpse = true })
      S.eq(k2, "job_done", S.dump(d2))
      S.eq({ got[2].complete, got[2].more }, { true, false })
      S.eq(C.counts(W.main), { coal = 3, stone = 5 })
      death().hooks.corpse_taken.t = nil
  end },

  { "pickup{target}: чужой труп (хозяина, другой тик, другое место) — bad_args «это не мой труп», вещи на месте", function()
      local W = setup()
      local mine = corpse({ x = 30.5, y = 0.5 }, { coal = 3 }, 100)
      record({ x = 30.5, y = 0.5 }, 100)
      local owner = corpse({ x = 10.5, y = 0.5 }, { ["iron-plate"] = 40 }, 55)
      local d = C.wait(pickup{ target = { name = "character-corpse", pos = { x = 10.5, y = 0.5 } } })
      S.eq({ d.code, d.text }, { "bad_args", "это не мой труп" })
      S.eq(C.counts(cinv(owner)), { ["iron-plate"] = 40 })
      -- по номеру — то же
      rawset(owner, "unit_number", 777)
      local d2 = C.wait(pickup{ target = { unit_number = 777 } })
      S.eq({ d2.code, d2.text }, { "bad_args", "это не мой труп" })
      -- хозяйский труп рядом с моим: берётся мой
      local near_owner = corpse({ x = 31.5, y = 0.5 }, { stone = 9 }, 55)
      local d3, k3 = C.wait(pickup{ target = { name = "character-corpse", pos = { x = 31, y = 0.5 } } })
      S.eq(k3, "job_done", S.dump(d3))
      S.eq(d3.detail.picked, { coal = 3 })
      S.eq(C.counts(cinv(near_owner)), { stone = 9 })
      S.eq(C.counts(W.main), { coal = 3 })
      S.ok(mine.valid)
  end },

  { "pickup{target}: тот же тик смерти, но далеко от записи, — не мой", function()
      setup()
      record({ x = 60.5, y = 0.5 }, 100)
      local far = corpse({ x = 5.5, y = 0.5 }, { coal = 3 }, 100)
      local d = C.wait(pickup{ target = { name = "character-corpse", pos = { x = 5.5, y = 0.5 } } })
      S.eq(d.code, "bad_args")
      S.eq(C.counts(cinv(far)), { coal = 3 })
  end },

  { "pickup{target}: свой труп по цели берётся и сообщается рефлексу смерти", function()
      local W = setup()
      local got = {}
      death().hooks.corpse_taken.t = function(id, info) got[#got + 1] = info end
      corpse({ x = 8.5, y = 0.5 }, { coal = 4 }, 100)
      record({ x = 8.5, y = 0.5 }, 100)
      local d, kind = C.wait(pickup{ target = { name = "character-corpse", pos = { x = 8.5, y = 0.5 } } })
      S.eq(kind, "job_done", S.dump(d))
      S.eq(C.counts(W.main), { coal = 4 })
      S.eq(#got, 1)
      S.eq(got[1].complete, true)
      S.eq(death().last_corpse("h1").taken, true)
      death().hooks.corpse_taken.t = nil
  end },

  { "extract: чужой труп — bad_args, свой — можно, и об этом знает рефлекс смерти", function()
      local W = setup()
      local got = {}
      death().hooks.corpse_taken.t = function(id, info) got[#got + 1] = info end
      local owner = corpse({ x = 4.5, y = 0.5 }, { ["iron-plate"] = 40 }, 55)
      rawset(owner, "unit_number", 901)
      local mine = corpse({ x = 6.5, y = 0.5 }, { coal = 10, stone = 2 }, 100)
      rawset(mine, "unit_number", 902)
      record({ x = 6.5, y = 0.5 }, 100)
      local d = C.wait(extract{ target = { unit_number = 901 } })
      S.eq({ d.code, d.text }, { "bad_args", "это не мой труп" })
      S.eq(C.counts(cinv(owner)), { ["iron-plate"] = 40 })
      S.eq(#got, 0)
      local d2, k2 = C.wait(extract{ target = { unit_number = 902 }, items = { coal = 10 } })
      S.eq(k2, "job_done", S.dump(d2))
      S.eq(C.counts(W.main), { coal = 10 })
      S.eq(#got, 1)
      S.eq(got[1].complete, false, "камень остался")
      S.eq(death().last_corpse("h1").taken, nil)
      local d3, k3 = C.wait(extract{ target = { unit_number = 902 } })
      S.eq(k3, "job_done", S.dump(d3))
      S.eq(got[2].complete, true)
      S.eq(death().last_corpse("h1").taken, true)
      death().hooks.corpse_taken.t = nil
  end },
  { "extract: свой труп опустел и пропал — взятое засчитано, труп забран", function()
      setup()
      local got = {}
      death().hooks.corpse_taken.t = function(id, info) got[#got + 1] = info end
      local mine = corpse({ x = 6.5, y = 0.5 }, { coal = 10 }, 100)
      rawset(mine, "unit_number", 903)
      record({ x = 6.5, y = 0.5 }, 100)
      local src = cinv(mine)
      local orig = src.remove
      -- движок убирает опустевший труп персонажа сразу
      rawset(src, "remove", function(st)
        local n = orig(st)
        if src.is_empty() then rawset(mine, "valid", false) end
        return n
      end)
      local d, k = C.wait(extract{ target = { unit_number = 903 } })
      S.eq(k, "job_done", S.dump(d))
      S.eq(#got, 1)
      S.eq(got[1].complete, true)
      S.eq(death().last_corpse("h1").taken, true)
      death().hooks.corpse_taken.t = nil
  end },
})
