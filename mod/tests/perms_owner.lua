-- Чьё это и где: «своя» постройка — только по записи мода (storage.own_built), поворот построек
-- хозяина, partial у чертежа, общий предел «уходить далеко», резерв области по поверхности,
-- запрет рефлексов на ходу, выбор патронов и топлива, снабжение по разрешениям задачи.
local S = require("stubs")
local C = require("stubs_c")

local function set_perm(key, value) settings.global["partner-perm-" .. key] = { value = value } end
local function P() return require("scripts.core.perms") end
local function act(d, args) return C.act(d, args) end
local function set(list) return S.okr(S.req("reflexes", { set = list }, "h1")).set end

local function rotatable(pos)
  local e = C.chest(pos, {})
  rawset(e, "supports_direction", true)
  rawset(e, "rotatable", true)
  rawset(e, "direction", 4)
  return e
end

local AMMO, STRONG = "firearm-magazine", "piercing-rounds-magazine"

local function ammo_type(amount)
  return function()
    return { action = { type = "direct", action_delivery = { type = "instant",
      target_effects = { { type = "damage", damage = { amount = amount, type = "physical" } } } } } }
  end
end

local function ammo_world(items)
  local W = C.setup()
  prototypes.item[AMMO] = { name = AMMO, type = "ammo", stack_size = 200, get_ammo_type = ammo_type(5) }
  prototypes.item[STRONG] = { name = STRONG, type = "ammo", stack_size = 200, get_ammo_type = ammo_type(8) }
  prototypes.entity["gun-turret"] = { name = "gun-turret", type = "ammo-turret" }
  for name, n in pairs(items or {}) do W.main.insert{ name = name, count = n } end
  return W
end

local function turret(pos)
  local t = S.nauvis.create_entity{ name = "gun-turret", position = pos, force = "player" }
  local ti = C.inventory{ size = 10, items = {} }
  rawset(t, "get_inventory", function() return ti end)
  rawset(t, "can_insert", function(st) return st.name == AMMO or st.name == STRONG end)
  rawset(t, "insert", function(st) return ti.insert(st) end)
  return t, ti
end

