-- Рефлексы «смерть и возрождение». Всегда включены, в набор `reflexes` не входят.
-- Контракт: docs/PROTOCOL.md §6.9 (появление тела), §7 (смерть, registry.set_body),
-- docs/EVENTS.md (died, respawned).
--
-- Смерть: обработчик модуля идёт раньше ядра и видит state="alive"; для helper_remove ядро
-- заранее ставит state="removed" — такие смерти не считаются. Громкое died{pos, corpse} уходит из
-- on_post_entity_died (там уже известен труп); если оно не пришло — на следующей проверке, без corpse.
--
-- Возрождение: через 600 тиков после смерти, на той же поверхности, у
-- force.get_spawn_position(surface), новое тело `character` с пустым инвентарём (вещи остались
-- в трупе), сила та же. Тело отдаётся ядру через registry.set_body, громкое respawned{pos, corpse?, said}.
--
-- Слово хозяину: при смерти и возрождении тело само пишет в чат одну строку (место трупа меткой
-- [gps]); в событиях стоит said=true — голосу повторять не нужно.
-- Места нет — повтор каждые 5 с (до 12 раз), потом reflex_done{type:"respawn", outcome:"failed"}
-- и помощник остаётся мёртвым (helper_spawn — после перезарядки). Помощника удалили или
-- заспавнили заново, пока он был мёртв, — возрождение отменяется.
--
-- Последний труп: при смерти в состояние рефлексов пишется `corpse = {pos, surface, tick, taken?}`
-- (место трупа из on_post_entity_died, иначе — место смерти; tick — тик смерти, он же
-- character_corpse_tick_of_death у трупа). Его находит pickup{corpse:true}; запись переживает
-- возрождение. Все неподобранные трупы (последние CORPSES_MAX) — список `corpses` тех же записей: тело,
-- погибшее второй раз по дороге к первому трупу, забирает оба.
--
-- Броня после возрождения: пока новое тело живёт меньше REARM_TICKS, раз в секунду проверяется
-- слот брони — пуст, а в карманах броня (тело-игрок, вещи из сундука) — надевается лучшая
-- (scripts/lib/armor.lua auto_wear), шумное armor_equipped{item, armor}.
--
-- Крючки для других рефлексов: M.hooks.died[имя] = fn(helper, {tick, pos, surface}) — в on_died (тело
-- ещё alive); M.hooks.corpse_taken[имя] = fn(helper, {tick, pos, surface, complete, more}) — после каждого
-- подбора своего трупа (complete — труп пуст, more — остались другие свои трупы). surface — индекс поверхности. Вызов под pcall.
local util = require("scripts.core.util")
local events = require("scripts.core.events")
local registry = require("scripts.core.registry")
local err = require("scripts.core.err")
local ops = require("scripts.core.ops")
local armor = require("scripts.lib.armor")
local C = require("scripts.reflexes.common")

local M = {}
M.name = "reflexes.death"

M.RESPAWN_TICKS = 600   -- PROTOCOL §6.9
M.RETRY_TICKS = 300     -- нет места у точки возрождения — повтор
M.MAX_RETRIES = 12
M.SPAWN_RADIUS = 16     -- поиск свободного места вокруг точки возрождения
M.REARM_TICKS = 36000   -- 10 мин после возрождения мод сам надевает броню из карманов

local CHAR = { { filter = "type", type = "character" } }

M.CORPSES_MAX = 10
M.CORPSE_TICKS = 54000 -- столько игра хранит труп (15 минут)
M.CORPSE_RADIUS = 3   -- насколько далеко от записанного места лежит труп этого тела

M.hooks = { died = {}, corpse_taken = {} }

local function fire(list, id, info)
  local names = {}
  for name in pairs(list) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local ok, e = pcall(list[name], id, info)
    if not ok then err.count_module_error("death hook " .. name, e) end
  end
end

local function surface_name(index)
  local s = index ~= nil and game.get_surface(index) or nil
  if s ~= nil and s.valid then return s.name end
  return nil
end

local function gps(pos, surf)
  local tag = string.format("[gps=%.0f,%.0f", pos.x, pos.y)
  if surf ~= nil then tag = tag .. "," .. surf end
  return tag .. "]"
