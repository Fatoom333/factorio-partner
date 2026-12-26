-- Рефлекс `evacuate` — разобрать постройки области, пока к ней идут враги, и поставить их обратно,
-- когда станет тихо. Контракт: docs/EVENTS.md (evacuate_started, evacuated, evacuate_missing,
-- evacuate_restored, reflex_resumed), docs/ACTIONS.md (deconstruct, place, insert, walk),
-- PROTOCOL.md §6.5 (только честная игра), §6.7 (живое — только видимое), §6.11 (качество).
--
--   evacuate { area:{left_top, right_bottom} (сторона ≤ 128) │ center:{x, y} + radius (1..64),
--              names?:[имя постройки] (≤ 32; только эти, в этом порядке), threat_radius?=40 (10..120),
--              return_after_s?=180 (30..1800), rebuild?=true }
--   Один на помощника. Включить или сменить при hold хозяина нельзя (owner_hold); убрать или сменить
--   область, пока идёт эвакуация или постройки в карманах ждут возврата (фаза не watch), — bad_args.
--   Включить или сменить область запросом агента можно, только если центр области не дальше MAX_DIST
--   клеток от тела (too_far с расстоянием). Кнопка «Охранять здесь» в окне хозяина (M.owner_guard) —
--   слово хозяина: без этого предела, без hold, «спросить» не нужно, «нельзя» всё равно запрещает.
--   Охрану хозяина (owner = true в записи набора storage.reflexes[helper]; ставит только M.owner_guard)
--   агент не убирает и не меняет (область, names, rebuild, threat_radius, return_after_s) — owner_forbids,
--   прежний набор остаётся; тот же evacuate без изменений в наборе можно. Снимает её только хозяин:
--   кнопкой «Снять охрану» или словом «не охраняй» (M.owner_unguard, scripts/core/owner_words.lua).
--
-- * Снимок. При включении (и при смене области или names) мод запоминает постройки своей силы в
--   области: имя, предмет, позиция, направление, вход/выход подземной ленты и погрузчика, рецепт
--   (сборочные машины), качество, модули внутри (с качеством) и настройки, которые игрок может
--   скопировать (Shift+ПКМ/ЛКМ) или унести чертежом: фильтры и режим фильтра манипуляторов и
--   погрузчиков, приоритеты и фильтр разделителей, логистические секции сундуков-запросчиков и буферов,
--   параметры комбинаторов, условия цепей, ограничение сундука, качество рецепта, провода (красный,
--   зелёный, медный — к каким постройкам и разъёмам, в том числе к себе же).
--   Ещё — зеркальность, приоритеты целей турелей, фильтр сундука-хранилища и чья постройка (origin
--   "owner" — хозяина, с last_user; "own" — помощника): при возврате постройка хозяина снова его.
--   Без предмета для постановки, некопаемое, техника с водителем и персонажи в снимок не идут;
--   железная дорога (рельсы, станции, семафоры), вагоны, локомотивы и машины — тоже: груз и топливо не
--   влезут в карманы, а поезда встанут. Предел — MAX_ENTITIES ценных построек (машины, турели,
--   энергия, сундуки; при names — все названные) и MAX_TOTAL всех вместе с лентами, трубами и
--   столбами; больше — отказ limit (кнопка хозяина сама берёт радиус меньше и говорит какой).
--   Снимок — простые таблицы в storage.evacuate[helper], сейв он переживает. В начале каждой
--   эвакуации область просматривается заново (новые постройки — в снимок, стоящие — свежие
--   настройки), а настройки каждой постройки перечитываются прямо перед её разбором.
-- * Угроза — враг силы, враждебной силе тела (кусаки, пентаподы, разрушитель и его сегменты; черви
--   стоят на месте, гнёзда сами не ходят — не угроза), ближе threat_radius к краю области и видимый
--   помощнику. Любой такой враг считается, в том числе кусаки, что стоят у своего гнезда: у гнёзд
--   threat_radius берут меньше. Пока всё спокойно, проверка — раз в WATCH_EVERY тиков, во время
--   эвакуации и возврата — раз в 10; сначала дешёвый подсчёт (count_entities_filtered), список
--   враждебных сил — из storage, раз в FORCES_EVERY.
-- * Эвакуация. Задачи тела снимаются (как у flee: что было, запоминается для возврата; если
--   перед этим уже было отступление flee и его возврат к делу ещё ждёт, эвакуация забирает его себе),
--   тело обычными задачами `deconstruct` (req "reflex:evacuate") подходит и разбирает постройки
--   снимка — ценные первыми (порядок names, иначе машины и буры, потом турели и энергия, сундуки,
--   манипуляторы, трубы, ленты, столбы), внутри одной ценности — по пути, от ближней к ближней.
--   Постройку, у которой видимый враг (DANGER клеток, у червей — DANGER_WORM), тело обходит и
--   пробует позже; враг так и не ушёл — она в left (reason "threatened", если так со всеми). Тело
--   ранено во время разбора ниже HURT здоровья — разбор кончается (reason "hurt"), тело отходит, не
--   дожидаясь flee. Не трогаются (kept): постройки, разбор которых хозяин
--   теперь запретил (perms «нельзя»), сундуки с содержимым и постройки с жидкостью внутри (оно не
--   влезет в карманы, жидкость пропадёт). Разобранное держится в карманах под охрану
--   (reserve.keep_items, тег "evacuate"): стройка и снабжение его не тратят. Постройки,
--   которой уже нет, — lost; если её взял другой помощник (она у него в storage.evacuate как taken
--   или его задача разбора её ждёт) — молча пропускается: области двух помощников могут пересекаться,
--   каждый возвращает своё. После — отступление обычной ходьбой прочь от врага (точки — как у flee).
--   Идёт и при hold хозяина: это защита, как flee. Пока идёт отступление flee, разбор ждёт; flee
--   прервал разбор больше MAX_FLEE_CUTS раз — враг уже у построек, эвакуация кончается (reason
--   "threatened"), остальное — left. Агент снял задачи разбора сам — эвакуация кончается (reason
--   "cancelled", его дело он решает сам; "owner_stop" — их снял «стоп» хозяина).
-- * Возврат. Врага нет return_after_s подряд, hold нет → (rebuild) задачи `place` по снимку из
--   карманов (рецепт и качество — тем же place), модули — задачами `insert` (по качеству). Ставится
--   только то, что разобрало это тело (taken); разрушенное (lost) не ставится и не просится. Карманы
--   считаются по (имя, качество): чего нет — evacuate_missing{items} (ключ "имя" или "имя@качество").
--   Стройку хозяин запретил (build «нельзя») — возврат ждёт, пока он разрешит (охрану сняли — итог
--   reason "owner_forbids", всё в left). Возврат ждёт его слова («стоп»), разрешения или трупа —
--   громкое evacuate_waiting{reason, held, items, said} и строка в чат: первый раз, когда тишина
--   прошла, потом раз в WAIT_EVERY, не больше WAIT_REPEATS повторов на одну эвакуацию. Настройки снимка
--   мод возвращает поставленной постройке сам, провода — когда весь возврат кончился и обе постройки
--   стоят (вернул или не трогал); провод к постройке, которой больше нет, и настройка, которую движок
--   не принял, — постройка в reset (почему — reset_why). «Стоп» хозяина посреди возврата — возврат ждёт
--   его слова и потом продолжается с того, что осталось (модули — тоже: список машин без модулей
--   хранится отдельно, в каждую кладётся только недостающее). Потом снятые задачи ставятся снова:
--   reflex_resumed{type:"evacuate"} (как после flee: агент поставил своё — возврат молча отменяется;
--   hold — reason "owner_hold"). Враг снова у области во время возврата — задачи постановки
--   снимаются, эвакуация заново.
-- * Снять охрану кнопкой хозяина (M.owner_unguard): в фазе watch рефлекс уходит из набора сразу;
--   иначе — после возврата (идущий разбор кончается reason "unguarded", новых эвакуаций до того нет,
--   разобранное не бросается в карманах), итог evacuate_restored несёт off:true.
-- * Смерть тела (хук death.hooks.died): разобранное — в трупе (state "in_corpse"), задачи сняты,
--   возврат ждёт (waiting "dead"); идёт разбор — evacuated{reason:"dead"}. Подобрали труп
--   (death.hooks.corpse_taken) — что вернулось в карманы, снова taken, и после тишины возврат.
--   Труп так и не подобрали, а все напоминания сказаны — возвращается то, что есть в карманах.
-- * Слепота: часть области не видна помощнику (PROTOCOL §6.7) — врага там он не заметит.
--   evacuate_blind{visible, box} (громкое): при включении и когда область из видимой стала
--   невидимой, не чаще раза в BLIND_EVERY.
-- * M.summary(id) — сводка для state (фаза, сколько в карманах, чего ждёт возврат, слепота).
-- * События (громкие): evacuate_started{area, threat:{name, pos, dist}},
--   evacuated{taken, lost, left?, kept?, in_corpse?, reason?}, evacuate_missing{items},
--   evacuate_restored{placed, missing, failed?, left?, in_corpse?, reset?, reset_why?, off?, reason?};
--   taken/lost/left/kept/placed/failed/reset — {имя постройки = число}, missing/items —
--   {ключ предмета = число}, reset_why — {имя постройки = [причина]} ("wire_to_gone", "wire",
--   "settings", "modules", "lossy"). left в evacuate_restored — что осталось в карманах; reason "dropped" —
--   снимок забыт (рефлекс убрали, сменили область в спокойной фазе, удалили помощника), а
--   разобранное осталось в карманах; "owner_forbids" — стройку запретил хозяин.
-- * Разрешения хозяина — при включении (scripts/core/reflexes.lua def.perms): разбор построек
--   снимка (deconstruct-owner — поставленных игроком, deconstruct-own — своих) и, при rebuild, build;
--   в начале каждой эвакуации и возврата «нельзя» проверяется снова. Сами задачи — свои вызовы мода,
--   мимо гейта.
local util = require("scripts.core.util")
local err = require("scripts.core.err")
local events = require("scripts.core.events")
local jobs = require("scripts.core.jobs")
local perms = require("scripts.core.perms")
local reflexes = require("scripts.core.reflexes")
local vis = require("scripts.core.vis")
local inv = require("scripts.lib.inventory")
local B = require("scripts.lib.build")
local C = require("scripts.reflexes.common")
local flee = require("scripts.reflexes.flee")
local death = require("scripts.reflexes.death")
local reserve = require("scripts.core.reserve")
local ops = require("scripts.core.ops")

local M = {}
M.name = "reflexes.evacuate"

M.REQ = "reflex:evacuate"      -- req задач разбора, постановки и отступления (виден в `jobs`)
M.RESUME_REQ = "resume:evacuate"
M.KEEP_TAG = "evacuate"        -- тег резерва карманов (reserve.keep_items)
M.MAX_ENTITIES = 200           -- ценных построек в снимке (ранг ≤ VALUABLE_RANK или из names)
M.MAX_TOTAL = 1000             -- всех построек в снимке
M.VALUABLE_RANK = 3
M.GUARD_STEP = 8               -- кнопка хозяина: на столько уменьшать радиус, пока не влезет
M.DANGER = 16                  -- враг ближе к постройке — её пока не разбирать
M.DANGER_WORM = 36             -- то же для червей (бьют издалека)
M.SKIP_TICKS = 120             -- через сколько пробовать постройку у врага снова
M.MAX_SKIPS = 5                -- столько раз враг у постройки — она в left
M.HURT = 0.6                   -- здоровье тела во время разбора ниже — отходить
M.PATH_MAX = 300               -- больше построек одной ценности — порядок по расстоянию, без цепочки
M.WAIT_EVERY = 18000           -- тиков между напоминаниями evacuate_waiting
M.WAIT_REPEATS = 3             -- повторов напоминания на одну эвакуацию
M.BLIND_EVERY = 18000          -- тиков между evacuate_blind
M.MAX_RADIUS = 64
M.MAX_SIDE = 128
M.MAX_NAMES = 32
M.MAX_DIST = 150               -- центр области от тела, когда evacuate включает агент
M.GUARD_RADIUS = 50            -- кнопка хозяина: радиус по умолчанию и его границы
M.GUARD_MIN, M.GUARD_MAX = 8, 64
M.BATCH = 8                    -- своих задач в очереди тела одновременно
M.MAX_FAILS = 2                -- столько раз не разобралась — дальше не пробуем
M.MAX_FLEE_CUTS = 3            -- столько раз flee прервал разбор — дальше не лезем к врагу
M.RETREAT = 40                 -- на сколько клеток отступать от врага
M.GOAL_RADIUS = 2
M.RESUME_MAX = 4
M.SCAN = 200                   -- событий за один просмотр буфера
M.WATCH_EVERY = 60             -- тиков между проверками угрозы, пока всё спокойно
M.FORCES_EVERY = 3600          -- тиков между пересчётами враждебных сил
M.MAX_WIRES = 64               -- проводов одной постройки в снимке
M.MAX_FILTERS = 64             -- ячеек фильтра одной постройки в снимке
M.THREAT_TYPES = { "unit", "spider-unit", "segmented-unit", "segment" }
M.DANGER_TYPES = { "unit", "spider-unit", "segmented-unit", "segment", "turret" }