S.suite("perms_owner", {
  { "owner_built: без записи мода — хозяйская (даже без last_user); mark_own — своя; forget_own — снова хозяйская", function()
      C.setup()
      local e = C.chest({ x = 3.5, y = 0.5 }, {})
      S.eq(P().owner_built(e), true, "без записи — хозяйская")
      P().mark_own(e, "h1")
      S.eq({ P().owner_built(e), P().own_by(e), P().own_unit(e.unit_number) }, { false, "h1", "h1" })
      rawset(e, "last_user", { name = "Tartaluga" })
      S.eq(P().owner_built(e), false, "решает запись мода, а не последний строитель")
      P().forget_own(e.unit_number)
      S.eq(P().owner_built(e), true)
      local tree = S.nauvis.create_entity{ name = "tree-01", position = { x = 6, y = 3 }, force = "neutral" }
      S.eq(P().owner_built(tree), false, "дерево — не постройка хозяина")
      S.eq(P().owner_built(nil), false)
  end },

  { "deconstruct и set_recipe: постройка без записи мода — с разрешением хозяина; с записью — своя", function()
      C.setup()
      S.owner_ok = nil
      local theirs = C.chest({ x = 3.5, y = 0.5 }, {})
      local r = act("deconstruct", { target = { unit_number = theirs.unit_number } })
      S.err(r, "needs_owner_ok")
      S.eq(r.error.data, { perm = "deconstruct-owner" })
      local mine_ = C.chest({ x = 5.5, y = 0.5 }, {})
      P().mark_own(mine_, "h1")
      S.okr(act("deconstruct", { target = { unit_number = mine_.unit_number } }))
  end },

  { "rotate: постройка хозяина — rotate-owner (спросить / нельзя); своя — без разрешения", function()
      C.setup()
      S.owner_ok = nil
      local theirs = rotatable({ x = 6.5, y = 0.5 })
      local r = act("rotate", { target = { unit_number = theirs.unit_number }, direction = 0 })
      S.err(r, "needs_owner_ok")
      S.eq(r.error.data, { perm = "rotate-owner" })
      S.ok(r.error.text:find("Поворачивать постройки хозяина", 1, true), r.error.text)
      S.owner_ok = { "rotate_owner" }
      local d, kind = C.wait(S.okr(act("rotate", { target = { unit_number = theirs.unit_number }, direction = 0 })).job)
      S.eq(kind, "job_done", S.dump(d))
      S.eq(theirs.direction, 0)
      set_perm("rotate-owner", "deny")
      S.err(act("rotate", { target = { unit_number = theirs.unit_number }, direction = 4 }), "owner_forbids")
      S.owner_ok = nil
      local own = rotatable({ x = 8.5, y = 0.5 })
      P().mark_own(own, "h1")
      S.okr(act("rotate", { target = { unit_number = own.unit_number }, direction = 0 }))
  end },

  { "rotate: постройка стала хозяйской, пока задача ждала, — start отказывает", function()
      C.setup()
      S.owner_ok = nil
      local e = rotatable({ x = 6.5, y = 0.5 })
      P().mark_own(e, "h1")
      S.okr(act("wait", { seconds = 1 }))
      local job = S.okr(act("rotate", { target = { unit_number = e.unit_number }, direction = 0 })).job
      P().forget_own(e.unit_number)
      local d, kind = C.wait(job)
      S.eq({ kind, d.code, d.detail.perm }, { "job_failed", "needs_owner_ok", "rotate-owner" }, S.dump(d))
      S.eq(e.direction, 4, "не повёрнута")
  end },

  { "settings: новый ключ rotate_owner (спросить по умолчанию) и имя помощника", function()
      C.setup()
      local d = S.okr(S.req("settings", {}))
      S.eq(d.perms.rotate_owner, "ask")
      S.eq(type(d.helper_name), "string")
  end },

  { "build_blueprint partial — только с разрешением на сверхсильную стройку", function()
      C.setup()
      S.owner_ok = nil
      local r = act("build_blueprint", { blob = "abc", anchor = { x = 5, y = 5 }, partial = true })
      S.err(r, "needs_owner_ok")
      S.eq(r.error.data, { perm = "superforced" })
      S.owner_ok = { "superforced" }
      S.okr(act("build_blueprint", { blob = "abc", anchor = { x = 5, y = 5 }, partial = true }))
  end },

  { "уходить далеко: collect{center}, mine{near}, deconstruct{area}, build_layout{anchor} дальше предела — walk-far", function()
      C.setup()
      set_perm("walk-far", "ask")
      S.owner_ok = nil
      local far = { x = 900, y = 0 }
      local cases = {
        { "collect", { items = { coal = 1 }, center = far } },
        { "mine", { resource = "iron-ore", count = 1, near = far } },
        { "deconstruct", { area = { left_top = { x = 895, y = -5 }, right_bottom = { x = 905, y = 5 } } } },
        { "build_layout", { anchor = far, entities = { { name = "iron-chest", dx = 0, dy = 0 } } } },
      }
      for _, c in ipairs(cases) do
        local r = act(c[1], c[2])
        S.err(r, "needs_owner_ok", c[1])
        S.eq(r.error.data, { perm = "walk-far" }, c[1])
      end
      S.okr(act("mine", { resource = "iron-ore", count = 1, near = { x = 10, y = 0 } }))
      S.owner_ok = { "walk_far" }
      S.okr(act("mine", { resource = "iron-ore", count = 1, near = far }))
      -- свой вызов мода (без гейта) предел не проверяет
      S.eq(P().far_keys({ to = far }, { entity = storage.helpers.h1.entity }), {})
  end },

  { "резерв области: на другой поверхности не мешает; на той же и в старой записи без поверхности — reserved", function()
      C.setup()
      local reserve = require("scripts.core.reserve")
      local area = { left_top = { x = 0, y = 0 }, right_bottom = { x = 10, y = 10 } }
      reserve.hold_area("h2", area, 2)
      S.eq(reserve.area_holder("h1", area, 1), nil, "другая планета")
      S.eq(reserve.area_holder("h1", area, 2), "h2")
      reserve.hold_area("h1", area, 1)
      S.eq(storage.reservations.areas.h1.surface, 1)
      reserve.release_area("h1")
      storage.reservations.areas.h2 = { left_top = { x = 0, y = 0 }, right_bottom = { x = 10, y = 10 } }
      S.eq(reserve.area_holder("h1", area, 1), "h2", "без поверхности — на любой")
  end },

  { "карманы под охрану: отложенное не тратится, кроме задачи охраны; снятие и забывание", function()
      C.setup()
      local reserve = require("scripts.core.reserve")
      reserve.keep_items("h1", "evacuate", { ["iron-chest"] = 3, { name = "pipe", count = 2, quality = "rare" } })
      S.eq({ reserve.kept("h1", "iron-chest"), reserve.kept("h1", "pipe@rare") }, { 3, 2 })
      S.eq(reserve.spendable("h1", "iron-chest", 5, {}), 2)
      S.eq(reserve.spendable("h1", "iron-chest", 5, { req = "reflex:evacuate" }), 5)
      reserve.release_all("h1")
      S.eq(reserve.kept("h1", "iron-chest"), 3, "release_all отложенное не трогает")
      reserve.unkeep_items("h1", "evacuate", { ["iron-chest"] = 1 })
      S.eq(reserve.kept("h1", "iron-chest"), 2)
      reserve.forget_kept("h1")
      S.eq(reserve.kept("h1", "pipe@rare"), 0)
  end },

  { "рефлекс ammo: «нельзя» на ходу — не заправляет, одно громкое reflex_blocked; снова «сам» — работает", function()
      local W = ammo_world({ [AMMO] = 100 })
      local p = S.norm_pos(W.h.position)
      local _, ti = turret({ x = p.x + 4, y = p.y })
      set{ { type = "ammo", radius = 20, min = 10, fill = 30 } }
      set_perm("turrets", "deny")
      C.run(200)
      S.eq(ti.get_item_count(), 0, "запрещено — не кладёт")
      local ev = C.events("reflex_blocked")
      S.eq(#ev, 1, "одно событие за запрет")
      S.eq({ ev[1].data.type, ev[1].data.perm, ev[1].loud }, { "ammo", "turrets", true })
      S.ok(ev[1].data.text:find("запрещено в настройках мода", 1, true), ev[1].data.text)
      S.eq(#set{ { type = "ammo", radius = 20, min = 10, fill = 30 } }, 1, "набор не меняется")
      set_perm("turrets", "auto")
      C.run(100)
      S.ok(ti.get_item_count() > 0, "запрет сняли — заправляет")
      set_perm("turrets", "deny")
      C.run(100)
      S.eq(#C.events("reflex_blocked"), 2, "новый запрет — новое событие")
  end },

  { "рефлекс ammo: сильные патроны первыми; тело оставляет себе патроны, подходящие своему стволу", function()
      local W = ammo_world({ [AMMO] = 30, [STRONG] = 30 })
      local p = S.norm_pos(W.h.position)
      local _, ti = turret({ x = p.x + 4, y = p.y })
      set{ { type = "ammo", radius = 20, min = 50, fill = 50 } }
      C.run(20)
      local f = C.events("reflex_fired")
      S.ok(f[1] ~= nil, "заправил")
      S.eq(f[1].data.detail.turrets[1].item, STRONG, "сильные первыми")
      -- ствола нет — себе не оставляет
      S.eq(W.main.get_item_count(STRONG), 0)
      S.eq(ti.get_item_count(STRONG), 30)

      local W2 = ammo_world({ [STRONG] = 30 })
      prototypes.item["submachine-gun"] = { name = "submachine-gun", type = "gun", stack_size = 5 }
      W2.h.get_inventory(defines.inventory.character_guns).insert{ name = "submachine-gun", count = 1 }
      local p2 = S.norm_pos(W2.h.position)
      local _, ti2 = turret({ x = p2.x + 4, y = p2.y })
      set{ { type = "ammo", radius = 20, min = 50, fill = 50 } }
      C.run(200)
      S.eq(W2.main.get_item_count(STRONG), require("scripts.reflexes.ammo").KEEP_SELF, "запас себе")
      S.eq(ti2.get_item_count(STRONG), 30 - require("scripts.reflexes.ammo").KEEP_SELF)
  end },

  { "get_items: «Рубить = нельзя» действует и на добычу руками внутри снабжения — дерево цело, отказ owner_forbids", function()
      C.setup()
      S.owner_ok = nil
      local tree = S.nauvis.create_entity{ name = "tree-01", position = { x = 8, y = 3 }, force = "neutral" }
      set_perm("chop", "deny")
      local d, kind = C.wait(S.okr(act("get_items", { items = { wood = 4 } })).job)
      S.eq({ kind, d.code }, { "job_failed", "owner_forbids" }, S.dump(d))
      S.ok(tree.valid, "дерево цело")
      set_perm("chop", "ask")
      local d2, kind2 = C.wait(S.okr(act("get_items", { items = { wood = 4 } })).job)
      S.eq({ kind2, d2.code }, { "job_failed", "needs_owner_ok" }, S.dump(d2))
      S.ok(tree.valid)
      S.owner_ok = { "chop" }
      local d3, kind3 = C.wait(S.okr(act("get_items", { items = { wood = 4 } })).job)
      S.eq(kind3, "job_done", S.dump(d3))
  end },

  { "рефлекс shoot: «нельзя» на ходу — стрельба прекращается сразу, одно reflex_blocked", function()
      local W = C.setup()
      defines.shooting = defines.shooting or { not_shooting = 0, shooting_enemies = 1, shooting_selected = 2 }
      prototypes.item["submachine-gun"] = { name = "submachine-gun", type = "gun", stack_size = 5,
        attack_parameters = { range = 18 } }
      prototypes.item[AMMO] = { name = AMMO, type = "ammo", stack_size = 200, get_ammo_type = ammo_type(5) }
      prototypes.entity["small-biter"] = { name = "small-biter", type = "unit" }
      W.h.get_inventory(defines.inventory.character_guns)[1].set("submachine-gun", 1)
      W.h.get_inventory(defines.inventory.character_ammo)[1].set(AMMO, 10)
      set{ { type = "shoot" } }
      local p = S.norm_pos(W.h.position)
      S.nauvis.create_entity{ name = "small-biter", position = { x = p.x + 10, y = p.y }, force = "enemy" }
      C.run(20)
      S.eq(W.h.shooting_state.state, defines.shooting.shooting_enemies, "стреляет")
      set_perm("shoot", "deny")
      C.run(20)
      S.eq(W.h.shooting_state.state, defines.shooting.not_shooting, "запретили — не стреляет")
      local ev = C.events("reflex_blocked")
      S.eq(#ev, 1)
      S.eq({ ev[1].data.type, ev[1].data.perm }, { "shoot", "shoot" })
      C.run(40)
      S.eq(W.h.shooting_state.state, defines.shooting.not_shooting, "враг рядом, а запрет держится")
      S.eq(#C.events("reflex_blocked"), 1, "событие одно")
  end },

  { "снабжение с from_lines: «Брать из сундуков = нельзя» не закрывает разрешённые выходы линий", function()
      local W = C.setup()
      local ENGINE = "electric-engine-unit"
      prototypes.item[ENGINE] = { name = ENGINE, type = "item", stack_size = 50 }
      prototypes.entity["assembling-machine-2"] = { name = "assembling-machine-2", type = "assembling-machine" }
      local asm = S.nauvis.create_entity{ name = "assembling-machine-2", position = { x = 10.5, y = 4.5 }, force = "player" }
      local ainp, aout = C.inventory{ size = 4, items = {} }, C.inventory{ size = 1, items = {} }
      asm.inventories = {
        [defines.inventory.assembling_machine_input] = ainp,
        [defines.inventory.assembling_machine_output] = aout,
      }
      rawset(asm, "get_output_inventory", function() return aout end)
      local line = C.chest({ x = 10.5, y = 8.5 }, { [ENGINE] = 50 }, { size = 48 })
      S.nauvis.create_entity{ name = "inserter", type = "inserter", position = { x = 10.5, y = 6.5 }, force = "player",
        fields = { type = "inserter", pickup_target = asm, drop_target = line } }
      set_perm("take-chests", "deny")
      S.owner_ok = { "take_lines" }
      S.okr(act("wait", { seconds = 1 }))
      local job = S.okr(act("get_items", { items = { [ENGINE] = 40 }, from_lines = true })).job
      -- сундук хозяина появился, пока задача ждала: его брать нельзя, выход линии — можно
      local chest = C.chest({ x = 3.5, y = 0.5 }, { [ENGINE] = 50 }, { size = 48 })
      local d, kind = C.wait(job)
      S.eq(kind, "job_done", S.dump(d))
      S.eq(C.counts(chest.get_inventory(defines.inventory.chest)), { [ENGINE] = 50 }, "сундук хозяина цел")
      S.eq(C.counts(line.get_inventory(defines.inventory.chest)), { [ENGINE] = 10 })
      S.eq(C.counts(W.main)[ENGINE], 40)
  end },

  { "снабжение: supply_keys — сундуки, с from_lines — и выходы линий", function()
      C.setup()
      local G = require("scripts.lib.getitems")
      S.eq(G.supply_keys({}), { "perm-take-chests" })
      S.eq(G.supply_keys({ from_lines = true }), { "perm-take-chests", "perm-take-lines" })
  end },
})
