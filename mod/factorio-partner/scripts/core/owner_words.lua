-- Слово хозяина: разбор сообщения хозяина в том же тике, без модели. Контракт: docs/EVENTS.md
-- «Слово хозяина».
--
-- Что распознаётся (сообщение целиком — данные, ничего из него не исполняется; сравниваются
-- только слова с таблицей ниже):
--   стоп      — слово из списка настройки `partner-stop-words`. «Стоп», «стой», «stop» — только если
--               все остальные слова сообщения из короткого списка хвостов M.STOP_TAILS («стоп», «стой
--               там», «stop it now»); «стоп, ставь печи» — не стоп, а обычное сообщение агенту.
--               Остальные слова списка — первое или последнее слово (не после «не») сообщения до
--               SHORT_MAX слов (слова-наполнители не считаются). Снять все задачи и ручной крафт,
--               включить hold, ответ «Стою.», громкое owner_stop{kind="stop"}.
--   подойти   — сообщение целиком равно фразе из `partner-come-phrases`: снять задачи и старый hold,
--               поставить follow к хозяину, hold, ответ «Иду.», owner_stop{kind="come"}; follow не
--               встал (хозяина нет на карте, он на другой планете) — честный ответ «Не могу подойти…» и
--               come_failed, hold всё равно стоит и помнит причину в `failed`.
--   статус    — «что делаешь», «чем занят», «что происходит», «статус»: работа не прерывается; мод говорит
--               строку (и кладёт её в player_said.mod_said), только если знает задачу, hold, отступление
--               или охрану; «свободен» не говорит никогда — поручения и пакеты знает сервер, отвечает голос.
--   продолжай — «продолжай», «continue» и т.п. при включённом hold: hold снимается, owner_resume.
--   не охраняй — «не охраняй», «сними охрану», «хватит охранять», «stop guarding», «unguard» и т.п.:
--               снять охрану (рефлекс evacuate) как кнопкой «Снять охрану» (reflexes/evacuate.lua
--               owner_unguard): адресату — его охрану, без имени — всем телам с охраной хозяина.
-- Адрес: имя помощника в начале или конце сообщения («Claude2, стоп») — только он; без имени — все
-- живые помощники. Имя — как в подписи (nameplate.display_name): у h1 это «Claude», у остальных
-- «Claude h2»; принимаются «claude2», «claude h2», «claudeh2», «h2». Имя и сообщение приводятся к
-- словам одинаково (M.tokens): регистр, пробелы и знаки препинания («Mr. Bot») не важны.
-- Сообщения не хозяина сюда не попадают вовсе (вызывает events.on_console_chat только для хозяина).
--
-- hold: storage.owner_hold[id] = {kind="stop"|"come", tick, seq, named, by="chat"|"panel", job?, failed?}.
-- named — слово сказано этому телу по имени («Claude2, стоп»); job — задача follow после «иди ко мне»;
-- failed — код, если follow не встал или оборвался. Hold ставится и мёртвым телам. Пока он есть, `act`
-- отвечает owner_hold (jobs.op_act) запросам агента и рефлексам, кроме самого отступления flee; возврат
-- к делу после отступления не делается. Проверка для рефлексов — jobs.held(id).
-- Снимается словом «продолжай», кнопкой окна «Продолжайте» (сам мод) или операцией
-- owner_hold{release=true, seq} с номером нового сообщения хозяина, которое мод не разобрал как слово
-- (правила — у M.op_owner_hold). Любое снятие отменяет и задачу follow, поставленную «иди ко мне».
-- Смерть помощника hold не снимает: он переживает возрождение; сам hold снимается только у убранного.
local util = require("scripts.core.util")
local err = require("scripts.core.err")
local schema = require("scripts.core.schema")
local events = require("scripts.core.events")
local registry = require("scripts.core.registry")
local jobs = require("scripts.core.jobs")
local nameplate = require("scripts.core.nameplate")
local ops = require("scripts.core.ops")
local bgcraft = require("scripts.core.bgcraft")
local owner = require("scripts.core.owner")
local evacuate = require("scripts.reflexes.evacuate")
local follow = require("scripts.actions.follow")

local M = {}
M.name = "owner_words"