-- не разбираются вовсе: железная дорога и всё, что ездит (груз, топливо, расписание поездов)
local EXCLUDED_TYPES = {
  ["straight-rail"] = true, ["curved-rail-a"] = true, ["curved-rail-b"] = true, ["half-diagonal-rail"] = true,
  ["legacy-straight-rail"] = true, ["legacy-curved-rail"] = true, ["rail-ramp"] = true, ["rail-support"] = true,
  ["elevated-straight-rail"] = true, ["elevated-curved-rail-a"] = true, ["elevated-curved-rail-b"] = true,
  ["elevated-half-diagonal-rail"] = true, ["train-stop"] = true, ["rail-signal"] = true,
  ["rail-chain-signal"] = true, locomotive = true, ["cargo-wagon"] = true, ["fluid-wagon"] = true,
  ["artillery-wagon"] = true, car = true, ["spider-vehicle"] = true,
}
M.EXCLUDED_TYPES = EXCLUDED_TYPES
local TURRETS = { ["ammo-turret"] = true, ["electric-turret"] = true, ["fluid-turret"] = true,
  ["artillery-turret"] = true, turret = true }

-- Ценность постройки по типу: меньше — разбирается раньше.
M.RANK = {
  ["mining-drill"] = 1, ["assembling-machine"] = 1, furnace = 1, lab = 1, beacon = 1, ["rocket-silo"] = 1,
  roboport = 1, reactor = 1, ["fusion-reactor"] = 1, ["fusion-generator"] = 1, ["agricultural-tower"] = 1,
  ["ammo-turret"] = 2, ["electric-turret"] = 2, ["fluid-turret"] = 2, ["artillery-turret"] = 2,
  boiler = 2, generator = 2, ["solar-panel"] = 2, accumulator = 2, radar = 2, ["offshore-pump"] = 2,
  pump = 2, ["storage-tank"] = 2,
  container = 3, ["logistic-container"] = 3,
  inserter = 4,
  pipe = 5, ["pipe-to-ground"] = 5,
  ["transport-belt"] = 6, ["underground-belt"] = 6, splitter = 6, loader = 6, ["loader-1x1"] = 6,
  ["electric-pole"] = 7, wall = 7, gate = 7, lamp = 7,
}
M.RANK_OTHER = 4

local CONTAINERS = { container = true, ["logistic-container"] = true }
-- постройки, чьи настройки мод не переносит (текст, звук): возвращаются без них, reset "lossy"
-- (и прочие, чьи настройки снимок не знает: имя и лимит станции, сигналы роботопорта и семафоров,
-- бесконечные сундуки и трубы, посадочная площадка и хаб платформы)
local LOSSY_TYPES = {
  ["programmable-speaker"] = true, ["display-panel"] = true, ["train-stop"] = true, roboport = true,
  ["rail-signal"] = true, ["rail-chain-signal"] = true, ["infinity-container"] = true, ["infinity-pipe"] = true,
  ["cargo-landing-pad"] = true, ["space-platform-hub"] = true,
}
-- вход/выход: create_entity{type=...} (place args.type)
local IO_TYPES = { ["underground-belt"] = "belt_to_ground_type", loader = "loader_type", ["loader-1x1"] = "loader_type" }

-- настройки постройки (свойства LuaEntity) по типу, в порядке записи
local ENTITY_PROPS = {
  inserter = { "use_filters", "inserter_filter_mode", "inserter_stack_size_override", "inserter_spoil_priority" },
  loader = { "use_filters", "loader_filter_mode" },
  ["loader-1x1"] = { "use_filters", "loader_filter_mode" },
  splitter = { "splitter_input_priority", "splitter_output_priority" },
  ["lane-splitter"] = { "splitter_input_priority", "splitter_output_priority" },
  ["logistic-container"] = { "request_from_buffers" },
  ["power-switch"] = { "power_switch_state" },
}
local FILTER_TYPES = { inserter = true, loader = true, ["loader-1x1"] = true }
local SPLITTERS = { splitter = true, ["lane-splitter"] = true }
-- комбинаторы: весь смысл — в parameters
local COMBINATORS = { ["arithmetic-combinator"] = true, ["decider-combinator"] = true, ["selector-combinator"] = true }
-- условия и режимы цепей обычных построек (LuaGenericOnOffControlBehavior и наследники); что у
-- постройки не бывает, движок не даёт прочесть — такое поле не попадает в снимок
local CB_PROPS = {
  "circuit_enable_disable", "circuit_condition", "connect_to_logistic_network", "logistic_condition",
  "circuit_set_filters", "circuit_read_hand_contents", "circuit_hand_read_mode", "circuit_set_stack_size",
  "circuit_stack_control_signal", "read_contents", "read_contents_mode", "circuit_read_resources",
  "resource_read_mode", "circuit_set_recipe", "circuit_read_contents", "include_in_crafting", "read_fuel", "set_requests",
  "circuit_read_ingredients", "circuit_read_recipe_finished", "circuit_recipe_finished_signal",
  "circuit_read_working", "circuit_working_signal", "use_colors", "color_mode", "output_signal", "input_networks", "output_networks",
}

-- ------------------------------------------------------------------ состояние

--- storage.evacuate[helper] = { key, surface, box, list = {запись снимка, ...}, phase, ... }
--- запись снимка: { name, item, count, pos, dir, io?, unit, quality, recipe?, modules?, settings?,
---                  wires?, lossy?, origin, last_user?, rank, state, fails, cuts, kept?, skips?, skip_until? }
--- modules — {ключ предмета = число} (inv.qkey: "имя" │ "имя@качество").
--- state: "present" (стоит) │ "taken" (разобрал это тело, в карманах) │ "lost" (уничтожена до разбора)
---        │ "other" (её взял другой помощник — вернёт он) │ "in_corpse" (тело погибло с ней в карманах)
---        │ "removed" (её не стало до набега — убрал или заменил хозяин; не lost).
--- phase: "watch" │ "evac" │ "retreat" │ "away" │ "restore".
local function all()
  local s = storage.evacuate
  if type(s) ~= "table" then
    s = {}
    storage.evacuate = s
  end
  return s
end

function M.state(helper)
  local s = storage.evacuate
  return type(s) == "table" and s[helper] or nil
end

--- Область рефлекса как {left_top, right_bottom} (углы упорядочены).
function M.box_of(p)
  if p.area ~= nil then
    local a, b = p.area.left_top, p.area.right_bottom
    return {
      left_top = { x = math.min(a.x, b.x), y = math.min(a.y, b.y) },
      right_bottom = { x = math.max(a.x, b.x), y = math.max(a.y, b.y) },
    }
  end
  local c, r = p.center, p.radius
  return { left_top = { x = c.x - r, y = c.y - r }, right_bottom = { x = c.x + r, y = c.y + r } }
end

local function key_of(p)
  local b = M.box_of(p)
  return string.format("%.2f,%.2f,%.2f,%.2f|%s", b.left_top.x, b.left_top.y, b.right_bottom.x, b.right_bottom.y,
    table.concat(p.names or {}, ","))
end

--- Расстояние от точки до прямоугольника (0 — внутри).
local function box_dist(p, b)
  local dx = math.max(b.left_top.x - p.x, 0, p.x - b.right_bottom.x)
  local dy = math.max(b.left_top.y - p.y, 0, p.y - b.right_bottom.y)
  return math.sqrt(dx * dx + dy * dy)
end

local function prop(obj, key)
  if obj == nil then return nil end
  local ok, v = pcall(function() return obj[key] end)
  if ok then return v end
  return nil
end

local function add(map, name, n)
  map[name] = (map[name] or 0) + (n or 1)
end

local function or_nil(map)
  if map == nil or next(map) == nil then return nil end
  return map
end

local function count_state(st, state)
  local out = {}
  for _, en in ipairs(st.list) do
    if en.state == state then add(out, en.name) end
  end
  return out
end

-- ------------------------------------------------------------------ настройки построек

--- Имя прототипа: строка │ LuaPrototype │ {name=…} → строка │ nil.
local function nm(x)
  if type(x) == "string" then return x end
  local v = prop(x, "name")
  if type(v) == "string" then return v end
  return nil
end

--- Фильтр предмета (строка, ItemFilter, ItemIDAndQualityIDPair, LuaItemPrototype) → {name, quality?, comparator?}.
local function plain_filter(f)
  if f == nil then return nil end
  if type(f) == "string" then return { name = f } end
  local name = nm(prop(f, "name"))
  if name == nil then name = nm(f) end
  if name == nil then return nil end
  local out = { name = name }
  local q = nm(prop(f, "quality"))
  if q ~= nil then out.quality = q end
  local c = prop(f, "comparator")
  if type(c) == "string" then out.comparator = c end
  return out
end

local function read_props(obj, keys)
  local out = {}
  for _, k in ipairs(keys) do
    local v = util.plain(prop(obj, k))
    if v ~= nil then out[k] = v end
  end
  return or_nil(out)
end

--- Логистические секции (LuaLogisticSections или секции постоянного комбинатора) → список │ nil.
local function read_sections(holder)
  local n = prop(holder, "sections_count")
  if type(n) ~= "number" or n <= 0 then return nil end
  local out = {}
  for i = 1, n do
    local ok, s = pcall(function() return holder.get_section(i) end)
    if ok and s ~= nil and prop(s, "is_manual") ~= false then
      local g = prop(s, "group")
      out[#out + 1] = {
        group = type(g) == "string" and g or "", active = prop(s, "active"), multiplier = prop(s, "multiplier"),
        filters = util.plain(prop(s, "filters")) or {},
      }
    end
  end
  return or_nil(out)
end

--- Записать секции; → true │ false (что-то движок не принял).
local function write_sections(holder, list)
  local ok_all = true
  for i, rec in ipairs(list) do
    local ok = pcall(function()
      local group = rec.group ~= "" and rec.group or nil
      local s
      if i <= holder.sections_count then s = holder.get_section(i) else s = holder.add_section(group) end
      if s == nil then error("no section") end
      if group ~= nil and s.group ~= group then s.group = group end
      if group == nil and next(rec.filters or {}) ~= nil then s.filters = rec.filters end
      if rec.active ~= nil then s.active = rec.active end
      if rec.multiplier ~= nil then s.multiplier = rec.multiplier end
    end)
    if not ok then ok_all = false end
  end
  return ok_all
end

--- Настройки управления цепью (LuaControlBehavior) → таблица │ nil. wired — у постройки есть
--- красные или зелёные провода (без них условия цепи ничего не значат).
local function read_cb(e, wired)
  local ok, cb = pcall(function() return e.get_control_behavior() end)
  if not ok or cb == nil then return nil end
  if COMBINATORS[e.type] then
    local p = util.plain(prop(cb, "parameters"))
    return p ~= nil and { parameters = p } or nil
  end
  if e.type == "constant-combinator" then
    return { enabled = prop(cb, "enabled"), sections = read_sections(cb) }
  end
  if not wired and prop(cb, "connect_to_logistic_network") ~= true then return nil end
  local props = read_props(cb, CB_PROPS)
  return props ~= nil and { props = props } or nil