end

--- Одна строка в чат от имени тела (оно может быть мёртвым). → true, если сказано.
local function say(id, text)
  local ok = pcall(ops.say, { text = text }, { helper_id = id })
  return ok
end

local function announce(id, d, corpse)
  d.announced = true
  local surf = surface_name(d.surface)
  local left = math.max(0, math.ceil((d.tick + M.RESPAWN_TICKS - game.tick) / 60))
  local said = say(id, "Погиб у " .. gps(corpse or d.pos, surf) .. ". Вернусь через " .. left .. " с.")
  events.emit(id, "died", { pos = d.pos, corpse = corpse, surface = surf, respawn_s = left, said = said })
end

--- Записи неподобранных трупов, от старого к новому (новый список).
local function own_corpses(st)
  local out = {}
  for _, c in ipairs(st.corpses or { st.corpse }) do
    if not c.taken and (c == st.corpse or game.tick - c.tick < M.CORPSE_TICKS) then out[#out + 1] = c end
  end
  return out
end

function M.on_died(e)
  local ent = e.entity
  if not (ent and ent.valid and ent.type == "character") then return end
  local id, rec = registry.find_by_unit(ent.unit_number)
  if id == nil or rec.state ~= "alive" then return end -- "removed": helper_remove, не смерть
  local st = C.state(id, true)
  st.attack = nil
  st.low = nil
  st.death = {
    tick = game.tick, unit = ent.unit_number, pos = util.pos(ent.position),
    surface = ent.surface.index, force = ent.force.name, announced = false, retries = 0,
  }
  local list = own_corpses(st)
  st.corpse = { pos = util.pos(ent.position), surface = ent.surface.index, tick = game.tick }
  list[#list + 1] = st.corpse
  if #list > M.CORPSES_MAX then table.remove(list, 1) end
  st.corpses = list
  st.rearm = { dead_unit = ent.unit_number }
  fire(M.hooks.died, id, { tick = game.tick, pos = util.pos(ent.position), surface = ent.surface.index })
end

function M.on_post_died(e)
  local unit = e.unit_number
  if unit == nil then return end
  for id, st in pairs(C.all()) do
    local d = st.death
    if d ~= nil and d.unit == unit and not d.announced then
      local c = e.corpses and e.corpses[1]
      local cpos = c and c.valid and util.pos(c.position) or nil
      if cpos ~= nil and st.corpse ~= nil and st.corpse.tick == d.tick then st.corpse.pos = cpos end
      announce(id, d, cpos)
      return
    end
  end
end

--- Последний неподобранный труп помощника (все забраны — просто последний): {pos, surface (индекс), tick,
--- taken?} или nil.
function M.last_corpse(helper)
  local st = C.state(helper, false)
  if st == nil then return nil end
  local list = own_corpses(st)
  return list[#list] or st.corpse
end

--- Тик смерти трупа (nil — движок не говорит).
local function tick_of_death(e)
  local ok, t = pcall(function() return e.character_corpse_tick_of_death end)
  if ok then return t end
  return nil
end

--- Запись о трупе e, если это труп именно этого тела (тик смерти и место совпадают), иначе nil. Труп
--- хозяина и других помощников — nil.
function M.own_record(helper, e)
  local st = C.state(helper, false)
  if st == nil or e == nil or not e.valid then return nil end
  local t = tick_of_death(e)
  if t == nil then return nil end
  local last = st.corpse
  local list = own_corpses(st)
  if last ~= nil and last.taken then list[#list + 1] = last end
  for _, c in ipairs(list) do
    if c.pos ~= nil and c.tick == t and c.surface == e.surface.index
        and util.dist(util.xy(e.position), util.xy(c.pos)) <= M.CORPSE_RADIUS then
      return c
    end
  end
  return nil
end

function M.is_own_corpse(helper, e)
  return M.own_record(helper, e) ~= nil
end

--- Свой труп подобран (pickup{corpse:true}, extract из своего трупа). info = {complete = bool}:
--- complete=false — взято не всё, труп остаётся в списке; без info — как complete=true. record — запись
--- этого трупа (own_record), без неё — последний.
function M.corpse_taken(helper, info, record)
  local st = C.state(helper, false)
  local c = record or M.last_corpse(helper)
  local complete = info == nil or info.complete ~= false
  if c ~= nil and complete then c.taken = true end
  fire(M.hooks.corpse_taken, helper, {
    tick = game.tick, pos = c and c.pos or nil, surface = c and c.surface or nil, complete = complete,
    more = st ~= nil and own_corpses(st)[1] ~= nil,
  })
end

--- Броня после возрождения (см. шапку): новое тело, слот пуст, в карманах броня → надеть.
function M.rearm_sweep(tick)
  for id, st in pairs(C.all()) do
    local r = st.rearm
    if r ~= nil then
      local rec = registry.get(id)
      local e = rec and rec.entity
      if rec == nil or rec.state == "removed" then
        st.rearm = nil
      elseif rec.state == "alive" and e ~= nil and e.valid and e.unit_number ~= r.dead_unit then
        r.since = r.since or tick
        local ok, got = pcall(armor.auto_wear, e)
        if ok and got ~= nil then
          st.rearm = nil
          events.emit(id, "armor_equipped", { item = got.equipped, armor = got.armor })
        elseif tick - r.since >= M.REARM_TICKS then
          st.rearm = nil
        else
          -- броню уже надели (equip, extract{equip}) — дальше не смотрим
          local ok2, worn = pcall(function()
            local s = armor.slot(e)
            return s ~= nil and s.valid_for_read
          end)
          if ok2 and worn then st.rearm = nil end
        end
      end
    end
  end
end

local function give_up(id, st, reason)
  st.death = nil
  events.emit(id, "reflex_done", { type = "respawn", outcome = "failed", detail = { reason = reason } })
end

local function respawn(id, st, d, tick)
  local surface = game.get_surface(d.surface)
  if surface == nil or not surface.valid then return give_up(id, st, "surface_gone") end
  local force = game.forces[d.force]
  if force == nil or not force.valid then return give_up(id, st, "force_gone") end
  local spawn = util.xy(force.get_spawn_position(surface))
  local pos = surface.find_non_colliding_position("character", spawn, M.SPAWN_RADIUS, 0.5)
  local body
  if pos ~= nil then
    body = surface.create_entity{ name = "character", position = pos, force = force, quality = "normal" }
  end
  if body == nil or not body.valid then
    d.retries = (d.retries or 0) + 1
    if d.retries > M.MAX_RETRIES then return give_up(id, st, "no_place") end
    d.retry_tick = tick + M.RETRY_TICKS
    return
  end
  registry.set_body(id, body)
  st.death = nil
  C.body_state(id, body)
  local c = st.corpse
  local corpse
  if c ~= nil and not c.taken and c.pos ~= nil then
    corpse = { pos = util.pos(c.pos), surface = surface_name(c.surface) }
  end
  local text = "Вернулся."
  if corpse ~= nil then text = text .. " Мой труп — " .. gps(corpse.pos, corpse.surface) .. "." end
  local said = say(id, text)
  events.emit(id, "respawned", { pos = util.pos(body.position), corpse = corpse, said = said })
end

function M.sweep(tick)
  for id, st in pairs(C.all()) do
    local d = st.death
    if d ~= nil then
      local rec = registry.get(id)
      if rec == nil or rec.state ~= "dead" or rec.unit_number ~= d.unit then
        -- удалён, заспавнен заново или ядро смерть не отметило — возрождать нечего
        st.death = nil
      else
        if not d.announced and tick > d.tick then announce(id, d, rec.corpse_pos) end
        -- тело-игрок (PROTOCOL §7): возрождает движок, новое тело подхватывает helper_attach
        if rec.player_index == nil and tick >= d.tick + M.RESPAWN_TICKS and tick >= (d.retry_tick or 0) then
          respawn(id, st, d, tick)
        end
      end
    end
  end
end

M.reflexes = {}

M.events = {
  [defines.events.on_entity_died] = { handler = M.on_died, filter = CHAR },
  [defines.events.on_post_entity_died] = { handler = M.on_post_died, filter = CHAR },
}

M.on_nth = {
  [10] = function(e) M.sweep(e.tick) end,
  [60] = function(e) M.rearm_sweep(e.tick) end,
}

return M
