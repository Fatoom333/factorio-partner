-- Рефлекс evacuate: предел построек и кнопка хозяина, чья постройка после возврата, свежий снимок,
-- смерть посреди эвакуации, враг у постройки и раны, зеркало и настройки турелей и хранилищ,
-- железная дорога и жидкость, модули после «стоп», резерв карманов, слепота, сводка для state.
local S = require("stubs")
local C = require("stubs_c")
local F = require("stubs_f")
local P = require("stubs_panel")
local H = require("stubs_h")

local AREA = { left_top = { x = 10, y = -6 }, right_bottom = { x = 22, y = 6 } }

local perms, reserve, E

--- Сущность «как в игре»: фильтры манипулятора, вставка модулей в бур, приоритеты турели.
local function dress(e)
  if e.type == "inserter" then
    rawset(e, "filter_slot_count", 5)
    rawset(e, "_filters", {})
    rawset(e, "get_filter", function(i) return e._filters[i] end)
    rawset(e, "set_filter", function(i, f)
      if type(f) ~= "table" then error("bad filter") end
      e._filters[i] = f
    end)
  elseif e.type == "mining-drill" then
    rawset(e, "_got", {})
    rawset(e, "insert", function(st)
      e._got[#e._got + 1] = { name = st.name, count = st.count, quality = st.quality }
      return st.count
    end)
  elseif e.type == "ammo-turret" then
    rawset(e, "_prio", {})
    rawset(e, "get_priority_target", function(i)
      if i > 3 then error("index out of range") end
      local n = e._prio[i]
      return n and prototypes.entity[n] or nil
    end)
    rawset(e, "set_priority_target", function(i, name) e._prio[i] = name end)
  end
  return e
end

local function proto(name, etype)
  local Ep, I = prototypes.entity, prototypes.item
  Ep[name] = { name = name, type = etype, items_to_place_this = { { name = name, count = 1 } },
    collision_box = { left_top = { x = -0.4, y = -0.4 }, right_bottom = { x = 0.4, y = 0.4 } },
    tile_width = 1, tile_height = 1,
    collision_mask = { layers = { object = true, water_tile = true, is_object = true } },
    mineable_properties = { minable = true, mining_time = 0.2,
      products = { { type = "item", name = name, amount = 1 } } } }
  I[name] = { name = name, type = "item", stack_size = 50, place_result = Ep[name] }
end

local function world(opts)
  local W = F.setup(opts)
  local create = S.nauvis.create_entity
  rawset(S.nauvis, "create_entity", function(params) return dress(create(params)) end)
  S.add_prototype("entity", { name = "small-worm-turret", type = "turret", max_health = 200 })
  S.add_prototype("item", { name = "speed-module", type = "module", stack_size = 50 })
  rawset(game.forces.player, "is_enemy", function(other)
    local n = type(other) == "string" and other or other.name
    return n == "enemy"
  end)
  perms = require("scripts.core.perms")
  reserve = require("scripts.core.reserve")
  E = require("scripts.reflexes.evacuate")
  return W
end

--- Постройка помощника (своя).
local function build(name, pos, dir)
  local e = S.nauvis.create_entity{ name = name, position = pos, force = "player", direction = dir }
  if perms.mark_own ~= nil then perms.mark_own(e, "h1") end
  return e
end

--- Постройка хозяина.
local function owners(e)
  rawset(e, "last_user", game.get_player(1))
  if perms.forget_own ~= nil then perms.forget_own(e.unit_number) end
  return e
end

local function base()
  local b = {
    belt1 = build("transport-belt", { x = 14.5, y = -4.5 }, 4),
    belt2 = build("transport-belt", { x = 15.5, y = -4.5 }, 4),
    chest = build("iron-chest", { x = 19.5, y = 3.5 }),
    drill = build("electric-mining-drill", { x = 12.5, y = 0.5 }, 8),
    asm = build("assembling-machine-1", { x = 16.5, y = 0.5 }),
  }
  rawset(b.asm, "get_recipe", function() return game.forces.player.recipes["iron-gear-wheel"] end)
  return b
end

local function set(list)
  return S.req("reflexes", { set = list }, "h1")
end

local function evac(extra)
  local r = { type = "evacuate", area = AREA, return_after_s = 30 }
  for k, v in pairs(extra or {}) do r[k] = v end
  return S.okr(set{ r }).set[1]
end

local function events(kind)
  local out, since = {}, 0
  for _ = 1, 20 do
    local r = S.okr(S.req("events", { since = since, limit = 200 }))
    for _, e in ipairs(r.events) do
      if kind == nil or e.kind == kind then out[#out + 1] = e end
    end
    if #r.events < 200 then break end
    since = r.seq
  end
  return out
end

local function wait_for(kind, n, max)
  n = n or 1
  for _ = 1, max or 6000 do
    F.run(1)
    local list = events(kind)
    if list[n] ~= nil then return list[n] end
  end
  error("нет события " .. kind, 2)
end

local function enemy(pos, name)
  return S.nauvis.create_entity{ name = name or "small-biter", position = pos, force = "enemy" }
end

local function at(name, pos)
  return S.nauvis.find_entity(name, pos)
end

local function entry(name)
  for _, en in ipairs(storage.evacuate.h1.list) do
    if en.name == name then return en end
  end
  return nil
end

S.suite("reflex_evacuate_guard", {
  { "предел: ленты и столбы не считаются в 200 ценных; ценных больше — limit с числами", function()
      world()
      for i = 0, 249 do build("transport-belt", { x = -40.5 + (i % 80), y = -20.5 + math.floor(i / 80) }, 4) end
      build("assembling-machine-1", { x = 0.5, y = 0.5 })
      local r = S.okr(set{ { type = "evacuate", center = { x = 0, y = 0 }, radius = 50 } })
      S.eq(r.set[1].radius, 50)
      S.eq(#storage.evacuate.h1.list, 251)
      S.eq(storage.evacuate.h1.list[1].name, "assembling-machine-1", "ценное первым")
      S.okr(set{})
      for i = 0, 200 do build("assembling-machine-1", { x = -30.5 + (i % 60), y = 5.5 + math.floor(i / 60) }) end
      local e = S.err(set{ { type = "evacuate", center = { x = 0, y = 0 }, radius = 50 } }, "limit")
      S.eq(e.data.valuable, 202)
      S.eq(e.data.max_valuable, 200)
  end },

  { "кнопка хозяина на большой базе: радиус меньше, пока не влезет, и хозяину сказано какой", function()
      local W = world()
      for i = 0, 149 do build("assembling-machine-1", { x = -15.5 + (i % 30), y = -2.5 + math.floor(i / 30) }) end
      for i = 0, 59 do build("assembling-machine-1", { x = 46.5, y = -29.5 + i }) end
      local ok, code, text, data = E.owner_guard("h1", W.h, { x = 0, y = 0 }, 50)
      S.eq(ok, true, tostring(code) .. " " .. tostring(text))
      S.eq(data.radius, 42)
      S.eq(data.asked, 50)
      S.eq(data.shrunk, true)
      S.ok(game.printed[#game.printed]:find("радиусом 42", 1, true), game.printed[#game.printed])
      S.eq(storage.reflexes.h1[1].radius, 42)
      S.eq(#storage.evacuate.h1.list, 150)
  end },

  { "постройка хозяина возвращается его (last_user, не «своя»), своя помощника — своей", function()
      local W = world()
      local b = base()
      owners(b.drill)
      evac()
      S.eq(entry("electric-mining-drill").origin, "owner")
      S.eq(entry("electric-mining-drill").last_user, 1)
      S.eq(entry("iron-chest").origin, "own")
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 4000)
      biter.destroy()
      wait_for("evacuate_restored", 1, 6000)
      local drill = at("electric-mining-drill", { x = 12.5, y = 0.5 })
      S.ok(drill ~= nil and drill ~= b.drill)
      S.ok(drill.last_user == W.player, "строитель — хозяин")
      S.eq(perms.owner_built(drill), true, "разрешения хозяина на ней снова действуют")
      local chest = at("iron-chest", { x = 19.5, y = 3.5 })
      S.eq(perms.owner_built(chest), false, "своя помощника")
  end },

  { "запрос агента не выдаёт свою стройку за хозяйскую: owner_built и last_user у place — bad_args", function()
      world{ items = { ["iron-chest"] = 2 } }
      S.err(C.act("place", { item = "iron-chest", pos = { x = 3.5, y = 3.5 }, owner_built = true }), "bad_args")
      S.err(C.act("place", { item = "iron-chest", pos = { x = 3.5, y = 3.5 }, last_user = 1 }), "bad_args")
      local job = S.okr(C.act("place", { item = "iron-chest", pos = { x = 3.5, y = 3.5 } })).job
      F.run(300)
      local r = C.result(job)
      S.ok(r ~= nil and r.detail ~= nil, S.dump(r))
      S.eq(perms.owner_built(at("iron-chest", { x = 3.5, y = 3.5 })), false, "поставленное помощником — его")
  end },

  { "снимок свежий: постройка после включения разбирается, настройки — какие были перед разбором", function()
      world()
      proto("fast-inserter", "inserter")
      base()
      local ins = build("fast-inserter", { x = 18.5, y = -2.5 }, 0)
      ins._filters[1] = { name = "iron-plate" }
      evac()
      local n0 = #storage.evacuate.h1.list
      local late = build("iron-chest", { x = 11.5, y = 4.5 }) -- поставлен после включения
      ins._filters[1] = { name = "copper-plate" }             -- хозяин сменил фильтр
      local biter = enemy({ x = 60, y = 0 })
      local ev = wait_for("evacuated", 1, 6000)
      S.eq(ev.data.taken["iron-chest"], 2, S.dump(ev.data))
      S.eq(#storage.evacuate.h1.list, n0 + 1)
      S.eq(late.valid, false)
      biter.destroy()
      wait_for("evacuate_restored", 1, 8000)
      local back = at("fast-inserter", { x = 18.5, y = -2.5 })
      S.eq(back._filters[1], { name = "copper-plate" }, "фильтр — последний, не на момент включения")
      S.ok(at("iron-chest", { x = 11.5, y = 4.5 }) ~= nil)
  end },

  { "новая постройка хозяина после включения без его разрешения на разбор — не трогается", function()
      world()
      base()
      evac() -- в области только постройки помощника: разрешение было только на них
      local late = owners(build("iron-chest", { x = 11.5, y = 4.5 }))
      local biter = enemy({ x = 60, y = 0 })
      local ev = wait_for("evacuated", 1, 6000)
      S.eq(ev.data.taken["iron-chest"], 1, S.dump(ev.data))
      S.ok(late.valid, "хозяйскую без вопроса не разобрал")
      biter.destroy()
  end },

  { "смерть посреди эвакуации: взятое — в трупе, возврат ждёт; труп подобран — возврат", function()
      local W = world()
      base()
      evac()
      local death = require("scripts.reflexes.death")
      S.ok(type(death.hooks) == "table" and death.hooks.died.evacuate ~= nil, "хук смерти записан")
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuate_started")
      for _ = 1, 4000 do
        F.run(1)
        local t = 0
        for _, en in ipairs(storage.evacuate.h1.list) do if en.state == "taken" then t = t + 1 end end
        if t >= 2 then break end
      end
      death.hooks.died.evacuate("h1", { tick = game.tick, pos = { x = 0, y = 0 }, surface = 1 })
      S.okr(S.req("cancel", { all = true }, "h1")) -- тело погибло: его задачи пропали
      local ev = wait_for("evacuated", 1, 5)
      S.eq(ev.data.reason, "dead")
      S.ok(ev.data.in_corpse ~= nil, S.dump(ev.data))
      local st = storage.evacuate.h1
      S.eq(st.phase, "away")
      local carried = {}
      for _, en in ipairs(st.list) do
        if en.state == "in_corpse" then carried[#carried + 1] = en end
      end
      S.ok(#carried >= 2)
      -- вещи в трупе: из карманов их нет
      for _, en in ipairs(carried) do W.main.remove{ name = en.item, count = 1 } end
      biter.destroy()
      local w = wait_for("evacuate_waiting", 1, 6000)
      S.eq(w.data.reason, "dead")
      S.eq(E.summary("h1").waiting, "dead")
      S.eq(E.summary("h1").in_corpse, #carried)
      S.eq(events("evacuate_restored")[1], nil, "без трупа не ставит")
      -- подобрал труп целиком
      for _, en in ipairs(carried) do W.main.insert{ name = en.item, count = 1 } end
      death.hooks.corpse_taken.evacuate("h1", { complete = true })
      local r = wait_for("evacuate_restored", 1, 6000)
      for _, en in ipairs(carried) do S.ok((r.data.placed[en.name] or 0) >= 1, en.name) end
      S.eq(r.data.in_corpse, nil)
  end },

  { "труп подобран не весь: в карманах только часть — остальное ждёт в трупе, итог это говорит", function()
      local W = world()
      base()
      evac()
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      E.on_died("h1")
      W.main.clear()
      W.main.insert{ name = "electric-mining-drill", count = 1 }
      E.on_corpse_taken("h1", { complete = false })
      local st = storage.evacuate.h1
      S.eq(entry("electric-mining-drill").state, "taken")
      S.eq(entry("assembling-machine-1").state, "in_corpse")
      biter.destroy()
      local r = wait_for("evacuate_restored", 1, 8000)
      S.eq(r.data.placed, { ["electric-mining-drill"] = 1 })
      S.eq(r.data.in_corpse["assembling-machine-1"], 1, S.dump(r.data))
      S.eq(st.phase, "watch")
  end },

  { "враг у постройки: её не трогает (left), остальное разбирает; ранен — отходит раньше flee", function()
      local W = world()
      base()
      evac()
      local biter = enemy({ x = 30, y = 12 }) -- у сундука, далеко от прочего
      local ev = wait_for("evacuated", 1, 8000)
      S.eq(ev.data.left, { ["iron-chest"] = 1 }, S.dump(ev.data))
      S.eq(ev.data.taken["electric-mining-drill"], 1)
      S.ok(at("iron-chest", { x = 19.5, y = 3.5 }) ~= nil)
      biter.destroy()
      wait_for("evacuate_restored", 1, 8000)
      -- второй набег: тело ранили посреди разбора
      local b2 = enemy({ x = 60, y = 0 })
      wait_for("evacuate_started", 2, 4000)
      W.h.health = 120
      local ev2 = wait_for("evacuated", 2, 2000)
      S.eq(ev2.data.reason, "hurt")
      S.ok(ev2.data.left ~= nil, S.dump(ev2.data))
      b2.destroy()
  end },

  { "червь бьёт издалека: постройка в его досягаемости не разбирается", function()
      world()
      base()
      evac()
      enemy({ x = 60, y = 0 })
      enemy({ x = 12.5, y = 30 }, "small-worm-turret") -- 29.5 до бура
      local ev = wait_for("evacuated", 1, 8000)
      S.eq(ev.data.left["electric-mining-drill"], 1, S.dump(ev.data))
  end },

  { "зеркало, фильтр хранилища и приоритеты турели возвращаются", function()
      world()
      proto("storage-chest", "logistic-container")
      proto("gun-turret", "ammo-turret")
      S.add_prototype("entity", { name = "medium-biter", type = "unit", max_health = 75 })
      local b = base()
      rawset(b.asm, "mirroring", true)
      local sc = build("storage-chest", { x = 20.5, y = -2.5 })
      rawset(sc, "storage_filter", { name = "iron-plate", quality = "normal" })
      local gt = build("gun-turret", { x = 11.5, y = -2.5 })
      gt._prio[1] = "medium-biter"
      rawset(gt, "ignore_unprioritised_targets", true)
      evac()
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      biter.destroy()
      local r = wait_for("evacuate_restored", 1, 8000)
      S.eq(r.data.reset, nil, S.dump(r.data))
      S.eq(at("assembling-machine-1", { x = 16.5, y = 0.5 }).mirroring, true)
      S.eq(at("storage-chest", { x = 20.5, y = -2.5 }).storage_filter, { name = "iron-plate", quality = "normal" })
      local g2 = at("gun-turret", { x = 11.5, y = -2.5 })
      S.eq(g2._prio[1], "medium-biter")
      S.eq(g2.ignore_unprioritised_targets, true)
  end },

  { "железная дорога и вагоны в снимок не идут; бак с жидкостью не разбирается (kept)", function()
      world()
      proto("straight-rail", "straight-rail")
      proto("cargo-wagon", "cargo-wagon")
      proto("storage-tank", "storage-tank")
      base()
      build("straight-rail", { x = 11, y = -3 })
      build("cargo-wagon", { x = 13, y = -3 })
      local tank = build("storage-tank", { x = 21.5, y = 5.5 })
      rawset(tank, "fluids_count", 1)
      rawset(tank, "get_fluid", function() return { name = "crude-oil", amount = 2000 } end)
      evac()
      S.eq(entry("straight-rail"), nil)
      S.eq(entry("cargo-wagon"), nil)
      S.ok(entry("storage-tank") ~= nil)
      enemy({ x = 60, y = 0 })
      local ev = wait_for("evacuated", 1, 6000)
      S.eq(ev.data.kept, { ["storage-tank"] = 1 })
      S.ok(tank.valid)
  end },

  { "«стоп» посреди возврата, когда машина встала без модулей: после слова хозяина модули кладутся", function()
      local W = world()
      local b = base()
      rawset(b.drill, "get_module_inventory", function() return C.inventory{ size = 3, items = { ["speed-module"] = 2 } } end)
      evac()
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      W.main.insert{ name = "speed-module", count = 2 }
      biter.destroy()
      local st
      for _ = 1, 8000 do
        F.run(1)
        st = storage.evacuate.h1
        if st.phase == "restore" and st.mods_due ~= nil and next(st.mods_due) ~= nil then break end
      end
      S.ok(st.mods_due ~= nil and next(st.mods_due) ~= nil, "бур встал, модули ещё не положены")
      storage.owner_hold = { h1 = { kind = "stop", tick = game.tick, seq = 1 } }
      S.okr(S.req("cancel", { all = true }, "h1"))
      F.run(60)
      S.eq(storage.evacuate.h1.phase, "away")
      S.ok(next(storage.evacuate.h1.mods_due) ~= nil, "список машин без модулей не обнулён")
      storage.owner_hold = {}
      local r = wait_for("evacuate_restored", 1, 8000)
      S.eq(r.data.reset, nil, S.dump(r.data))
      local drill = at("electric-mining-drill", { x = 12.5, y = 0.5 })
      local got = 0
      for _, x in ipairs(drill._got) do if x.name == "speed-module" then got = got + x.count end end
      S.eq(got, 2)
  end },

  { "разобранное держится в карманах под охрану и отпускается после возврата", function()
      world()
      base()
      evac()
      if reserve.kept == nil then return end
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      S.eq(reserve.kept("h1", "electric-mining-drill"), 1)
      S.eq(reserve.kept("h1", "transport-belt"), 2)
      biter.destroy()
      wait_for("evacuate_restored", 1, 8000)
      S.eq(reserve.kept("h1", "electric-mining-drill"), 0)
      S.eq(reserve.kept("h1", "transport-belt"), 0)
  end },

  { "слепота: часть области не видна — evacuate_blind при включении и сводка blind", function()
      world()
      base()
      F.vis.result = function(_, _, pos) return pos.y < 0 end
      evac()
      local ev = wait_for("evacuate_blind", 1, 30)
      S.eq(ev.loud, true)
      S.eq(ev.data.visible, 0.5)
      S.eq(ev.data.box, AREA)
      S.eq(ev.data.said, false)
      S.eq(E.summary("h1").blind, true)
      F.run(600)
      S.eq(#events("evacuate_blind"), 1, "пока слепа — не повторяет")
      F.vis.result = true
      F.run(120)
      S.eq(E.summary("h1").blind, nil)
      F.vis.result = function(_, _, pos) return pos.y < 0 end
      F.run(120)
      S.eq(#events("evacuate_blind"), 1, "снова слепа — не раньше чем через 5 минут")
  end },

  { "постройку убрал хозяин до набега — не «разрушено врагом», замена разбирается", function()
      world()
      local b = base()
      evac()
      b.chest.destroy()                                  -- хозяин убрал сундук
      build("wooden-chest", { x = 19.5, y = 3.5 })       -- и поставил другой на то же место
      local biter = enemy({ x = 60, y = 0 })
      local ev = wait_for("evacuated", 1, 6000)
      S.eq(ev.data.lost, {}, S.dump(ev.data))
      S.eq(ev.data.taken["wooden-chest"], 1, S.dump(ev.data))
      S.eq(entry("iron-chest").state, "removed")
      biter.destroy()
      local r = wait_for("evacuate_restored", 1, 8000)
      S.eq(r.data.placed["iron-chest"], nil, "убранное хозяином не ставится")
      S.ok(at("wooden-chest", { x = 19.5, y = 3.5 }) ~= nil)
  end },

  { "смерть: резерв карманов снят (вещи в трупе), подбор трупа — снова под охрану", function()
      world()
      base()
      evac()
      if reserve.kept == nil then return end
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      S.eq(reserve.kept("h1", "electric-mining-drill"), 1)
      E.on_died("h1")
      S.eq(reserve.kept("h1", "electric-mining-drill"), 0, "новое после возрождения стройка может тратить")
      E.on_corpse_taken("h1", { complete = true })
      S.eq(reserve.kept("h1", "electric-mining-drill"), 1)
      biter.destroy()
  end },

  { "стройку запретили посреди возврата: дальше не ставит, ждёт разрешения, потом ставит остальное", function()
      world()
      base()
      evac()
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      biter.destroy()
      local st
      for _ = 1, 8000 do
        F.run(1)
        st = storage.evacuate.h1
        if st.phase == "restore" and at("electric-mining-drill", { x = 12.5, y = 0.5 }) ~= nil then
          settings.global["partner-perm-build"] = { value = "deny" } -- первая постройка встала
          break
        end
      end
      F.run(30)
      local left = 0
      for _, en in ipairs(st.list) do if en.state == "taken" then left = left + 1 end end
      S.ok(left > 0, "часть построек ещё в карманах")
      S.eq(st.phase, "away")
      local w = wait_for("evacuate_waiting", 1, 600)
      S.eq(w.data.reason, "build_denied")
      S.eq(events("evacuate_restored")[1], nil)
      local placed_before = 0
      for _, en in ipairs(st.list) do if en.state == "present" then placed_before = placed_before + 1 end end
      F.run(600)
      local placed_now = 0
      for _, en in ipairs(st.list) do if en.state == "present" then placed_now = placed_now + 1 end end
      S.eq(placed_now, placed_before, "при запрете не ставит")
      settings.global["partner-perm-build"] = { value = "auto" }
      local r = wait_for("evacuate_restored", 1, 8000)
      S.eq(r.data.reason, nil)
      S.eq(r.data.left, nil, S.dump(r.data))
      S.eq(r.data.placed["electric-mining-drill"], 1)
  end },

  { "смерть сразу после разбора: снятая постройка учтена как лежащая в трупе", function()
      world()
      base()
      evac()
      enemy({ x = 60, y = 0 })
      wait_for("evacuate_started")
      local gone
      for _ = 1, 4000 do
        F.run(1)
        for _, en in ipairs(storage.evacuate.h1.list) do
          if en.state == "present" and at(en.name, en.pos) == nil then gone = en end
        end
        if gone ~= nil then break end
      end
      S.ok(gone ~= nil, "поймали тик между разбором и проверкой")
      E.on_died("h1")
      S.eq(gone.state, "in_corpse")
  end },

  { "сводка для state: нет охраны — nil; охрана хозяина — owner, фаза, область", function()
      local W = world()
      base()
      S.eq(E.summary("h1"), nil)
      local ok = E.owner_guard("h1", W.h, { x = 16, y = 0 }, 8)
      S.eq(ok, true)
      local s = E.summary("h1")
      S.eq(s.owner, true)
      S.eq(s.phase, "watch")
      S.eq(s.held, 0)
      S.eq(s.box, { left_top = { x = 8, y = -8 }, right_bottom = { x = 24, y = 8 } })
      S.eq(s.waiting, nil)
  end },
  { "дело, которое flee молча не вернул бы, эвакуация отдаёт агенту в dropped", function()
      world()
      base()
      evac()
      storage.reflex_state = storage.reflex_state or {}
      storage.reflex_state.h1 = storage.reflex_state.h1 or {}
      storage.reflex_state.h1.resume = { tasks = {}, dropped = { { ["do"] = "craft", why = "progress_unknown" } },
        until_tick = game.tick + 100000 }
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuate_started", 1, 2000)
      S.eq(storage.reflex_state.h1.resume, nil)
      wait_for("evacuated", 1, 6000)
      biter.destroy()
      local res = wait_for("reflex_resumed", 1, 8000)
      S.eq(res.data.type, "evacuate")
      S.eq(res.data.dropped, { { ["do"] = "craft", why = "progress_unknown" } }, S.dump(res.data))
  end },

  { "разобранное снова стоит к новому набегу: резерв снят и с модулей", function()
      local W = world()
      local b = base()
      rawset(b.drill, "get_module_inventory", function() return C.inventory{ size = 3, items = { ["speed-module"] = 2 } } end)
      evac()
      if reserve.kept == nil then return end
      local biter = enemy({ x = 60, y = 0 })
      wait_for("evacuated", 1, 6000)
      S.eq(reserve.kept("h1", "speed-module"), 2)
      for _ = 1, 4000 do
        F.run(1)
        if storage.evacuate.h1.phase == "away" then break end
      end
      S.nauvis.create_entity{ name = "electric-mining-drill", position = { x = 12.5, y = 0.5 }, force = "player", direction = 8 }
      local st = storage.evacuate.h1
      st.phase, st.todo, st.pending, st.inserts = "restore", {}, {}, {}
      wait_for("evacuate_started", 2, 2000)
      S.eq(reserve.kept("h1", "speed-module"), 0, "модули поставленной кем-то машины больше не держатся")
      S.eq(reserve.kept("h1", "electric-mining-drill"), 0)
      biter.destroy()
  end },
})