M.SETTING_ENABLED = "partner-owner-words"
M.SETTING_STOP = "partner-stop-words"
M.SETTING_COME = "partner-come-phrases"
M.DEFAULT_STOP = "стоп,стой,остановись,отмена,stop"
M.DEFAULT_COME = "иди сюда,ко мне,иди ко мне,come,come here"
M.COME_DURATION_S = 600   -- follow после «иди сюда»
M.COME_DISTANCE = 3
M.STRONG_STOP = { ["стоп"] = true, ["стой"] = true, ["stop"] = true }
-- слова, которые могут стоять рядом с «стоп»/«стой»/«stop», не делая из сообщения поручение
-- (сравнение после M.tokens: нижний регистр, ё -> е)
M.STOP_TAILS = {
  ["все"] = true, ["там"] = true, ["тут"] = true, ["сейчас"] = true, ["быстро"] = true, ["быстрее"] = true,
  ["немедленно"] = true, ["срочно"] = true, ["пожалуйста"] = true, ["плиз"] = true, ["ну"] = true,
  ["же"] = true, ["эй"] = true, ["ладно"] = true, ["так"] = true, ["уже"] = true, ["ты"] = true,
  ["it"] = true, ["now"] = true, ["right"] = true, ["please"] = true, ["hey"] = true, ["ok"] = true,
  ["okay"] = true, ["there"] = true, ["all"] = true,
}
M.SHORT_MAX = 3           -- остальные стоп-слова: сообщение не длиннее стольких слов
M.CRAFT_CANCEL_MAX = 200  -- сколько раз за «стоп» снимать запись очереди ручного крафта
M.ADDRESS_SPAN = 4        -- имя помощника — не больше стольких слов подряд

local STATUS_PHRASES = {
  { "что", "делаешь" }, { "чем", "занят" }, { "чем", "занята" }, { "что", "происходит" },
  { "статус" }, { "status" }, { "what", "doing" }, { "what", "happening" },
}
local RESUME_PHRASES = {
  { "продолжай" }, { "продолжи" }, { "продолжай", "работу" }, { "продолжай", "работать" },
  { "работай" }, { "давай", "дальше" }, { "continue" }, { "resume" }, { "carry", "on" }, { "go", "on" },
}
local UNGUARD_PHRASES = {
  { "не", "охраняй" }, { "не", "охраняйте" }, { "сними", "охрану" }, { "снимите", "охрану" },
  { "снять", "охрану" }, { "хватит", "охранять" }, { "перестань", "охранять" }, { "не", "надо", "охранять" },
  { "stop", "guarding" }, { "unguard" }, { "dont", "guard" }, { "don't", "guard" },
}
-- слова-наполнители: выбрасываются перед точным сравнением со статусом, «подойти», «продолжай»
local FILLERS = {
  ["ты"] = true, ["сейчас"] = true, ["там"] = true, ["вообще"] = true, ["ну"] = true, ["а"] = true,
  ["же"] = true, ["эй"] = true, ["hey"] = true, ["пожалуйста"] = true, ["плиз"] = true,
  ["please"] = true, ["быстро"] = true, ["быстрее"] = true, ["скорее"] = true, ["are"] = true,
  ["you"] = true, ["is"] = true, ["the"] = true, ["now"] = true, ["right"] = true,
}
local NEGATIONS = {
  ["не"] = true, ["no"] = true, ["not"] = true, ["don"] = true, ["dont"] = true, ["don't"] = true,
  ["без"] = true, ["ни"] = true, ["нельзя"] = true, ["never"] = true,
}

-- ------------------------------------------------------------------ текст

--- Нижний регистр с русскими буквами (string.lower их не трогает), ё -> е.
function M.lower(s)
  s = s:lower()
  s = s:gsub("\208\129", "\209\145")                      -- Ё -> ё
  s = s:gsub("\208([\144-\159])", function(c) return "\208" .. string.char(c:byte() + 32) end)
  s = s:gsub("\208([\160-\175])", function(c) return "\209" .. string.char(c:byte() - 32) end)
  s = s:gsub("\209\145", "\208\181")                      -- ё -> е
  return s
end