end

local function read_settings(e, wired)
  local out = {}
  local keys = ENTITY_PROPS[e.type]
  if keys ~= nil then out.props = read_props(e, keys) end
  if FILTER_TYPES[e.type] then
    local n = prop(e, "filter_slot_count")
    if type(n) == "number" and n > 0 then
      local list = {}
      for i = 1, math.min(n, M.MAX_FILTERS) do
        local ok, f = pcall(function() return e.get_filter(i) end)
        local pf = ok and plain_filter(f) or nil
        if pf ~= nil then list[#list + 1] = { i = i, f = pf } end
      end
      out.filters = or_nil(list)
    end
  end
  if SPLITTERS[e.type] then out.splitter_filter = plain_filter(prop(e, "splitter_filter")) end
  if e.type == "logistic-container" then
    local ok, s = pcall(function() return e.get_logistic_sections() end)
    if ok and s ~= nil then out.sections = read_sections(s) end
  end
  if CONTAINERS[e.type] then
    -- ограничение сундука (красный крестик в инвентаре)
    local ok, bar = pcall(function()
      local i = e.get_inventory(defines.inventory.chest)
      if i == nil or not i.supports_bar() then return nil end
      local b = i.get_bar()
      if b <= #i then return b end
      return nil
    end)
    if ok and type(bar) == "number" then out.bar = bar end
  end
  if e.type == "assembling-machine" then
    -- рецепт place ставит обычного качества; другое качество рецепта — здесь
    local ok, r, q = pcall(function() return e.get_recipe() end)
    local qn = ok and r ~= nil and q ~= nil and inv.quality_name(q) or inv.NORMAL
    local rn = ok and r ~= nil and (type(r) == "string" and r or prop(r, "name")) or nil
    if qn ~= inv.NORMAL and type(rn) == "string" then out.recipe_quality = { name = rn, quality = qn } end
  end
  -- зеркальная постройка (химзавод, сборщик с трубами): без зеркала трубы не стыкуются
  if prop(e, "mirroring") == true then out.mirroring = true end
  if e.type == "logistic-container" then out.storage_filter = plain_filter(prop(e, "storage_filter")) end
  if TURRETS[e.type] then
    local list = {}
    for i = 1, M.MAX_FILTERS do
      local ok, t = pcall(function() return e.get_priority_target(i) end)
      if not ok then break end
      local n = nm(t)
      if n ~= nil then list[#list + 1] = { i = i, name = n } end
    end
    out.priority = or_nil(list)
    local ign = prop(e, "ignore_unprioritised_targets")
    if ign == true then out.ignore_unprioritised = true end
  end
  out.cb = read_cb(e, wired)
  return or_nil(out)
end

--- Вернуть настройки снимка поставленной постройке; → true │ false (что-то движок не принял).
local function apply_settings(e, s)
  local ok_all = true
  local function try(fn)
    if not pcall(fn) then ok_all = false end
  end
  for _, k in ipairs(ENTITY_PROPS[e.type] or {}) do
    local v = s.props and s.props[k]
    if v ~= nil then try(function() e[k] = v end) end
  end
  for _, x in ipairs(s.filters or {}) do
    if not pcall(function() e.set_filter(x.i, x.f) end) then
      try(function() e.set_filter(x.i, x.f.name) end)
    end
  end
  if s.splitter_filter ~= nil then
    if not pcall(function() e.splitter_filter = s.splitter_filter end) then
      try(function() e.splitter_filter = s.splitter_filter.name end)
    end
  end
  if s.bar ~= nil then
    try(function()
      local i = e.get_inventory(defines.inventory.chest)
      if i == nil then error("no inventory") end
      i.set_bar(s.bar)
    end)
  end
  if s.recipe_quality ~= nil then
    try(function() e.set_recipe(s.recipe_quality.name, s.recipe_quality.quality) end)
  end
  if s.mirroring then try(function() e.mirroring = true end) end
  if s.storage_filter ~= nil then
    if not pcall(function() e.storage_filter = s.storage_filter end) then
      try(function() e.storage_filter = s.storage_filter.name end)
    end
  end
  for _, x in ipairs(s.priority or {}) do
    try(function() e.set_priority_target(x.i, x.name) end)
  end
  if s.ignore_unprioritised then try(function() e.ignore_unprioritised_targets = true end) end
  if s.sections ~= nil then
    local ok, holder = pcall(function() return e.get_logistic_sections() end)
    if not ok or holder == nil or not write_sections(holder, s.sections) then ok_all = false end
  end
  if s.cb ~= nil then
    local ok, cb = pcall(function() return e.get_or_create_control_behavior() end)
    if not ok or cb == nil then
      ok_all = false
    else
      if s.cb.parameters ~= nil then try(function() cb.parameters = s.cb.parameters end) end
      if s.cb.enabled ~= nil then try(function() cb.enabled = s.cb.enabled end) end
      if s.cb.sections ~= nil and not write_sections(cb, s.cb.sections) then ok_all = false end
      for _, k in ipairs(CB_PROPS) do
        local v = s.cb.props and s.cb.props[k]
        if v ~= nil then try(function() cb[k] = v end) end
      end
    end
  end
  return ok_all
end

-- ------------------------------------------------------------------ провода

local function player_origin(w)
  local wo = defines.wire_origin
  local o = prop(w, "origin")
  return o == nil or wo == nil or wo.player == nil or o == wo.player
end

local function is_copper(c)
  local wt = defines.wire_type
  local t = prop(c, "wire_type")
  return wt ~= nil and t ~= nil and t == wt.copper
end

--- Провода игрока от постройки: {{c, tc, name, pos}, ...} │ nil, и есть ли среди них красные/зелёные.
local function read_wires(e)
  local ok, cons = pcall(function() return e.get_wire_connectors(false) end)
  if not ok or type(cons) ~= "table" then return nil, false end
  local out, circuit = {}, false
  for cid, c in pairs(cons) do
    local ok2, list = pcall(function() return c.connections end)
    if ok2 and type(list) == "table" and type(cid) == "number" then
      for _, w in ipairs(list) do
        if #out >= M.MAX_WIRES then break end
        local t = prop(w, "target")
        local owner, tid = prop(t, "owner"), prop(t, "wire_connector_id")
        -- провод к себе же (выход комбинатора на его вход) — к другому разъёму той же постройки
        if player_origin(w) and owner ~= nil and prop(owner, "valid") ~= false and type(tid) == "number"
            and (owner ~= e or tid ~= cid) then
          out[#out + 1] = { c = cid, tc = tid, name = owner.name, pos = util.xy(owner.position) }
          if not is_copper(c) then circuit = true end
        end
      end
    end
  end
  return or_nil(out), circuit
end

-- ------------------------------------------------------------------ снимок

--- Порядок names: имя -> место в списке.
local function name_order(p)
  local order = {}
  for i, n in ipairs(p.names or {}) do
    if order[n] == nil then order[n] = i end
  end
  return order
end

local function rank_of(e, order)
  return order[e.name] or M.RANK[e.type] or M.RANK_OTHER
end

--- Ценная постройка (считается в MAX_ENTITIES): названная в names или ранга ≤ VALUABLE_RANK.
local function valuable(e, names, order)
  if names ~= nil then return true end
  return rank_of(e, order) <= M.VALUABLE_RANK
end

--- Постройки области, которые рефлекс разбирает: своей силы, копаемые, с предметом для постановки,
--- не железная дорога и не техника. Сверх предела: lenient — не брать лишние (сначала ценные),
--- иначе — отказ limit с числами.
local function scan(h, box, names, lenient)
  local filter = { area = { left_top = box.left_top, right_bottom = box.right_bottom }, force = h.force }
  if names ~= nil then filter.name = names end
  local order = name_order({ names = names })
  local out, cheap, n_val = {}, {}, 0
  for _, e in ipairs(h.surface.find_entities_filtered(filter)) do
    if e.valid and e ~= h and not EXCLUDED_TYPES[e.type] and B.why_not_minable(e) == nil and not B.has_driver(e)
        and B.place_items(e.prototype)[1] ~= nil then
      if valuable(e, names, order) then
        n_val = n_val + 1
        if not lenient or n_val <= M.MAX_ENTITIES then out[#out + 1] = e end
      else
        cheap[#cheap + 1] = e
      end
    end
  end
  local total = n_val + #cheap
  if not lenient and (n_val > M.MAX_ENTITIES or total > M.MAX_TOTAL) then
    err.raise("limit", string.format("%d valuable buildings (machines, turrets, power, chests; at most %d) and %d in all"
      .. " (at most %d) in the area; use a smaller area or names", n_val, M.MAX_ENTITIES, total, M.MAX_TOTAL),
      { valuable = n_val, total = total, max_valuable = M.MAX_ENTITIES, max_total = M.MAX_TOTAL })
  end
  for _, e in ipairs(cheap) do
    if #out >= M.MAX_TOTAL then break end
    out[#out + 1] = e
  end
  return out
end
M.scan = scan

--- Чья постройка: "owner" (хозяина; last_user — индекс игрока, если он известен) │ "own" (помощника).
local function origin_of(e)
  if not perms.owner_built(e) then return "own", nil end
  local lu = prop(e, "last_user")
  local idx = lu ~= nil and prop(lu, "index") or nil
  return "owner", type(idx) == "number" and idx or nil
end

local function record(e, order)
  local it = B.place_items(e.prototype)[1]
  local en = {
    name = e.name, item = it.name, count = it.count, pos = util.xy(e.position), dir = e.direction or 0,
    unit = e.unit_number, state = "present", fails = 0, cuts = 0,
    rank = rank_of(e, order),
  }
  en.quality = inv.quality_name(prop(e, "quality"))
  en.origin, en.last_user = origin_of(e)
  local io = IO_TYPES[e.type] and prop(e, IO_TYPES[e.type]) or nil
  if io == "input" or io == "output" then en.io = io end
  if e.type == "assembling-machine" then
    local ok, r = pcall(function() return e.get_recipe() end)
    if ok and r ~= nil then en.recipe = type(r) == "string" and r or prop(r, "name") end
  end
  local ok, mi = pcall(function() return e.get_module_inventory() end)
  if ok and mi ~= nil then en.modules = or_nil(inv.counts_q(mi)) end
  local wired
  en.wires, wired = read_wires(e)
  local ok2, s = pcall(read_settings, e, wired)
  if ok2 then en.settings = s else en.lossy = true end
  if LOSSY_TYPES[e.type] then en.lossy = true end
  return en
end

-- поля записи, которые знает ход эвакуации (свежий просмотр их не трогает)
local RUN_FIELDS = { state = true, fails = true, cuts = true, kept = true, skips = true, skip_until = true }

--- Перечитать запись с постройки, что стоит сейчас (настройки, модули, провода, рецепт, направление).
local function update(en, e, order)
  local ok, fresh = pcall(record, e, order)
  if not ok then return end
  for k in pairs(en) do
    if not RUN_FIELDS[k] then en[k] = nil end
  end
  for k, v in pairs(fresh) do
    if not RUN_FIELDS[k] then en[k] = v end
  end
end

local function spot_key(name, pos)
  return string.format("%s@%.2f,%.2f", name, pos.x, pos.y)
end

local function snapshot(h, p)
  local box = M.box_of(p)
  local order = name_order(p)
  local list, keys = {}, {}
  for _, e in ipairs(scan(h, box, p.names)) do
    list[#list + 1] = record(e, order)
    perms.dig_keys(e, keys)
  end
  -- ключи разбора построек снимка: на них при включении было разрешение (гейт def.perms)
  local dig_ok = {}
  for _, k in ipairs(keys) do dig_ok[k] = true end
  table.sort(list, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.pos.y ~= b.pos.y then return a.pos.y < b.pos.y end
    return a.pos.x < b.pos.x
  end)
  return { key = key_of(p), surface = h.surface.index, box = box, list = list, phase = "watch", dig_ok = dig_ok }
end

--- Новую постройку (её не было при включении) можно разбирать без нового вопроса: её ключи разбора
--- уже разрешены при включении или стоят на «сам».
local function dig_allowed(st, e)
  for _, k in ipairs(perms.dig_keys(e, {})) do
    if not (st.dig_ok ~= nil and st.dig_ok[k]) and perms.get(k) ~= "auto" then return false end
  end
  return true
end

--- Область заново (начало эвакуации): стоящие — свежие записи, вернувшиеся на место lost и other —
--- снова present, новые постройки — в конец снимка (до MAX_TOTAL; индексы прежних записей не
--- меняются: на них ссылаются задачи и списки возврата). Разобранное этим телом (taken), которое
--- снова стоит, — present: его поставил кто-то другой, предмет в карманах больше не держится.
local function refresh(id, h, st, p)
  local ok, found = pcall(scan, h, st.box, p.names, true)
  if not ok then return end
  local order = name_order(p)
  local by_unit, by_spot = {}, {}
  for i, en in ipairs(st.list) do
    if en.unit ~= nil then by_unit[en.unit] = i end
    by_spot[spot_key(en.name, en.pos)] = i
  end
  local seen = {}
  for _, e in ipairs(found) do
    local i = by_unit[e.unit_number] or by_spot[spot_key(e.name, util.xy(e.position))]
    local en = i and st.list[i] or nil
    if en ~= nil then
      seen[i] = true
      if en.state == "taken" and reserve.unkeep_items ~= nil then
        -- постройка и её модули больше не ждут возврата
        local items = { [inv.qkey(en.item, en.quality)] = en.count or 1 }
        for k, n in pairs(en.modules or {}) do add(items, k, n) end
        pcall(reserve.unkeep_items, id, M.KEEP_TAG, items)
      end
      -- снова стоит (в том числе то, что осталось в трупе: его поставили заново)
      if en.state ~= "present" then en.fails, en.cuts = 0, 0 end
      update(en, e, order)
      en.state = "present"
    elseif #st.list < M.MAX_TOTAL and dig_allowed(st, e) then
      -- новая постройка хозяина без его разрешения на разбор — не трогается (спросить заново —
      -- включить охрану ещё раз)
      local ok2, rec = pcall(record, e, order)
      if ok2 then st.list[#st.list + 1] = rec end
    end
  end
  -- на месте стоявшей при включении постройки теперь другая постройка своей силы (хозяин заменил её
  -- до набега): не враг её разрушил — "removed", в lost не идёт; встанет снова — снова present.
  -- Пустое место (разрушена, взял другой помощник) решает разбор как прежде: lost │ other.
  for i, en in ipairs(st.list) do
    if en.state == "present" and not seen[i] then
      local same, other = false, false
      for _, x in ipairs(h.surface.find_entities_filtered{ position = en.pos, radius = 0.5, force = h.force }) do
        if x.valid and x ~= h and x.type ~= "entity-ghost" and x.type ~= "tile-ghost" and x.type ~= "character" then
          if x.name == en.name then same = true else other = true end
        end
      end
      if other and not same then en.state = "removed" end
    end
  end
end

-- ------------------------------------------------------------------ угроза

--- Враждебные силе own силы: из storage, пересчёт раз в FORCES_EVERY (одинаково у всех игроков).
local function enemy_forces(own, tick)
  local cache = storage.evacuate_forces
  if type(cache) ~= "table" then
    cache = {}
    storage.evacuate_forces = cache
  end
  local c = cache[own.name]
  if c ~= nil and tick - c.tick < M.FORCES_EVERY and tick >= c.tick then return c.list end
  local out = {}
  for _, f in pairs(game.forces) do
    local ok, name, yes = pcall(function() return f.name, f.name ~= own.name and own.is_enemy(f) end)
    if ok and yes == true then out[#out + 1] = name end
  end
  cache[own.name] = { tick = tick, list = out }
  return out
end

--- Ближайший к области видимый враг, который может прийти: {name, pos, dist} │ nil.
local function find_threat(id, h, st, p, tick)
  local forces = enemy_forces(h.force, tick or game.tick)
  if forces[1] == nil then return nil end
  local b, r = st.box, p.threat_radius
  local filter = {
    area = { left_top = { x = b.left_top.x - r, y = b.left_top.y - r },
             right_bottom = { x = b.right_bottom.x + r, y = b.right_bottom.y + r } },
    type = M.THREAT_TYPES, force = forces,
  }
  if h.surface.count_entities_filtered(filter) == 0 then return nil end
  local best
  for _, e in ipairs(h.surface.find_entities_filtered(filter)) do
    if e.valid then
      local pos = util.xy(e.position)
      local d = box_dist(pos, b)
      if d <= r and (best == nil or d < best.dist) and vis.visible(id, h.surface, pos, h.force) then
        best = { name = e.name, pos = pos, dist = d }
      end
    end
  end
  return best
end

--- У постройки в pos видимый враг: кусака ближе DANGER или червь ближе DANGER_WORM.
local function danger_at(id, h, pos, tick)
  local forces = enemy_forces(h.force, tick or game.tick)
  if forces[1] == nil then return false end
  local filter = { position = pos, radius = M.DANGER_WORM, type = M.DANGER_TYPES, force = forces }
  if h.surface.count_entities_filtered(filter) == 0 then return false end
  for _, e in ipairs(h.surface.find_entities_filtered(filter)) do
    if e.valid then
      local p = util.xy(e.position)
      local r = e.type == "turret" and M.DANGER_WORM or M.DANGER
      if util.dist(p, pos) <= r and vis.visible(id, h.surface, p, h.force) then return true end
    end
  end
  return false
end

--- Слепота области: при включении (first) и при переходе из видимой в невидимую — evacuate_blind,
--- не чаще раза в BLIND_EVERY. st.blind — часть области не видна.
local function look_blind(id, h, st, tick, first)
  local share = vis.share(id, h.surface, st.box, h.force)
  local blind = share < 1
  local was = st.blind == true
  st.blind = blind or nil
  if not blind then return end
  if not first and was then return end
  if st.blind_told ~= nil and tick >= st.blind_told and tick - st.blind_told < M.BLIND_EVERY then return end
  st.blind_told = tick
  events.emit(id, "evacuate_blind", { visible = math.floor(share * 100 + 0.5) / 100, box = util.plain(st.box),
    said = false }, { loud = true })
end

-- ------------------------------------------------------------------ задачи тела

local function entity_of(h, en)
  local list = h.surface.find_entities_filtered{ position = en.pos, radius = 0.5, name = en.name, force = h.force }
  for _, e in ipairs(list) do
    if e.valid and (en.unit == nil or e.unit_number == en.unit) then return e end
  end
  return nil
end

--- Та же постройка на месте записи, кем бы ни поставлена (номер мог смениться).
local function standing(h, en)
  local list = h.surface.find_entities_filtered{ position = en.pos, radius = 0.5, name = en.name, force = h.force }
  for _, e in ipairs(list) do
    if e.valid then return e end
  end
  return nil
end

local function fleeing(id)
  local s = C.state(id)
  return s ~= nil and s.flee ~= nil
end

local function job_pending(id, job)
  local active = jobs.active(id)
  if active ~= nil and active.job == job then return true end
  local q = jobs.queue_of(id, false)
  for _, t in ipairs(q and q.queue or {}) do
    if t.job == job then return true end
  end
  return false
end

local function idle(id)
  if jobs.active(id) ~= nil then return false end
  local q = jobs.queue_of(id, false)
  return q == nil or q.queue == nil or q.queue[1] == nil
end

local function act(id, h, tick, name, args, replace, hold_ok)
  return pcall(jobs.op_act, { ["do"] = name, args = args, replace = replace == true },
    { helper_id = id, request_id = M.REQ, entity = h, tick = tick, owner_hold_ok = hold_ok == true or nil })
end

--- Снять свои задачи из очереди тела (без событий об итоге в состояние: они уже не нужны).
local function cancel_pending(id, h, st)
  for _, p in ipairs(st.pending or {}) do
    if job_pending(id, p.job) then
      pcall(jobs.op_cancel, { job = p.job }, { helper_id = id, entity = h, tick = game.tick })
    end
  end
  st.pending = {}
end

local function has_present(st)
  for _, en in ipairs(st.list) do
    if en.state == "present" and en.fails < M.MAX_FAILS and en.kept == nil then return true end
  end
  return false
end

--- Хозяин запретил разбор этой постройки (perms «нельзя»)?
local function dig_denied(e)
  for _, k in ipairs(perms.dig_keys(e, {})) do
    if perms.get(k) == "deny" then return true end
  end
  return false
end

--- Сундук с содержимым: оно уйдёт в карманы и забьёт их.
local function has_contents(e)
  if not CONTAINERS[e.type] then return false end
  local ok, empty = pcall(function()
    local i = e.get_inventory(defines.inventory.chest)
    if i == nil then return true end
    return i.is_empty()
  end)
  return ok and empty == false
end

--- Жидкость внутри (бак, труба, химзавод, насос): при разборе она пропадёт.
local function has_fluid(e)
  local ok, yes = pcall(function()
    for i = 1, e.fluids_count do
      local f = e.get_fluid(i)
      if f ~= nil and (f.amount or 0) > 0 then return true end
    end
    return false
  end)
  return ok and yes == true
end

-- ------------------------------------------------------------------ карманы под охрану

--- Предметы записи в карманах: сама постройка и её модули ({ключ inv.qkey = число}).
local function en_items(en)
  local out = { [inv.qkey(en.item, en.quality)] = en.count or 1 }
  for k, n in pairs(en.modules or {}) do add(out, k, n) end
  return out
end

local function keep(id, items)
  if reserve.keep_items ~= nil and items ~= nil and next(items) ~= nil then
    pcall(reserve.keep_items, id, M.KEEP_TAG, items)
  end
end

--- Снять резерв: items = nil — весь резерв охраны этого тела.
local function unkeep(id, items)
  if reserve.unkeep_items ~= nil and (items == nil or next(items) ~= nil) then
    pcall(reserve.unkeep_items, id, M.KEEP_TAG, items)
  end
end

local function same_spot(a, b)
  return a.name == b.name and a.pos ~= nil and b.pos ~= nil and a.pos.x == b.pos.x and a.pos.y == b.pos.y
end

--- Постройку записи en взял (или сейчас разбирает) другой помощник своей охраной: у него в снимке
--- она taken либо его задача разбора по ней ещё идёт. Сопоставление — по номеру или имени и месту.
local function taken_by_other(id, st, en)
  for other, s in pairs(all()) do
    if other ~= id and type(s) == "table" and s.surface == st.surface and type(s.list) == "table" then
      local busy = {}
      for _, p in ipairs(s.pending or {}) do
        if p.kind == "take" and p.idx ~= nil then busy[p.idx] = true end
      end
      for i, x in ipairs(s.list) do
        if (x.state == "taken" or x.state == "in_corpse" or (x.state == "present" and busy[i]))
            and x.name == en.name and ((en.unit ~= nil and x.unit == en.unit) or same_spot(x, en)) then
          return true
        end
      end
    end
  end
  return false
end

--- Постройки нет на месте: взял другой помощник — "other" (молча), иначе — lost.
local function gone(id, st, en)
  if taken_by_other(id, st, en) then
    en.state = "other"
  else
    en.state = "lost"
    add(st.lost, en.name)
  end
end

-- ------------------------------------------------------------------ возврат настроек

--- Постройка поставлена без части настроек: в reset (одна на постройку) и причина в reset_why.
local function mark_reset(st, idx, why)
  local en = st.list[idx]
  st.reset = st.reset or {}
  st.reset_idx = st.reset_idx or {}
  st.reset_why = st.reset_why or {}
  if not st.reset_idx[idx] then
    st.reset_idx[idx] = true
    add(st.reset, en.name)
  end
  local list = st.reset_why[en.name] or {}
  st.reset_why[en.name] = list
  for _, w in ipairs(list) do
    if w == why then return end
  end
  list[#list + 1] = why
  table.sort(list)
end

local function find_at(h, name, pos)
  local list = h.surface.find_entities_filtered{ position = pos, radius = 0.5, name = name, force = h.force }
  for _, e in ipairs(list) do
    if e.valid then return e end
  end
  return nil
end

--- Провода поставленных построек — к тем, что стоят (вернул или не трогал). Провод к постройке,
--- которой больше нет, — reset "wire_to_gone"; движок не соединил — reset "wire".
local function rewire(h, st)
  for _, idx in ipairs(st.rewire or {}) do
    local en = st.list[idx]
    local e = en and en.state == "present" and en.wires ~= nil and (entity_of(h, en) or standing(h, en)) or nil
    if e ~= nil then
      for _, w in ipairs(en.wires) do
        local t = (w.name == en.name and w.pos.x == en.pos.x and w.pos.y == en.pos.y) and e or find_at(h, w.name, w.pos)
        if t == nil then
          mark_reset(st, idx, "wire_to_gone")
        else
          local ok, a, b = pcall(function()
            return e.get_wire_connector(w.c, true), t.get_wire_connector(w.tc, true)
          end)
          if not ok or a == nil or b == nil then
            mark_reset(st, idx, "wire")
          else
            local ok2, already = pcall(function() return a.is_connected_to(b) end)
            if not (ok2 and already == true) then
              local ok3, done = pcall(function() return a.connect_to(b, false) end)
              if not ok3 or done == false then mark_reset(st, idx, "wire") end
            end
          end
        end
      end
    end
  end
  st.rewire = nil
end

--- Постройка встала: настройки снимка — ей сразу, провода — в конце возврата.
local function restored(h, st, idx)
  local en = st.list[idx]
  if en.lossy then mark_reset(st, idx, "lossy") end
  if en.wires ~= nil then
    st.rewire = st.rewire or {}
    st.rewire[#st.rewire + 1] = idx
  end
  if en.settings == nil then return end
  local e = entity_of(h, en)
  if e == nil or not apply_settings(e, en.settings) then mark_reset(st, idx, "settings") end
end

-- ------------------------------------------------------------------ итоги задач

local CANCEL = { cancelled = true, no_helper = true, owner_hold = true }

--- Задача снята. Отступление flee — вернуть запись в очередь (но не больше MAX_FLEE_CUTS раз);
--- «стоп» хозяина — особый итог; иначе её снял агент.
local function on_cut(id, st, p, en)
  if fleeing(id) then
    en.cuts = (en.cuts or 0) + 1
    if en.cuts > M.MAX_FLEE_CUTS then
      st.aborted = "threatened" -- враг уже у построек: не ходить к нему снова и снова
      en.fails = M.MAX_FAILS
      if p.kind == "take" then add(st.left, en.name) else add(st.failed, en.name) end
      return
    end
    table.insert(st.todo, 1, p.idx) -- отступление flee: дело продолжится после него
  elseif jobs.held(id) ~= nil then
    if p.kind == "place" then table.insert(st.todo, 1, p.idx) end
    st.aborted = "owner_stop"
  else
    st.aborted = "cancelled"
  end
end

local function on_result(id, h, st, p, ev)
  local d = ev.data
  local done = ev.kind == "job_done"
  local en = p.idx and st.list[p.idx] or nil
  if p.kind == "take" and en ~= nil then
    if done then
      local removed = type(d.detail) == "table" and d.detail.removed or 0
      if type(removed) == "number" and removed >= 1 then
        en.state = "taken"
        add(st.taken, en.name)
        if st.mods_due ~= nil then st.mods_due[p.idx] = nil end
        keep(id, en_items(en))
      else
        gone(id, st, en) -- исчезла сама (или её разобрал кто-то другой), пока тело шло
      end
    elseif d.code == "not_found" then
      gone(id, st, en)
    elseif CANCEL[d.code] then
      on_cut(id, st, p, en)
    else
      en.fails = en.fails + 1
      add(st.left, en.name)
    end
  elseif p.kind == "place" and en ~= nil then
    if done then
      en.state = "present"
      en.fails, en.cuts = 0, 0
      if type(d.detail) == "table" and type(d.detail.unit_number) == "number" then en.unit = d.detail.unit_number end
      add(st.placed, en.name)
      unkeep(id, { [inv.qkey(en.item, en.quality)] = en.count or 1 })
      restored(h, st, p.idx)
      if en.modules ~= nil then
        -- список машин без модулей живёт отдельно: «стоп» и отступление его не обнуляют
        st.mods_due = st.mods_due or {}
        st.mods_due[p.idx] = true
        st.inserts[#st.inserts + 1] = p.idx
      end
    elseif d.code == "no_items" then
      add(st.missing, inv.qkey(en.item, en.quality), en.count)
    elseif CANCEL[d.code] then
      on_cut(id, st, p, en)
    else
      en.fails = en.fails + 1
      add(st.failed, en.name)
    end
  elseif p.kind == "insert" and en ~= nil then
    -- модули: снятую отступлением или «стоп» задачу — заново, иначе не встало — постройка в reset
    local left = done and type(d.detail) == "table" and d.detail.left or nil
    if done then unkeep(id, p.items) end
    if not done and CANCEL[d.code] and (fleeing(id) or jobs.held(id) ~= nil) then
      -- снято отступлением или «стоп»: машина остаётся в mods_due, модули положатся потом
      st.inserts = st.inserts or {}
      st.inserts[#st.inserts + 1] = p.idx
    elseif not done or (type(left) == "table" and next(left) ~= nil) then
      mark_reset(st, p.idx, "modules")
      if st.mods_due ~= nil then st.mods_due[p.idx] = nil end
    elseif st.mods_due ~= nil then
      -- эта задача положила своё качество; машина готова, когда других задач по ней нет
      local other = false
      for _, q in ipairs(st.pending or {}) do
        if q.kind == "insert" and q.idx == p.idx then other = true end
      end
      if not other then st.mods_due[p.idx] = nil end
    end
  end
end

--- Разобрать итоги своих задач из буфера событий; задача пропала без события (буфер переполнился) —
--- итог по миру.
--- dead — тело погибло: его задачи уже не закончатся, судим по тому, стоит ли постройка.
local function collect(id, h, st, dead)
  local pending = st.pending
  if pending[1] == nil then
    st.cursor = events.last_seq()
    return
  end
  local since = st.cursor or 0
  for _ = 1, 8 do
    local list, seq = events.query(since, id, M.SCAN)
    for _, ev in ipairs(list) do
      if (ev.kind == "job_done" or ev.kind == "job_failed") and type(ev.data) == "table" then
        for i, p in ipairs(pending) do
          if p.job == ev.data.job then
            table.remove(pending, i)
            on_result(id, h, st, p, ev)
            break
          end
        end
      end
    end
    since = seq
    if #list < M.SCAN then break end
  end
  st.cursor = since
  for i = #pending, 1, -1 do
    local p = pending[i]
    if dead or not job_pending(id, p.job) then
      table.remove(pending, i)
      local en = p.idx and st.list[p.idx] or nil
      if en ~= nil and (p.kind == "take" or p.kind == "place") then
        local here = entity_of(h, en) ~= nil
        local ok = (p.kind == "take") ~= here
        on_result(id, h, st, p, { kind = ok and "job_done" or "job_failed",
          data = { job = p.job, code = ok and nil or "unknown", detail = { removed = ok and 1 or 0 } } })
      end
    end
  end
end

-- ------------------------------------------------------------------ возврат к делу

local function resumed(id, made, reason, dropped)
  events.emit(id, "reflex_resumed", { type = "evacuate", jobs = made, reason = reason, dropped = or_nil(dropped) },
    { loud = true })
end

--- Снимок забыт, а разобранное этим телом ещё в карманах (или в трупе): сказать громко, что не вернётся.
local function drop(id, st, off)
  unkeep(id, nil)
  local left, in_corpse = count_state(st, "taken"), count_state(st, "in_corpse")
  if next(left) == nil and next(in_corpse) == nil then return end
  events.emit(id, "evacuate_restored", { placed = {}, missing = {}, left = left, in_corpse = or_nil(in_corpse),
    reason = "dropped", off = off }, { loud = true })
end

--- Охрану сняли кнопкой хозяина, а возврат кончился: evacuate уходит из набора тела.
local function remove_self(id)
  local set = type(storage.reflexes) == "table" and storage.reflexes[id] or nil
  if type(set) == "table" then
    local out = {}
    for _, r in ipairs(set) do
      if r.type ~= "evacuate" then out[#out + 1] = r end
    end
    storage.reflexes[id] = out
  end
  all()[id] = nil
end

local function finish_return(id, h, st, tick, told)
  local saved, dropped = st.saved, st.dropped
  local off = st.remove_after
  st.phase = "watch"
  st.saved, st.dropped, st.quiet, st.todo, st.pending, st.inserts = nil, nil, nil, nil, {}, nil
  st.placed, st.missing, st.failed, st.reset, st.reset_why, st.reset_idx = nil, nil, nil, nil, nil, nil
  st.quality, st.going_on, st.rewire, st.mods_due = nil, nil, nil, nil
  st.owner_stopped, st.wait_told, st.dead = nil, nil, nil
  unkeep(id, nil) -- что не встало, больше не ждёт возврата
  for _, en in ipairs(st.list) do
    -- следующий набег — новая попытка для всего, что стоит
    if en.state == "present" then en.fails, en.cuts, en.kept, en.skips, en.skip_until = 0, 0, nil, nil, nil end
  end
  if off then
    if not told then drop(id, st, true) end
    remove_self(id)
  end
  if saved == nil or saved[1] == nil then
    if dropped ~= nil and dropped[1] ~= nil then resumed(id, {}, "progress_unknown", dropped) end
    return
  end
  if not idle(id) then return end -- агент уже решил сам
  if jobs.held(id) ~= nil then return resumed(id, {}, "owner_hold", dropped) end
  local made = {}
  for _, t in ipairs(saved) do
    local ok, res = pcall(jobs.op_act, { ["do"] = t["do"], args = t.args, replace = false },
      flee.resume_ctx(t, { helper_id = id, request_id = M.RESUME_REQ, entity = h, tick = tick }))
    if ok then made[#made + 1] = { job = res.job, ["do"] = t["do"] } end
  end
  resumed(id, made, made[1] == nil and "rejected" or nil, dropped)
end

--- Задачи тела для возврата (flee.pending_jobs → список, и что молча не вернуть — dropped).
local function save_jobs(id, st)
  st.saved = st.saved or {}
  local list, dropped = flee.pending_jobs(id)
  for _, t in ipairs(list or {}) do
    if #st.saved >= M.RESUME_MAX then break end
    st.saved[#st.saved + 1] = t
  end
  if type(dropped) == "table" and dropped[1] ~= nil then
    st.dropped = st.dropped or {}
    for _, x in ipairs(dropped) do st.dropped[#st.dropped + 1] = x end
  end
end

--- Дело, которое ждёт возврата после отступления flee: теперь его вернёт эвакуация (flee его
--- бросит, как только тело займётся разбором).
local function take_flee_resume(id, st)
  local fs = C.state(id)
  local r = fs and fs.resume
  if r == nil then return end
  fs.resume = nil
  local out = {}
  for _, t in ipairs(r.tasks or {}) do
    if #out < M.RESUME_MAX then out[#out + 1] = t end
  end
  for _, t in ipairs(st.saved or {}) do
    if #out < M.RESUME_MAX then out[#out + 1] = t end
  end
  st.saved = out
  -- что flee молча не вернул бы (прогресс неизвестен), — в dropped эвакуации, агенту
  if type(r.dropped) == "table" and r.dropped[1] ~= nil then
    st.dropped = st.dropped or {}
    for _, x in ipairs(r.dropped) do st.dropped[#st.dropped + 1] = x end
  end
end

-- ------------------------------------------------------------------ эвакуация

local function start_retreat(id, h, st, p, threat, tick)
  local fp = { to = "away", distance = M.RETREAT, radius = p.threat_radius }
  for _, c in ipairs(flee.retreat_candidates(h, fp, threat)) do
    local spot = flee.usable_spot(id, h, c)
    if spot ~= nil then
      save_jobs(id, st) -- поставленное агентом за время разбора вернётся вместе с остальным
      local ok, res = act(id, h, tick, "walk", { to = spot, radius = M.GOAL_RADIUS }, true, true)
      if ok then
        st.pending = { { job = res.job, kind = "walk" } }
        st.cursor = events.last_seq()
        st.phase = "retreat"
        return
      end
    end
  end
  st.phase = "away"
end

local function health(h)
  local ok, v = pcall(function() return h.get_health_ratio() end)
  if ok and type(v) == "number" then return v end
  return nil
end

--- Тело ранено во время разбора: ниже HURT (начало было ниже — на 10 % ниже начала).
local function hurt(h, st)
  local v = health(h)
  if v == nil then return false end
  return v < math.min(M.HURT, (st.hp0 or 1) - 0.1)
end

local function finish_evac(id, h, st, p, tick, reason)
  if reason == "threatened" or reason == "hurt" then
    -- начатый разбор снимается: эти постройки тоже остаются стоять (left)
    st.todo = st.todo or {}
    for _, q in ipairs(st.pending or {}) do
      if q.kind == "take" and q.idx ~= nil then st.todo[#st.todo + 1] = q.idx end
    end
  end
  cancel_pending(id, h, st)
  if reason == nil and (st.danger_left or 0) > 0 and next(st.taken or {}) == nil then
    reason = "threatened" -- враги у всех построек: тело к ним не пошло
  end
  if reason == "threatened" or reason == "hurt" then
    -- что не успели разобрать, в этот набег больше не трогаем
    for _, idx in ipairs(st.todo or {}) do
      local en = st.list[idx]
      if en.state == "present" then
        en.fails = M.MAX_FAILS
        add(st.left, en.name)
      end
    end
  end
  st.danger_left = nil
  events.emit(id, "evacuated", {
    taken = st.taken, lost = st.lost, left = or_nil(st.left), kept = or_nil(st.kept), reason = reason,
  }, { loud = true })
  st.todo = nil
  st.quiet = nil
  if reason == "cancelled" then
    st.saved = nil -- задачи снял агент: что дальше, решает он
    st.phase = "away"
    return
  end
  if reason ~= nil and reason ~= "threatened" and reason ~= "hurt" then
    st.phase = "away" -- «стоп» хозяина держит тело на месте; охрану сняли
    st.owner_stopped = reason == "owner_stop" or nil
    return
  end
  if fleeing(id) then
    st.phase = "away" -- flee уже уводит тело
    return
  end
  local threat = find_threat(id, h, st, p, tick)
  if threat ~= nil then return start_retreat(id, h, st, p, threat, tick) end
  st.phase = "away"
end

local function pump_evac(id, h, st, p, tick)
  st.todo, st.pending = st.todo or {}, st.pending or {}
  st.taken, st.lost, st.left, st.kept = st.taken or {}, st.lost or {}, st.left or {}, st.kept or {}
  collect(id, h, st)
  -- хозяин снял охрану: дальше не разбирать, разобранное вернуть, когда станет тихо
  if st.remove_after and st.aborted == nil then st.aborted = "unguarded" end
  -- ранен: не ждать flee, отходить сейчас
  if st.aborted == nil and not fleeing(id) and hurt(h, st) then st.aborted = "hurt" end
  if st.aborted ~= nil then
    local reason = st.aborted
    st.aborted = nil
    return finish_evac(id, h, st, p, tick, reason)
  end
  if fleeing(id) then return end
  local todo, later = st.todo, {}
  local order = name_order(p)
  while #st.pending < M.BATCH and todo[1] ~= nil do
    local idx = table.remove(todo, 1)
    local en = st.list[idx]
    if en.skip_until ~= nil and tick < en.skip_until then
      later[#later + 1] = idx
    else
      local e = entity_of(h, en)
      if e == nil then
        gone(id, st, en)
      elseif danger_at(id, h, en.pos, tick) then
        -- у постройки враг: не лезть к нему, попробовать позже
        en.skips = (en.skips or 0) + 1
        if en.skips >= M.MAX_SKIPS then
          en.fails = M.MAX_FAILS
          add(st.left, en.name)
          st.danger_left = (st.danger_left or 0) + 1
        else
          en.skip_until = tick + M.SKIP_TICKS
          later[#later + 1] = idx
        end
      else
        update(en, e, order) -- настройки и провода — какие есть сейчас, а не при включении
        local ok, res = act(id, h, tick, "deconstruct",
          { target = { unit_number = e.unit_number, pos = util.pos(e.position) } }, st.first, true)
        if not ok then
          table.insert(todo, 1, idx) -- очередь полна: дольём на следующей проверке
          break
        end
        st.first = false
        st.pending[#st.pending + 1] = { job = res.job, idx = idx, kind = "take" }
      end
    end
  end
  for _, idx in ipairs(later) do todo[#todo + 1] = idx end
  if todo[1] == nil and st.pending[1] == nil then finish_evac(id, h, st, p, tick, nil) end
end

--- Очередь разбора: по ценности, внутри одной ценности — цепочкой от ближней к ближней (от тела).
local function order_path(h, st, todo)
  table.sort(todo, function(a, b)
    local x, y = st.list[a], st.list[b]
    if x.rank ~= y.rank then return x.rank < y.rank end
    return a < b
  end)
  local out, cur = {}, util.xy(h.position)
  local i = 1
  while i <= #todo do
    local rank = st.list[todo[i]].rank
    local group = {}
    while i <= #todo and st.list[todo[i]].rank == rank do
      group[#group + 1] = todo[i]
      i = i + 1
    end
    if #group > M.PATH_MAX then
      local from = cur
      table.sort(group, function(a, b)
        local da, db = util.dist(from, st.list[a].pos), util.dist(from, st.list[b].pos)
        if da ~= db then return da < db end
        return a < b
      end)
      for _, idx in ipairs(group) do out[#out + 1] = idx end
      cur = st.list[group[#group]].pos
    else
      local used = {}
      for _ = 1, #group do
        local best, bd
        for k, idx in ipairs(group) do
          if not used[k] then
            local d = util.dist(cur, st.list[idx].pos)
            if bd == nil or d < bd then best, bd = k, d end
          end
        end
        used[best] = true
        out[#out + 1] = group[best]
        cur = st.list[group[best]].pos
      end
    end
  end
  return out
end

local function start_evac(id, h, st, p, threat, tick)
  if st.saved == nil then save_jobs(id, st) end -- до замены очереди разбором
  take_flee_resume(id, st)
  refresh(id, h, st, p) -- новые постройки и свежие настройки: база могла измениться после включения
  st.taken, st.lost, st.left, st.kept = {}, {}, {}, {}
  st.danger_left, st.wait_told = nil, nil
  local todo = {}
  for i, en in ipairs(st.list) do
    en.kept, en.skips, en.skip_until = nil, nil, nil
    if en.state == "other" then
      -- её взял другой помощник; вернул — она снова наша забота
      local e = standing(h, en)
      if e ~= nil then
        en.state, en.unit, en.fails, en.cuts = "present", e.unit_number, 0, 0
      end
    end
    if en.state == "present" and en.fails < M.MAX_FAILS then
      local e = entity_of(h, en)
      -- разрешения хозяина могли смениться после включения; сундук с содержимым забьёт карманы,
      -- жидкость при разборе пропадёт
      if e ~= nil and dig_denied(e) then
        en.kept = "denied"
      elseif e ~= nil and has_contents(e) then
        en.kept = "contents"
      elseif e ~= nil and has_fluid(e) then
        en.kept = "fluid"
      end
      if en.kept ~= nil then add(st.kept, en.name) else todo[#todo + 1] = i end
    end
  end
  st.phase = "evac"
  st.threat = { name = threat.name, pos = { x = threat.pos.x, y = threat.pos.y } }
  st.todo, st.pending, st.inserts = order_path(h, st, todo), {}, nil
  st.first = idle(id) == false -- очередь тела снимается первой же задачей разбора
  st.cursor = events.last_seq()
  st.quiet = nil
  st.hp0 = health(h)
  events.emit(id, "evacuate_started", {
    area = util.plain(st.box),
    threat = { name = threat.name, pos = util.pos(threat.pos), dist = util.round1(threat.dist) },
  }, { loud = true })
  pump_evac(id, h, st, p, tick)
end

-- ------------------------------------------------------------------ возврат построек

local function sorted_why(map)
  if map == nil or next(map) == nil then return nil end
  return util.plain(map)
end

local function finish_restore(id, h, st, tick, reason)
  rewire(h, st) -- поставленные стоят при любом итоге: их провода — тоже
  events.emit(id, "evacuate_restored", {
    placed = st.placed, missing = st.missing, failed = or_nil(st.failed),
    left = or_nil(count_state(st, "taken")), in_corpse = or_nil(count_state(st, "in_corpse")),
    reset = or_nil(st.reset), reset_why = sorted_why(st.reset_why),
    off = st.remove_after and true or nil, reason = reason,
  }, { loud = true })
  finish_return(id, h, st, tick, true)
end

local function same_map(a, b)
  for k, v in pairs(a or {}) do
    if (b or {})[k] ~= v then return false end
  end
  for k in pairs(b or {}) do
    if (a or {})[k] == nil then return false end
  end
  return true
end

-- ------------------------------------------------------------------ возврат ждёт

M.WAIT_TEXT = {
  owner_hold = "Держу в карманах %d построек с охраняемого места. Скажи «продолжай» — поставлю их обратно.",
  build_denied = "Держу в карманах %d построек с охраняемого места: стройка запрещена в настройках мода."
    .. " Разреши её — поставлю обратно.",
  dead = "%d построек с охраняемого места остались в моём трупе. Подберу его — поставлю их обратно.",
}

--- Сколько построек ждёт возврата (в карманах и в трупе) и их предметы.
local function held_items(st)
  local n, n_corpse, items = 0, 0, {}
  for _, en in ipairs(st.list or {}) do
    if en.state == "taken" or en.state == "in_corpse" then
      n = n + 1
      if en.state == "in_corpse" then n_corpse = n_corpse + 1 end
      add(items, inv.qkey(en.item, en.quality), en.count or 1)
    end
  end
  return n, items, n_corpse
end

--- Почему возврат не начинается (nil — можно): "dead" │ "fleeing" │ "owner_hold" │ "build_denied".
local function wait_reason(id, st, p, tick)
  if st.dead then
    -- труп так и не подобрали, а все напоминания сказаны: вернуть то, что есть в карманах
    local w = st.wait_told
    if w ~= nil and w.n >= 1 + M.WAIT_REPEATS and tick >= w.tick and tick - w.tick >= M.WAIT_EVERY then
      st.dead = nil
    else
      return "dead"
    end
  end
  if fleeing(id) then return "fleeing" end
  if jobs.held(id) ~= nil then return "owner_hold" end
  if p.rebuild and not st.remove_after and perms.get("build") == "deny" then return "build_denied" end
  return nil
end

--- Возврат ждёт: громко и строкой в чат — первый раз, потом раз в WAIT_EVERY, не больше
--- WAIT_REPEATS повторов на одну эвакуацию; нечего возвращать — молча.
local function notify_wait(id, h, st, reason, tick)
  if reason == "fleeing" then return end
  local n, items = held_items(st)
  if n == 0 then return end
  local w = st.wait_told
  if w ~= nil then
    if w.n >= 1 + M.WAIT_REPEATS then return end
    if w.reason == reason and tick >= w.tick and tick - w.tick < M.WAIT_EVERY then return end
  end
  st.wait_told = { reason = reason, tick = tick, n = (w and w.n or 0) + 1 }
  local text = string.format(M.WAIT_TEXT[reason], n)
  local said = pcall(ops.say, { text = text }, { helper_id = id, entity = h })
  events.emit(id, "evacuate_waiting", { reason = reason, held = n, items = or_nil(items), said = said },
    { loud = true })
end

local function start_restore(id, h, st, p, tick)
  if not p.rebuild then return finish_return(id, h, st, tick) end
  local going_on = st.going_on -- возврат после «стоп» хозяина: итог общий
  st.going_on = nil
  st.placed = going_on and st.placed or {}
  st.failed = going_on and st.failed or {}
  if not going_on then st.reset, st.reset_why, st.reset_idx, st.rewire = {}, {}, {}, nil end
  st.phase = "restore"
  st.pending, st.inserts = {}, {}
  st.cursor = events.last_seq()
  if perms.get("build") == "deny" then
    -- сюда — только когда охрану сняли: иначе возврат ждёт разрешения (wait_reason)
    st.todo, st.missing = {}, {}
    return finish_restore(id, h, st, tick, "owner_forbids")
  end
  -- карманы по (имя, качество): ключ inv.qkey
  local have = inv.counts_q(h.get_main_inventory())
  local todo, missing = {}, {}
  local function take(key, n)
    local got = math.min(have[key] or 0, n)
    have[key] = (have[key] or 0) - got
    if got < n then add(missing, key, n - got) end
    return got == n
  end
  for i, en in ipairs(st.list) do
    if (en.state == "taken" or en.state == "other" or en.state == "in_corpse") and standing(h, en) ~= nil then
      -- уже стоит: поставил хозяин или другой помощник; предмет в карманах больше не держится
      if en.state == "taken" then unkeep(id, en_items(en)) end
      en.state = "present"
    end
    if en.state == "taken" and take(inv.qkey(en.item, en.quality), en.count or 1) then
      todo[#todo + 1] = i
      for m, n in pairs(en.modules or {}) do take(m, n) end
    end
  end
  -- машины, что встали раньше без модулей (возврат прервали «стоп» или отступление)
  local due = {}
  for idx in pairs(st.mods_due or {}) do
    local en = st.list[idx]
    if en ~= nil and en.state == "present" then due[#due + 1] = idx else st.mods_due[idx] = nil end
  end
  table.sort(due)
  st.inserts = due
  st.todo = todo
  st.missing = missing
  if next(missing) ~= nil and not same_map(missing, st.missing_told) then
    events.emit(id, "evacuate_missing", { items = util.plain(missing) }, { loud = true })
  end
  st.missing_told = or_nil(util.plain(missing))
end

--- Модули в поставленную машину: только недостающие (что уже внутри — не трогать), по задаче insert
--- на каждое качество, что есть в карманах (нехватка уже в evacuate_missing).
local function queue_modules(id, h, st, tick, idx)
  local en = st.list[idx]
  if en.unit == nil or en.modules == nil then
    if st.mods_due ~= nil then st.mods_due[idx] = nil end
    return
  end
  local inside = {}
  local e = entity_of(h, en)
  if e ~= nil then
    local ok, mi = pcall(function() return e.get_module_inventory() end)
    if ok and mi ~= nil then inside = inv.counts_q(mi) end
  end
  local main = h.get_main_inventory()
  local by_q, need_any = {}, false
  for key, n in pairs(en.modules) do
    local need = n - (inside[key] or 0)
    if need > 0 then
      need_any = true
      local name, q = inv.split_qkey(key)
      local k = math.min(need, inv.count(main, name, q))
      if k > 0 then
        by_q[q] = by_q[q] or {}
        by_q[q][name] = k
      end
    end
  end
  if not need_any or next(by_q) == nil then
    if st.mods_due ~= nil then st.mods_due[idx] = nil end
    return
  end
  for q, items in pairs(by_q) do
    local ok, res = act(id, h, tick, "insert", {
      target = { unit_number = en.unit, pos = util.pos(en.pos) }, items = items,
      quality = q ~= inv.NORMAL and q or nil,
    })
    if ok then
      local keys = {}
      for name, n in pairs(items) do keys[inv.qkey(name, q)] = n end
      st.pending[#st.pending + 1] = { job = res.job, idx = idx, kind = "insert", items = keys }
    else
      mark_reset(st, idx, "modules")
      if st.mods_due ~= nil then st.mods_due[idx] = nil end
    end
  end
end

local function pump_restore(id, h, st, p, tick)
  st.todo, st.inserts = st.todo or {}, st.inserts or {}
  st.placed, st.failed, st.missing = st.placed or {}, st.failed or {}, st.missing or {}
  collect(id, h, st)
  if st.aborted == "owner_stop" then
    -- «стоп» хозяина: возврат ждёт его слова и потом продолжится с того, что осталось
    -- (машины без модулей — в st.mods_due, их список не обнуляется)
    st.aborted = nil
    cancel_pending(id, h, st)
    st.phase, st.todo, st.inserts = "away", nil, nil
    st.quiet = tick - p.return_after_s * 60
    st.going_on = true
    return
  end
  if st.aborted ~= nil then
    local reason = st.aborted
    st.aborted = nil
    cancel_pending(id, h, st)
    return finish_restore(id, h, st, tick, reason)
  end
  local threat = find_threat(id, h, st, p, tick)
  if threat ~= nil then
    cancel_pending(id, h, st)
    rewire(h, st) -- уже поставленные, которые в этот набег не разберут, не остаются без проводов
    if st.remove_after then
      -- охрану сняли: заново не разбирать, вернуть остальное, когда снова станет тихо
      st.phase, st.todo, st.inserts, st.quiet, st.going_on = "away", nil, nil, nil, true
      return
    end
    return start_evac(id, h, st, p, threat, tick)
  end
  if fleeing(id) then return end
  if p.rebuild and perms.get("build") == "deny" then
    -- хозяин запретил стройку посреди возврата: дальше не ставить; охрану сняли — итог, иначе возврат
    -- ждёт разрешения (evacuate_waiting{build_denied}) и потом продолжится с того, что осталось
    cancel_pending(id, h, st)
    if st.remove_after then return finish_restore(id, h, st, tick, "owner_forbids") end
    st.phase, st.todo, st.inserts = "away", nil, nil
    st.quiet = tick - p.return_after_s * 60
    st.going_on = true
    return
  end
  if jobs.held(id) ~= nil then return notify_wait(id, h, st, "owner_hold", tick) end -- возврат при hold ждёт
  while st.inserts[1] ~= nil and #st.pending < M.BATCH do
    queue_modules(id, h, st, tick, table.remove(st.inserts, 1))
  end
  local todo = st.todo
  while #st.pending < M.BATCH and todo[1] ~= nil do
    local idx = table.remove(todo, 1)
    local en = st.list[idx]
    -- постройка хозяина возвращается его: last_user — он, в «свои» помощника она не идёт
    local owner_built = en.origin ~= "own" or nil
    local ok, res = act(id, h, tick, "place", {
      item = en.item, pos = { x = en.pos.x, y = en.pos.y }, direction = en.dir, recipe = en.recipe, type = en.io,
      quality = en.quality ~= inv.NORMAL and en.quality or nil,
      owner_built = owner_built, last_user = owner_built and en.last_user or nil,
    })
    if not ok then
      local code = err.normalize(res)
      if code == "owner_hold" or code == "limit" then
        table.insert(todo, 1, idx) -- подождать: hold снимет хозяин, очередь освободится
        break
      end
      en.fails = en.fails + 1
      add(st.failed, en.name)
    else
      st.pending[#st.pending + 1] = { job = res.job, idx = idx, kind = "place" }
    end
  end
  if todo[1] == nil and st.pending[1] == nil and st.inserts[1] == nil then finish_restore(id, h, st, tick) end
end

-- ------------------------------------------------------------------ раз в 10 тиков

function M.check(id, h, p, tick)
  local st = M.state(id)
  if st == nil or st.key ~= key_of(p) then
    st = snapshot(h, p)
    all()[id] = st
  end
  if h.surface.index ~= st.surface then return end
  st.pending = st.pending or {}
  if not st.blind_seen then
    st.blind_seen = true
    look_blind(id, h, st, tick, true) -- первая проверка после включения
  end
  local phase = st.phase
  if phase == "evac" then return pump_evac(id, h, st, p, tick) end
  if phase == "restore" then return pump_restore(id, h, st, p, tick) end
  if phase == "retreat" then
    collect(id, h, st)
    if st.pending[1] == nil then st.phase, st.quiet = "away", nil end
    return
  end
  if phase == "watch" then
    -- спокойно: смотреть реже (UPS на большой базе)
    if st.looked ~= nil and tick >= st.looked and tick - st.looked < M.WATCH_EVERY then return end
    st.looked = tick
    look_blind(id, h, st, tick, false)
  end
  local threat = find_threat(id, h, st, p, tick)
  if phase == "away" then
    if threat ~= nil then
      st.quiet = nil
      -- разбор снял «стоп» хозяина: пока hold стоит, заново не начинать; охрану сняли — тоже
      local stopped = (st.owner_stopped and jobs.held(id) ~= nil) or st.remove_after
      if has_present(st) and not fleeing(id) and not stopped then start_evac(id, h, st, p, threat, tick) end
      return
    end
    if st.quiet == nil then st.quiet = tick end
    if tick - st.quiet < p.return_after_s * 60 then return end
    local why = wait_reason(id, st, p, tick)
    if why ~= nil then return notify_wait(id, h, st, why, tick) end -- возврат ждёт
    return start_restore(id, h, st, p, tick)
  end
  if threat ~= nil and has_present(st) and not fleeing(id) then start_evac(id, h, st, p, threat, tick) end
end

-- ------------------------------------------------------------------ смерть тела (reflexes/death.lua)

--- Тело погибло: разобранное — в трупе, задачи сняты, возврат ждёт трупа.
function M.on_died(id)
  local st = M.state(id)
  if st == nil or type(st.list) ~= "table" then return end
  local rec = storage.helpers and storage.helpers[id]
  local h = rec and rec.entity
  -- разобранное и поставленное после последней проверки: иначе оно выпало бы из учёта
  if h ~= nil and h.valid then collect(id, h, st, true) end
  local n = 0
  for _, en in ipairs(st.list) do
    if en.state == "taken" then
      en.state = "in_corpse"
      n = n + 1
    end
  end
  local was = st.phase or "watch"
  if h ~= nil and h.valid and was == "restore" then pcall(rewire, h, st) end
  st.pending, st.todo, st.inserts = {}, nil, nil
  st.aborted, st.owner_stopped, st.danger_left = nil, nil, nil
  unkeep(id, nil) -- вещи в трупе, не в карманах: стройке их держать незачем (подбор трупа — снова)
  if was == "evac" then
    events.emit(id, "evacuated", {
      taken = st.taken or {}, lost = st.lost or {}, left = or_nil(st.left), kept = or_nil(st.kept),
      in_corpse = or_nil(count_state(st, "in_corpse")), reason = "dead",
    }, { loud = true })
  end
  if was == "restore" then st.going_on = true end -- итог возврата общий с тем, что уже встало
  if n > 0 then st.dead = true end
  if was ~= "watch" or n > 0 then
    st.phase, st.quiet = "away", nil
  end
end

--- Свой труп подобран (pickup{corpse}): что вернулось в карманы — снова taken, возврат после тишины.
--- info.complete = false — труп не пуст: taken только то, что есть в карманах (по ключу и числу).
function M.on_corpse_taken(id, info)
  local st = M.state(id)
  if st == nil or type(st.list) ~= "table" then return end
  -- вещи из другого своего трупа ещё не взяты: верим не «труп пуст», а карманам
  local complete = type(info) ~= "table" or (info.complete ~= false and not info.more)
  local have
  if not complete then
    local rec = storage.helpers and storage.helpers[id]
    local h = rec and rec.entity
    have = (h ~= nil and h.valid) and inv.counts_q(h.get_main_inventory()) or {}
    for _, en in ipairs(st.list) do
      if en.state == "taken" then
        local k = inv.qkey(en.item, en.quality)
        have[k] = (have[k] or 0) - (en.count or 1)
      end
    end
  end
  local back = 0
  for _, en in ipairs(st.list) do
    if en.state == "in_corpse" then
      local k, n = inv.qkey(en.item, en.quality), en.count or 1
      if complete or (have[k] or 0) >= n then
        if have ~= nil then have[k] = have[k] - n end
        en.state = "taken"
        keep(id, en_items(en))
        back = back + 1
      end
    end
  end
  st.dead = nil
  if back > 0 and (st.phase == nil or st.phase == "watch") then st.phase, st.quiet = "away", nil end
end

if type(death.hooks) == "table" then
  if type(death.hooks.died) == "table" then death.hooks.died.evacuate = function(id) M.on_died(id) end end
  if type(death.hooks.corpse_taken) == "table" then
    death.hooks.corpse_taken.evacuate = function(id, info) M.on_corpse_taken(id, info) end
  end
end

-- ------------------------------------------------------------------ интерфейс модуля

local function validate(v, path)
  if (v.area == nil) == (v.center == nil) then
    err.raise("bad_args", path .. ": exactly one of area, center is required")
  end
  if v.center ~= nil and v.radius == nil then err.raise("bad_args", path .. ".radius: required with center") end
  if v.area ~= nil and v.radius ~= nil then err.raise("bad_args", path .. ".radius: only with center") end
  for i, n in ipairs(v.names or {}) do
    -- неизвестное имя в find_entities_filtered — ошибка движка
    if prototypes.entity[n] == nil then err.raise("bad_args", path .. ".names[" .. i .. "]: unknown entity " .. n) end
  end
  return v
end

local function same(a, b)
  return a ~= nil and b ~= nil and key_of(a) == key_of(b) and a.rebuild == b.rebuild
end

--- Все параметры одинаковы (охрана хозяина: агенту нельзя менять ни одного).
local function same_all(a, b)
  return same(a, b) and a.threat_radius == b.threat_radius and a.return_after_s == b.return_after_s
end

M.OWNER_TEXT = "охрану поставил хозяин — снять может только он"

--- Агент включает охрану только там, где тело: центр области не дальше MAX_DIST (запрос по RCON —
--- ctx.perm_gate; свои вызовы мода и кнопка хозяина — без предела).
local function near_enough(v, ctx)
  local h = ctx and ctx.entity
  if ctx == nil or ctx.perm_gate ~= true or h == nil or not h.valid then return end
  local b = M.box_of(v)
  local c = { x = (b.left_top.x + b.right_bottom.x) / 2, y = (b.left_top.y + b.right_bottom.y) / 2 }
  local d = util.dist(util.xy(h.position), c)
  if d > M.MAX_DIST then
    err.raise("too_far", string.format("evacuate: the area center is %d tiles from the helper (at most %d); walk there first",
      math.floor(d + 0.5), M.MAX_DIST), { distance = util.round1(d), max = M.MAX_DIST })
  end
end

--- Ключи разрешений для этих параметров (без учёта прежних).
local function perm_keys(v, ctx)
  local keys = {}
  if v.rebuild then keys[1] = "perm-build" end
  local h = ctx and ctx.entity
  if h == nil or not h.valid then
    perms.add(keys, "perm-deconstruct-owner")
    return keys
  end
  for _, e in ipairs(scan(h, M.box_of(v), v.names)) do perms.dig_keys(e, keys) end
  return keys
end

M.reflexes = {
  evacuate = {
    once = true, -- одно состояние на помощника (storage.evacuate[helper])
    schema = {
      area = { type = "area", max_side = M.MAX_SIDE },
      center = { type = "pos" },
      radius = { type = "number", min = 1, max = M.MAX_RADIUS },
      names = { type = "list", of = { type = "string", max = 100 }, max = M.MAX_NAMES },
      threat_radius = { type = "number", min = 10, max = 120, default = 40 },
      return_after_s = { type = "int", min = 30, max = 1800, default = 180 },
      rebuild = { type = "bool", default = true },
    },
    validate = validate,
    -- разбор построек снимка и (rebuild) стройка; те же параметры повторно — без вопроса
    perms = function(v, ctx, old)
      if same(v, old) then return {} end
      -- дальняя область: отказ до просмотра её построек (что там стоит, агенту не сообщается)
      if old == nil or key_of(v) ~= key_of(old) then near_enough(v, ctx) end
      return perm_keys(v, ctx)
    end,
    -- набор ещё не записан: отказ оставляет прежний
    guard = function(id, v, old, ctx)
      local changed = v == nil or old == nil or key_of(v) ~= key_of(old)
      local word = ctx ~= nil and ctx.owner_word == true -- кнопка хозяина: это его слово
      -- охрана хозяина: убрать или изменить — только его словом (ctx.owner_word ставит лишь этот модуль)
      if old ~= nil and old.owner == true and not word then
        if v == nil then
          err.raise("owner_forbids", "evacuate: " .. M.OWNER_TEXT
            .. " (кнопкой «Снять охрану» или словом «не охраняй»)", { owner_guard = true })
        elseif not same_all(v, old) then
          err.raise("owner_forbids", "evacuate: " .. M.OWNER_TEXT
            .. "; менять область и параметры тоже нельзя", { owner_guard = true })
        end
      end
      if not word and v ~= nil and (old == nil or not same(v, old)) and jobs.held(id) ~= nil then
        err.raise("owner_hold", "evacuate: the owner said stop; wait for his next word before switching it on or changing it")
      end
      local st = M.state(id)
      -- возврат ждёт разрешения стройки, которое хозяин не даёт: снять или сменить можно (разобранное
      -- остаётся в карманах, evacuate_restored{dropped})
      local stuck = st ~= nil and st.phase == "away" and old ~= nil and old.rebuild == true
        and perms.get("build") == "deny"
      if changed and st ~= nil and st.phase ~= nil and st.phase ~= "watch" and not stuck then
        local n = held_items(st)
        err.raise("bad_args", "evacuate: an evacuation is under way (phase " .. st.phase .. ", " .. n
          .. " buildings in the pockets); keep the same area and names until evacuate_restored")
      end
      if v ~= nil and changed then near_enough(v, ctx) end
      -- набор пишется заново из проверенных значений: метка хозяина переходит на ту же охрану
      if v ~= nil and old ~= nil and old.owner == true then v.owner = true end
    end,
    on_set = function(id, v, old, ctx)
      local st = M.state(id)
      if st ~= nil and old ~= nil and st.key == key_of(v) then return end
      local h = ctx and ctx.entity
      if st ~= nil then
        drop(id, st)
        if h ~= nil and h.valid then cancel_pending(id, h, st) end
      end
      all()[id] = (h ~= nil and h.valid) and snapshot(h, v) or nil
    end,
    on_unset = function(id)
      if reserve.forget_kept ~= nil then pcall(reserve.forget_kept, id) else unkeep(id, nil) end
      local st = M.state(id)
      if st == nil then return end
      drop(id, st)
      local rec = storage.helpers and storage.helpers[id]
      local h = rec and rec.entity
      if h ~= nil and h.valid then cancel_pending(id, h, st) end
      all()[id] = nil
    end,
    check = function(id, entity, params, tick)
      M.check(id, entity, params, tick)
    end,
  },
}

-- ------------------------------------------------------------------ кнопки хозяина (core/panel.lua)

local function evac_of(id)
  for _, r in ipairs(reflexes.get(id) or {}) do
    if r.type == "evacuate" then return r end
  end
  return nil
end

--- Набор тела без evacuate (только поля схем) и прежний evacuate.
local function set_without(id)
  local out, old = {}, nil
  for _, r in ipairs(reflexes.public(reflexes.get(id) or {})) do
    if r.type == "evacuate" then old = r else out[#out + 1] = r end
  end
  return out, old
end

--- Есть ли у тела охрана (evacuate в наборе).
function M.guarding(id)
  return evac_of(id) ~= nil
end

--- Охрану тела поставил хозяин (кнопкой «Охранять здесь»).
function M.owner_guarded(id)
  local r = evac_of(id)
  return r ~= nil and r.owner == true
end

--- «Охранять здесь»: evacuate вокруг center с radius телу id — слово хозяина: «спросить» не нужно,
--- hold не мешает, предела MAX_DIST нет; «нельзя» в настройках мода запрещает. Прочие рефлексы
--- тела и прежние threat_radius, return_after_s, rebuild остаются.
--- → true │ nil, code, text, data.
function M.owner_guard(id, h, center, radius)
  local r = math.floor(tonumber(radius) or M.GUARD_RADIUS)
  if r < M.GUARD_MIN then r = M.GUARD_MIN elseif r > M.GUARD_MAX then r = M.GUARD_MAX end
  local set, old = set_without(id)
  local v = {
    type = "evacuate", center = { x = util.round1(center.x), y = util.round1(center.y) }, radius = r,
    threat_radius = old and old.threat_radius or nil, return_after_s = old and old.return_after_s or nil,
    rebuild = old and old.rebuild,
  }
  if v.rebuild == nil then v.rebuild = true end
  -- большая база: построек больше предела — радиус меньше, пока не влезет (и сказать хозяину какой)
  local asked = r
  local ok, keys
  while true do
    ok, keys = pcall(perm_keys, v, { entity = h })
    if ok then break end
    local code, text, data = err.normalize(keys)
    if code ~= "limit" or r <= M.GUARD_MIN then return nil, code, text, data end
    r = math.max(M.GUARD_MIN, r - M.GUARD_STEP)
    v.radius = r
  end
  for _, k in ipairs(keys) do
    if perms.get(k) == "deny" then
      return nil, "owner_forbids", "запрещено в настройках мода: " .. perms.label(k), { perm = (k:gsub("^perm%-", "")) }
    end
  end
  set[#set + 1] = v
  local ok2, e = pcall(reflexes.op_reflexes, { set = set }, { helper_id = id, entity = h, owner_word = true, tick = game.tick })
  if not ok2 then
    local code, text, data = err.normalize(e)
    return nil, code, text, data
  end
  local now = evac_of(id)
  if now ~= nil then now.owner = true end -- охрана хозяина: агент её не снимет и не изменит
  local st = M.state(id)
  if st ~= nil then
    st.remove_after = nil
    -- слово хозяина: разбор его и своих построек в области разрешён (кроме «нельзя» — оно проверяется
    -- в начале каждой эвакуации)
    st.dig_ok = st.dig_ok or {}
    st.dig_ok["perm-deconstruct-owner"], st.dig_ok["perm-deconstruct-own"] = true, true
  end
  if r < asked then
    pcall(ops.say, { text = string.format(M.SHRUNK_TEXT, r, asked, M.MAX_ENTITIES, M.MAX_TOTAL) },
      { helper_id = id, entity = h })
  end
  return true, nil, nil, { center = v.center, radius = r, asked = asked, shrunk = r < asked or nil }
end

M.SHRUNK_TEXT = "Охраняю область радиусом %d клеток, а не %d: дальше построек больше, чем я унесу"
  .. " (ценных больше %d или всех больше %d)."

--- «Снять охрану» (кнопка или слово хозяина): в спокойной фазе evacuate уходит из набора сразу
--- ("removed", с ним и метка хозяина); идёт эвакуация или постройки ждут возврата — уйдёт после
--- возврата ("later", до того охрана остаётся хозяйской); охраны нет — "none".
--- → результат │ nil, code, text.
function M.owner_unguard(id, h)
  if evac_of(id) == nil then return "none" end
  local st = M.state(id)
  if st ~= nil and st.phase ~= nil and st.phase ~= "watch" then
    st.remove_after = true
    return "later"
  end
  local set = set_without(id)
  local ok, e = pcall(reflexes.op_reflexes, { set = set }, { helper_id = id, entity = h, owner_word = true, tick = game.tick })
  if not ok then
    local code, text = err.normalize(e)
    return nil, code, text
  end
  return "removed"
end

-- ------------------------------------------------------------------ сводка для state

--- Охрана тела для state.evacuate: nil — evacuate нет в наборе, иначе {owner, phase, box, held,
--- in_corpse?, waiting?, blind?, remove_after?}; held — построек в карманах и в трупе, waiting —
--- почему возврат не идёт ("owner_hold" │ "build_denied" │ "fleeing" │ "dead").
function M.summary(id)
  local r = evac_of(id)
  if r == nil then return nil end
  local st = M.state(id)
  local phase = st and st.phase or "watch"
  local held, n_corpse = 0, 0
  if st ~= nil then
    local items
    held, items, n_corpse = held_items(st)
  end
  local waiting
  if st ~= nil and held > 0 and (phase == "away" or phase == "restore") then
    if st.dead then
      waiting = "dead"
    elseif fleeing(id) then
      waiting = "fleeing"
    elseif jobs.held(id) ~= nil then
      waiting = "owner_hold"
    elseif r.rebuild ~= false and perms.get("build") == "deny" then
      waiting = "build_denied"
    end
  end
  return {
    owner = r.owner == true, phase = phase, box = util.plain(st and st.box or M.box_of(r)), held = held,
    in_corpse = n_corpse > 0 and n_corpse or nil, waiting = waiting, blind = st and st.blind or nil,
    remove_after = st and st.remove_after or nil,
  }
end

return M