--- Слова сообщения: rich-text теги и знаки препинания выброшены, дефис и апостроф внутри слова
--- остаются («стоп-кран» — одно слово и стоп-словом не считается).
function M.tokens(text)
  local s = M.lower(util.one_line(text or ""))
  s = s:gsub("%[[^%]]*%]", " ")
  for _, mark in ipairs({ "\226\128\148", "\226\128\147", "\226\128\166", "\194\171", "\194\187", "\226\128\156", "\226\128\157" }) do
    s = s:gsub(mark, " ")
  end
  s = s:gsub("[%s,%.!%?;:\"%(%)%[%]{}<>~%*/\\|=]", " ")
  local out = {}
  for w in s:gmatch("%S+") do
    w = w:gsub("^[%-']+", ""):gsub("[%-']+$", "")
    if w ~= "" then out[#out + 1] = w end
  end
  return out
end

local function phrases_from(setting, default)
  local s = settings and settings.global and settings.global[setting]
  local v = s and s.value
  if type(v) ~= "string" or v:match("^%s*$") then v = default end
  local out = {}
  for item in v:gmatch("[^,]+") do
    local t = M.tokens(item)
    if #t > 0 then out[#out + 1] = t end
  end
  return out
end

local function enabled()
  local s = settings and settings.global and settings.global[M.SETTING_ENABLED]
  return not (s and s.value == false)
end

local function without_fillers(tokens)
  local out = {}
  for _, w in ipairs(tokens) do
    if not FILLERS[w] then out[#out + 1] = w end
  end
  return out
end

local function equal(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

local function any_equal(tokens, list)
  for _, ph in ipairs(list) do
    if equal(tokens, ph) then return true end
  end
  return false
end

local function prefix_matches(tokens, ph)
  if #tokens < #ph then return false end
  for i = 1, #ph do if tokens[i] ~= ph[i] then return false end end
  return true
end

local function suffix_matches(tokens, ph)
  if #tokens < #ph then return false end
  local off = #tokens - #ph
  for i = 1, #ph do if tokens[off + i] ~= ph[i] then return false end end
  return true
end

-- ------------------------------------------------------------------ адрес

--- Имя, сжатое так же, как слова сообщения: слова M.tokens подряд без пробелов («Mr. Bot» -> «mrbot»).
function M.squash(name)
  return table.concat(M.tokens(name))
end

--- Сжатые имена помощника, которыми к нему можно обратиться.
local function aliases(id)
  local base = M.squash(nameplate.display_name("h1"))
  local n = id:match("^h(%d+)$")
  local out = { [id] = true }
  if id == "h1" and base ~= "" then out[base] = true end
  if n and base ~= "" then
    out[base .. n] = true
    out[base .. "h" .. n] = true
  end
  local own = M.squash(nameplate.display_name(id))
  if own ~= "" then out[own] = true end
  return out
end

--- Снять с начала и конца слов обращения к живым помощникам. Возвращает остаток слов и набор id
--- (пустой — имени не было).
local function strip_addresses(tokens, ids)
  local alias_of = {}
  for _, id in ipairs(ids) do
    for a in pairs(aliases(id)) do alias_of[a] = alias_of[a] or id end
  end
  local named = {}
  local function take(from_start)
    for k = math.min(M.ADDRESS_SPAN, #tokens - 1), 1, -1 do
      local parts = {}
      for i = 1, k do parts[i] = tokens[from_start and i or (#tokens - k + i)] end
      local id = alias_of[table.concat(parts)]
      if id ~= nil then
        named[id] = true
        local rest = {}
        for i = 1, #tokens do
          local inside = from_start and i <= k or (not from_start and i > #tokens - k)
          if not inside then rest[#rest + 1] = tokens[i] end
        end
        tokens = rest
        return true
      end
    end
    return false
  end
  while take(true) do end
  while take(false) do end
  return tokens, named
end

-- ------------------------------------------------------------------ разбор

--- Слова tokens[from..to] — только хвосты и наполнители (пусто — тоже можно).
local function only_tails(tokens, from, to)
  for i = from, to do
    local w = tokens[i]
    if not (M.STOP_TAILS[w] or FILLERS[w]) then return false end
  end
  return true
end

--- Что за слово: "stop" | "come" | "status" | "resume" | "unguard" | nil. tokens — после снятия адреса.
function M.classify(tokens)
  if #tokens == 0 then return nil end
  local bare = without_fillers(tokens)
  if any_equal(bare, phrases_from(M.SETTING_COME, M.DEFAULT_COME)) then return "come" end
  if any_equal(bare, STATUS_PHRASES) then return "status" end
  if any_equal(bare, RESUME_PHRASES) then return "resume" end
  if any_equal(bare, UNGUARD_PHRASES) then return "unguard" end
  -- стоп — только без поручения рядом: «stop mining and build furnaces» — новое поручение агенту
  local stops = phrases_from(M.SETTING_STOP, M.DEFAULT_STOP)
  local strong = {}
  for _, ph in ipairs(stops) do
    if #ph == 1 and M.STRONG_STOP[ph[1]] then strong[ph[1]] = true end
  end
  local seen, other = false, false
  for _, w in ipairs(tokens) do
    if strong[w] then seen = true elseif not M.STOP_TAILS[w] then other = true end
  end
  if seen and not other then return "stop" end
  for _, ph in ipairs(stops) do
    if not (#ph == 1 and strong[ph[1]]) and #bare <= M.SHORT_MAX then
      -- остаток фразы только из слов-хвостов: «отмена, ставь печи» — поручение, а не стоп
      if prefix_matches(tokens, ph) and only_tails(tokens, #ph + 1, #tokens) then return "stop" end
      if suffix_matches(tokens, ph) and only_tails(tokens, 1, #tokens - #ph) then
        local before = tokens[#tokens - #ph]
        if before == nil or not NEGATIONS[before] then return "stop" end
      end
    end
  end
  return nil
end

-- ------------------------------------------------------------------ hold

local function holds()
  storage.owner_hold = storage.owner_hold or {}
  return storage.owner_hold
end

function M.hold_of(id)
  return holds()[id]
end

--- Не убранные помощники (живые и мёртвые): слово хозяина слышат и мёртвые, hold переживает возрождение.
local function listed_ids()
  local out = {}
  for _, id in ipairs(registry.ids()) do
    local rec = registry.get(id)
    if rec ~= nil and rec.state ~= "removed" then out[#out + 1] = id end
  end
  return out
end

local function set_hold(id, kind, seq, named, by)
  holds()[id] = { kind = kind, tick = game.tick, seq = seq, named = named and true or false, by = by or "chat" }
  return holds()[id]
end

--- Снять hold и отменить задачу follow, поставленную словом «иди ко мне» (если она ещё идёт).
--- Hold снимается до отмены: оборвавшийся из-за отмены follow не считается провалом «иди ко мне».
local function release_hold(id, entity)
  local hold = holds()[id]
  if hold == nil then return false end
  holds()[id] = nil
  if hold.kind == "come" and hold.job ~= nil then
    pcall(jobs.op_cancel, { job = hold.job }, { helper_id = id, entity = entity })
  end
  return true
end
M.release = release_hold

-- ------------------------------------------------------------------ тексты

local ACTION_RU = {
  walk = "иду", approach = "подхожу", follow = "иду рядом", mine = "добываю", craft = "кручу крафт",
  insert = "кладу в ящик", extract = "беру из ящика", collect = "собираю", pickup = "подбираю",
  place = "ставлю", rotate = "поворачиваю", set_recipe = "меняю рецепт", build_blueprint = "строю по чертежу",
  build_ghosts = "строю по призракам", build_layout = "строю блок", deconstruct = "разбираю",
  plan_mining = "размечаю добычу", plan_belt = "прокладываю ленту", wait = "жду", get_items = "достаю предметы",
  plan = "выполняю план", connect_entities = "соединяю постройки", equip = "одеваюсь",
  armor_grid = "меняю модули брони",
}

-- причины, которые хозяин видит в чате (никаких кодов)
local REASON_RU = {
  owner_no_body = "тебя нет на карте", no_player = "тебя нет на карте",
  other_surface = "ты на другой планете", not_reachable = "ты на другой планете",
  no_path = "не нахожу дорогу", path_failed = "не нахожу дорогу", dead = "я сейчас не в игре",
  stuck = "застрял по дороге",
}
local function reason_ru(code)
  return REASON_RU[code] or "не получилось"
end

-- код ошибки follow -> причина come_failed (остальное — как есть)
local COME_REASON = {
  no_player = "owner_no_body", not_reachable = "other_surface", path_failed = "no_path", no_helper = "dead",
}

local PHASE_RU = {
  watch = "Охраняю область.",
  evac = "Прячу постройки от врагов.",
  retreat = "Отхожу от врагов, постройки у меня в карманах.",
  restore = "Ставлю постройки обратно.",
}
local WAITING_RU = {
  owner_hold = "Жду твоего слова.", build_denied = "Строить запрещено в настройках мода.",
  fleeing = "Сначала уйду от врагов.", dead = "Сначала вернусь после смерти.",
}

--- evacuate.summary(id) или nil (охраны нет или модуль её не отдаёт).
local function evac_summary(id)
  local ok, sum = pcall(evacuate.summary, id)
  if ok and type(sum) == "table" then return sum end
  return nil
end

local function evac_text(sum)
  local t
  if sum.phase == "away" then
    t = "Держу постройки в карманах"
    if type(sum.held) == "number" and sum.held > 0 then t = t .. " (" .. math.floor(sum.held) .. ")" end
    t = t .. ", жду возврата."
  else
    t = PHASE_RU[sum.phase] or "Охраняю область."
  end
  if sum.waiting ~= nil and WAITING_RU[sum.waiting] then t = t .. " " .. WAITING_RU[sum.waiting] end
  if sum.blind then t = t .. " Часть области мне не видна." end
  return t
end

local function say(id, entity, text)
  pcall(ops.say, { text = text }, { helper_id = id, entity = entity })
end

--- Сказать в чат от первого тела списка, у которого есть тело, иначе от первого (мёртвый говорит тоже).
local function speak(ids, text)
  if text == nil or text == "" or #ids == 0 then return end
  for _, id in ipairs(ids) do
    local _, e = registry.alive(id)
    if e ~= nil then say(id, e, text) return end
  end
  say(ids[1], nil, text)
end

local function names_of(ids)
  local out = {}
  for i, id in ipairs(ids) do out[i] = nameplate.display_name(id) end
  return table.concat(out, ", ")
end

--- Ответ на «что делаешь»: только то, что знает мод (задача тела, hold, отступление, охрана).
--- Поручений и пакетов сервера мод не знает, поэтому «свободен» не говорит никогда: nil — сказать нечего.
function M.status_text(id)
  local hold = holds()[id]
  local t = jobs.active(id)
  local queued = jobs.queue_len(id)
  local parts = {}
  local own_follow = t ~= nil and t.req == "owner_words"
  if hold ~= nil then
    if hold.kind == "stop" then
      parts[#parts + 1] = "Стою по твоему слову."
    elseif hold.failed ~= nil then
      parts[#parts + 1] = "Не смог подойти (" .. reason_ru(hold.failed) .. "), стою."
    elseif own_follow then
      parts[#parts + 1] = "Иду за тобой по твоему слову."
    else
      -- срок слежки «иди ко мне» вышел: тело стоит и ждёт слова
      parts[#parts + 1] = "Стою по твоему слову «иди ко мне»."
    end
  end
  if t ~= nil and not (hold ~= nil and own_follow) then
    local s = ACTION_RU[t["do"]] or "выполняю задачу"
    local p = t.progress
    if t["do"] == "plan" and type(p) == "table" and type(p.step) == "number" and type(p.steps) == "number" then
      -- у плана — номер шага и что делает этот шаг
      s = s .. ", шаг " .. tostring(math.floor(p.step)) .. " из " .. tostring(math.floor(p.steps))
      if type(p["do"]) == "string" and ACTION_RU[p["do"]] then s = s .. ": " .. ACTION_RU[p["do"]] end
    elseif type(p) == "table" and type(p.done) == "number" and type(p.total) == "number" then
      s = s .. " (" .. tostring(math.floor(p.done)) .. "/" .. tostring(math.floor(p.total)) .. ")"
    end
    parts[#parts + 1] = "Сейчас: " .. s .. "."
  end
  if queued > 0 then parts[#parts + 1] = "В очереди ещё " .. queued .. "." end
  local rs = storage.reflex_state and storage.reflex_state[id]
  if type(rs) == "table" and rs.flee ~= nil then parts[#parts + 1] = "Отступаю от врага." end
  local sum = evac_summary(id)
  if sum ~= nil then parts[#parts + 1] = evac_text(sum) end
  if #parts == 0 then return nil end
  return table.concat(parts, " ")
end

--- Снять весь ручной крафт, как actions/craft.lua: по одной записи с конца очереди, каждый раз
--- перечитывая её (отмена главного крафта сама снимает его промежуточные записи, индексы сдвигаются).
--- Промежуточные записи (prerequisite) напрямую не снимаются — берётся последняя запись без
--- prerequisite. Не больше CRAFT_CANCEL_MAX раз. Фоновые крафты помощника забываются без craft_done,
--- только если запись снята и очередь опустела; иначе bgcraft пришлёт craft_done как обычно.
local function cancel_crafting(id, e)
  local function queue()
    local ok, q = pcall(function() return e.crafting_queue end)
    if not ok or type(q) ~= "table" or #q == 0 then return nil end
    return q
  end
  local cancelled = 0
  for _ = 1, M.CRAFT_CANCEL_MAX do
    local q = queue()
    if q == nil then break end
    local pick = #q
    for i = #q, 1, -1 do
      if not q[i].prerequisite then pick = i break end
    end
    local item = q[pick]
    if not pcall(function() e.cancel_crafting{ index = item.index or pick, count = item.count } end) then break end
    cancelled = cancelled + 1
  end
  local ok, size = pcall(function() return e.crafting_queue_size or 0 end)
  if cancelled > 0 and ok and size <= 0 and queue() == nil then bgcraft.clear(id) end
end

local function drop_resume(id)
  local st = storage.reflex_state and storage.reflex_state[id]
  if type(st) == "table" then st.resume = nil end -- возврат после отступления больше не нужен
end

-- ------------------------------------------------------------------ стоп и «иди сюда»

--- Достижим ли хозяин для «иди ко мне»: nil или причина (owner_no_body │ other_surface │ dead).
local function come_blocker(entity)
  if entity == nil then return "dead" end
  local p = owner.present()
  if p == nil then return "owner_no_body" end
  local ok, same = pcall(function() return p.physical_surface.index == entity.surface.index end)
  if ok and not same then return "other_surface" end
  return nil
end

--- Стоп или «иди сюда» одному помощнику. entity — nil у мёртвого. Возвращает nil или причину, по которой
--- follow к хозяину не встал (hold при этом всё равно стоит и помнит причину в `failed`).
local function do_stop(id, entity, kind, seq, named, by)
  pcall(jobs.fail_all, id, "cancelled", "stopped by owner", entity)
  if entity ~= nil then cancel_crafting(id, entity) end
  drop_resume(id)
  -- старый hold снимается до follow: новое слово хозяина заменяет прежнее, а hold закрыл бы и follow
  holds()[id] = nil
  local failed, job
  if kind == "come" then
    failed = come_blocker(entity)
    if failed == nil then
      local ok, res = pcall(jobs.op_act,
        { ["do"] = "follow", args = { distance = M.COME_DISTANCE, duration_s = M.COME_DURATION_S } },
        { helper_id = id, request_id = "owner_words", entity = entity })
      if ok and type(res) == "table" then
        job = res.job
      else
        local code = err.normalize(res)
        failed = COME_REASON[code] or code
      end
    end
  end
  local hold = set_hold(id, kind, seq, named, by)
  hold.job = job
  hold.failed = failed
  return failed
end

--- Стоп или «иди сюда» списку помощников: общий ответ одной строкой, громкие события.
--- named — слово сказано по имени (hold запомнит), by — "chat" │ "panel". Возвращает список тех, кому поставлен hold.
local function run_stop(targets, kind, seq, named, by)
  local done, ok_ids, bad = {}, {}, {}
  for _, id in ipairs(targets) do
    local rec = registry.get(id)
    if rec ~= nil and rec.state ~= "removed" then
      local _, entity = registry.alive(id)
      done[#done + 1] = id
      local failed = do_stop(id, entity, kind, seq, named, by)
      if failed ~= nil then
        bad[#bad + 1] = { id = id, code = failed }
        events.emit(id, "come_failed", { reason = failed, said = true }, { loud = true })
      else
        ok_ids[#ok_ids + 1] = id
      end
    end
  end
  if #done == 0 then return done end
  local lines = {}
  if #ok_ids > 0 then
    if kind == "stop" then
      lines[#lines + 1] = #ok_ids == 1 and "Стою." or ("Стоят: " .. names_of(ok_ids) .. ".")
    else
      lines[#lines + 1] = #ok_ids == 1 and "Иду." or ("Идут к тебе: " .. names_of(ok_ids) .. ".")
    end
  end
  local seen = {}
  for _, b in ipairs(bad) do
    if not seen[b.code] then
      seen[b.code] = true
      local ids = {}
      for _, x in ipairs(bad) do if x.code == b.code then ids[#ids + 1] = x.id end end
      if #ids == 1 and #done == 1 then
        lines[#lines + 1] = "Не могу подойти: " .. reason_ru(b.code) .. ". Стою."
      else
        lines[#lines + 1] = "Не могут подойти (" .. names_of(ids) .. "): " .. reason_ru(b.code) .. ". Стоят."
      end
    end
  end
  speak(done, table.concat(lines, " "))
  local failed_ids = {}
  for _, b in ipairs(bad) do failed_ids[#failed_ids + 1] = b.id end
  events.emit(nil, "owner_stop",
    { kind = kind, seq = seq, helpers = done, follow_failed = #failed_ids > 0 and failed_ids or nil,
      by = by, named = named and true or false },
    { loud = true })
  return done
end

--- Снять hold (и «иди ко мне») у списка помощников. Возвращает список тех, у кого hold стоял.
local function run_resume(targets, seq, by)
  local done, kinds = {}, {}
  for _, id in ipairs(targets) do
    local hold = holds()[id]
    local rec = registry.get(id)
    if hold ~= nil and rec ~= nil and rec.state ~= "removed" then
      local _, entity = registry.alive(id)
      release_hold(id, entity)
      done[#done + 1] = id
      kinds[hold.kind] = true
    end
  end
  if #done == 0 then return done end
  local text
  if #done == 1 then
    text = kinds.come and "Больше не иду за тобой. Жду задания." or "Стоп снят. Жду задания."
  else
    text = "Снял стоп: " .. names_of(done) .. ". Жду задания."
  end
  speak(done, text)
  events.emit(nil, "owner_resume", { seq = seq, helpers = done, by = by }, { loud = true })
  return done
end

--- Кнопка окна «Все стоп»: прямой путь, без разбора слов. seq — номер события owner_panel.
function M.panel_stop(seq)
  return run_stop(listed_ids(), "stop", seq, false, "panel")
end

--- Кнопка окна «Продолжайте»: снять hold у всех, у кого он стоит.
function M.panel_resume(seq)
  return run_resume(listed_ids(), seq, "panel")
end

--- Сколько помощников можно остановить (не убранных) и у скольких стоит hold: для надписей окна.
function M.stoppable()
  return #listed_ids()
end
function M.held_count()
  local n = 0
  for id in pairs(holds()) do
    local rec = registry.get(id)
    if rec ~= nil and rec.state ~= "removed" then n = n + 1 end
  end
  return n
end

-- ------------------------------------------------------------------ вызов из чата

--- «Не охраняй»: снять охрану, как кнопка «Снять охрану» окна хозяина.
local function do_unguard(id, entity)
  local res, code = evacuate.owner_unguard(id, entity)
  if res == "removed" then
    say(id, entity, "Охрану снял.")
  elseif res == "later" then
    say(id, entity, "Сниму охрану, когда поставлю разобранное обратно.")
  elseif res == nil then
    say(id, entity, "Не могу снять охрану: " .. reason_ru(code) .. ".")
  end
end

--- Ответ на «что делаешь» всем адресатам одной строкой (nil — модулю сказать нечего).
local function status_reply(targets)
  local lines = {}
  for _, id in ipairs(targets) do
    local text = M.status_text(id)
    if text ~= nil then lines[#lines + 1] = { id = id, text = text } end
  end
  if #lines == 0 then return nil, nil end
  if #lines == 1 then return lines[1].text, lines[1].id end
  local parts = {}
  for _, l in ipairs(lines) do parts[#parts + 1] = nameplate.display_name(l.id) .. ": " .. l.text end
  return table.concat(parts, " "), lines[1].id
end

--- Хук events.on_console_chat (только для сообщений хозяина). data — поля будущего player_said.
--- Возвращает (дополнительные поля player_said, after(seq)) или nil, если слова нет.
function M.on_owner_chat(data)
  if not enabled() then return nil end
  local ids = listed_ids()
  if #ids == 0 then return nil end
  local tokens, named = strip_addresses(M.tokens(data.text), ids)
  local kind = M.classify(tokens)
  if kind == nil then return nil end
  local targets = {}
  if next(named) ~= nil then
    for _, id in ipairs(ids) do if named[id] then targets[#targets + 1] = id end end
  else
    targets = ids
  end
  if kind == "resume" then
    local held = {}
    for _, id in ipairs(targets) do if holds()[id] ~= nil then held[#held + 1] = id end end
    targets = held
  elseif kind == "unguard" then
    -- охрану снимают только живые тела; «что делаешь» слышат все (мёртвый тоже знает свой hold)
    local live = {}
    for _, id in ipairs(targets) do if registry.alive(id) then live[#live + 1] = id end end
    targets = live
    do
      -- по имени — охрана адресата, чья бы ни была; без имени — только охраны, что ставил хозяин
      local guarded = {}
      for _, id in ipairs(targets) do
        local ok = next(named) ~= nil and evacuate.guarding(id) or evacuate.owner_guarded(id)
        if ok then guarded[#guarded + 1] = id end
      end
      targets = guarded
    end
  end
  if #targets == 0 then return nil end
  local by_name = next(named) ~= nil
  local extra = { auto_reply = true, word = { kind = kind, helpers = targets } }
  local status_text, status_from
  if kind == "status" then
    -- отвечает голос по сведениям сервера; мод говорит, только если знает задачу или hold
    extra.auto_reply = nil
    status_text, status_from = status_reply(targets)
    extra.mod_said = status_text
  end
  local function after(seq)
    if kind == "stop" or kind == "come" then
      run_stop(targets, kind, seq, by_name, "chat")
    elseif kind == "status" then
      if status_text ~= nil then
        local _, entity = registry.alive(status_from)
        say(status_from, entity, status_text)
      end
    elseif kind == "resume" then
      run_resume(targets, seq, "chat")
    elseif kind == "unguard" then
      for _, id in ipairs(targets) do
        local _, entity = registry.alive(id)
        if entity ~= nil then do_unguard(id, entity) end
      end
    end
  end
  return extra, after
end
events.chat_hooks.owner_words = M.on_owner_chat

-- ------------------------------------------------------------------ операция owner_hold

local HOLD_SCHEMA = {
  release = { type = "bool", default = false },
  seq = { type = "int", min = 1 },
}

local function used()
  storage.owner_hold_used = storage.owner_hold_used or {}
  return storage.owner_hold_used
end

--- Кому сообщение хозяина адресовано по имени: набор id (пустой — без имени). Смотрятся все не
--- удалённые помощники, чтобы приказ мёртвому h2 не взял h1.
local function named_in(text)
  local _, named = strip_addresses(M.tokens(text), listed_ids())
  return named
end

--- owner_hold{release?, seq?}: без release — какие hold стоят (helper необязателен: без него — у всех).
--- release=true снимает hold указанного помощника (helper обязателен) по новому сообщению хозяина.
--- seq должен быть номером player_said хозяина (owner:true), который
---   - новее hold;
---   - не разобран модом как слово (без auto_reply/word: «стоп», «что делаешь», «продолжай»);
---   - не адресован по имени другому помощнику;
---   - если hold поставлен этому помощнику по имени («Claude2, стоп») — называет его по имени;
---   - ещё не снимал hold у этого помощника (пара seq+помощник — одно снятие: сообщение без имени
---     снимает hold у каждого помощника по разу).
--- Снятие отменяет и задачу «иди ко мне». Поручение ли это сообщение — решает агент по своим правилам;
--- мод проверяет только условия выше.
function M.op_owner_hold(args, ctx)
  local a = schema.validate(HOLD_SCHEMA, args)
  local all = holds()
  if not a.release then
    local ids = {}
    for id in pairs(all) do
      if ctx.helper_id == nil or ctx.helper_id == id then ids[#ids + 1] = id end
    end
    table.sort(ids)
    local out = {}
    for _, id in ipairs(ids) do out[id] = util.plain(all[id]) end
    return { hold = out }
  end
  local id = ctx.helper_id
  if id == nil then err.raise("bad_args", "helper: release needs the helper whose hold is lifted") end
  if a.seq == nil then err.raise("bad_args", "args.seq: seq of the owner's player_said is required to release") end
  local hold = all[id]
  if hold == nil then return { released = {} } end
  local ev = events.query(a.seq - 1, nil, 1)[1]
  local d = ev ~= nil and ev.seq == a.seq and ev.kind == "player_said" and type(ev.data) == "table" and ev.data or nil
  if d == nil or d.owner ~= true then
    err.raise("bad_args", "args.seq: not a message of the owner (player_said, owner:true)")
  end
  if d.auto_reply ~= nil or d.word ~= nil then
    err.raise("bad_args", "args.seq: the mod already answered this word of the owner; it is not an order")
  end
  if a.seq <= (hold.seq or 0) then err.raise("bad_args", "args.seq: the message is older than the hold") end
  local named = named_in(d.text)
  if next(named) ~= nil and not named[id] then
    err.raise("bad_args", "args.seq: the owner addressed this message to another helper")
  end
  if hold.named == true and not named[id] then
    err.raise("bad_args", "args.seq: the hold was set for this helper by name; only a message naming it lifts it")
  end
  local u = used()
  if type(u[a.seq]) == "table" and u[a.seq][id] then
    err.raise("bad_args", "args.seq: this message of the owner already lifted this helper's hold")
  end
  if type(u[a.seq]) ~= "table" then u[a.seq] = {} end
  u[a.seq][id] = true
  release_hold(id, ctx.entity)
  -- забываются только пары, чей seq меньше seq самого старого действующего hold: такой seq не новее
  -- ни одного действующего hold и ни одного будущего, так что снова снять им hold нельзя и без памяти
  local oldest
  for _, h in pairs(all) do
    local s = h.seq or 0
    if oldest == nil or s < oldest then oldest = s end
  end
  for s in pairs(u) do
    if oldest == nil or s < oldest then u[s] = nil end
  end
  return { released = { id } }
end

M.ops = { owner_hold = M.op_owner_hold }

-- ------------------------------------------------------------------ раз в секунду

--- «Иди ко мне» оборвалось не по сроку и не по отмене (хозяин мёртв, ушёл на другую планету, дороги нет):
--- hold помнит причину, хозяин слышит об этом, голос получает come_failed.
local function watch_come()
  local pending, min_seq = {}, nil
  for id, h in pairs(holds()) do
    if h.kind == "come" and h.job ~= nil and h.failed == nil then
      pending[h.job] = id
      if min_seq == nil or (h.seq or 0) < min_seq then min_seq = h.seq or 0 end
    end
  end
  if next(pending) == nil then
    storage.owner_come_cursor = events.last_seq()
    return
  end
  local cursor = storage.owner_come_cursor
  -- до hold смотреть незачем; дальше курсор идёт вперёд, и за секунду с сотнями событий провал не теряется
  if cursor == nil or cursor < min_seq - 1 then cursor = math.max(0, min_seq - 1) end
  local list, seq_ret = events.query(cursor, nil, 200)
  storage.owner_come_cursor = seq_ret or cursor
  for _, ev in ipairs(list) do
    local d = ev.kind == "job_failed" and type(ev.data) == "table" and ev.data or nil
    local id = d ~= nil and pending[d.job] or nil
    if id ~= nil and ev.helper == id and d.code ~= "cancelled" then
      pending[d.job] = nil
      local hold = holds()[id]
      if hold ~= nil and hold.job == d.job then
        local reason = COME_REASON[d.code] or tostring(d.code or "failed")
        hold.failed = reason
        local _, entity = registry.alive(id)
        -- неудачу пути follow уже сказал сам (actions/follow.lua SAY_FAILED): вторая строка не нужна
        local said = follow.SAY_FAILED[d.code] ~= nil
        -- о смерти хозяину говорит death.lua
        if reason == "dead" then said = true end
        if not said then say(id, entity, "Не могу идти за тобой: " .. reason_ru(reason) .. ". Стою.") end
        events.emit(id, "come_failed", { reason = reason, said = true, follow_job = d.job }, { loud = true })
      end
    end
  end
end

-- Раз в секунду: hold убранного помощника снимается, чтобы его не получил новый помощник с тем же id.
-- Смерть hold не снимает: возрождённый помощник по-прежнему ждёт слова хозяина.
M.on_nth = {
  [60] = function()
    for id in pairs(holds()) do
      local rec = registry.get(id)
      if rec == nil or rec.state == "removed" then holds()[id] = nil end
    end
    watch_come()
  end,
}

return M
