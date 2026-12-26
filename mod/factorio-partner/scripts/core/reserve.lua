-- Резервы предметов и областей между помощниками. PROTOCOL.md §7.
-- storage.reservations = {items={[helper]={[name]=count}}, areas={[helper]=area},
--   kept={[helper]={[tag]={[key]=count}}}}. area.surface — номер поверхности (нет — старая запись:
--   считается на любой поверхности, безопасная сторона).
-- collect/extract не берут чужой резерв, build_* держат область на время задачи
-- (пересечение -> err `reserved`). Область помощника ядро снимает, когда его задача кончилась,
-- все резервы — при удалении/смерти/потере тела.
local err = require("scripts.core.err")

local M = {}

local function R() return storage.reservations end

local function overlap(a, b)
  return a.left_top.x < b.right_bottom.x and b.left_top.x < a.right_bottom.x
      and a.left_top.y < b.right_bottom.y and b.left_top.y < a.right_bottom.y
end
M.overlap = overlap

--- Номер поверхности: число, LuaSurface (index) или nil.
local function surface_index(s)
  if type(s) == "number" then return s end
  if s == nil then return nil end
  local ok, i = pcall(function() return s.index end)
  if ok and type(i) == "number" then return i end
  return nil
end
M.surface_index = surface_index

--- Кто из других помощников держит область, пересекающую area на поверхности surface (номер или
--- LuaSurface; nil — area.surface или любая), — id или nil. Области на разных поверхностях не мешают.
function M.area_holder(helper, area, surface)
  local si = surface_index(surface) or surface_index(area.surface)
  for other, a in pairs(R().areas) do
    if other ~= helper and (si == nil or a.surface == nil or a.surface == si) and overlap(a, area) then
      return other
    end
  end
  return nil
end

--- Занять область на поверхности surface; пересечение с чужой -> err `reserved`.
function M.hold_area(helper, area, surface)
  local other = M.area_holder(helper, area, surface)
  if other then err.raise("reserved", "area is reserved by helper " .. other) end
  R().areas[helper] = {
    left_top = { x = area.left_top.x, y = area.left_top.y },
    right_bottom = { x = area.right_bottom.x, y = area.right_bottom.y },
    surface = surface_index(surface) or surface_index(area.surface),
  }
end

function M.release_area(helper)
  R().areas[helper] = nil
end

--- Зарезервировать предметы (добавить к своему резерву).
function M.add_items(helper, items)
  local mine = R().items[helper] or {}
  for name, n in pairs(items) do mine[name] = (mine[name] or 0) + n end
  R().items[helper] = mine
end

function M.release_items(helper, items)
  local mine = R().items[helper]
  if not mine then return end
  if items == nil then
    R().items[helper] = nil
    return
  end
  for name, n in pairs(items) do
    local left = (mine[name] or 0) - n
    mine[name] = left > 0 and left or nil
  end
  if next(mine) == nil then R().items[helper] = nil end
end

--- Сколько предмета name зарезервировали другие помощники.
function M.reserved_by_others(helper, name)
  local n = 0
  for other, items in pairs(R().items) do
    if other ~= helper then n = n + (items[name] or 0) end
  end
  return n
end

--- Занятые печи (и прочие машины-«рабочие места»): storage.reservations.machines = {[unit_number] = helper}.
--- Кто из других помощников занял машину (id или nil).
function M.machine_holder(helper, unit_number)
  local m = R().machines
  local other = m and m[unit_number]
  if other ~= nil and other ~= helper then return other end
  return nil
end

--- Занять машину; занята другим → false.
function M.hold_machine(helper, unit_number)
  if M.machine_holder(helper, unit_number) ~= nil then return false end
  local r = R()
  r.machines = r.machines or {}
  r.machines[unit_number] = helper
  return true
end

function M.release_machine(helper, unit_number)
  local m = R().machines
  if m and m[unit_number] == helper then m[unit_number] = nil end
end

function M.release_machines(helper)
  local m = R().machines
  if not m then return end
  for u, who in pairs(m) do
    if who == helper then m[u] = nil end
  end
end

-- ------------------------------------------------------------------ карманы под охрану

local function kept_root(create)
  local r = R()
  if type(r.kept) ~= "table" then
    if not create then return nil end
    r.kept = {}
  end
  return r.kept
end

local function item_key(name, quality)
  if quality == nil or quality == "normal" then return name end
  return name .. "@" .. quality
end
M.item_key = item_key

--- Отложить в карманах помощника предметы под меткой tag: items = {[key] = n} (key — "имя" или
--- "имя@качество") или список {{name, count, quality?}, ...}. Стройка и снабжение их не тратят.
function M.keep_items(helper, tag, items)
  if helper == nil or tag == nil or type(items) ~= "table" then return end
  local root = kept_root(true)
  root[helper] = root[helper] or {}
  local t = root[helper][tag] or {}
  for k, v in pairs(items) do
    local key, n
    if type(v) == "table" then
      key, n = item_key(v.name, v.quality), v.count
    else
      key, n = k, v
    end
    if type(key) == "string" and type(n) == "number" and n > 0 then t[key] = (t[key] or 0) + n end
  end
  root[helper][tag] = next(t) ~= nil and t or nil
end

--- Снять отложенное под tag: items (как в keep_items) — столько, nil — всё под этой меткой.
function M.unkeep_items(helper, tag, items)
  local root = kept_root(false)
  local mine = root and root[helper]
  local t = mine and mine[tag]
  if t == nil then return end
  if items == nil then
    mine[tag] = nil
  else
    for k, v in pairs(items) do
      local key, n
      if type(v) == "table" then
        key, n = item_key(v.name, v.quality), v.count
      else
        key, n = k, v
      end
      if type(key) == "string" and type(n) == "number" and t[key] ~= nil then
        local left = t[key] - n
        t[key] = left > 0 and left or nil
      end
    end
    if next(t) == nil then mine[tag] = nil end
  end
  if next(mine) == nil then root[helper] = nil end
end

--- Сколько предмета key ("имя" │ "имя@качество") помощник держит отложенным (по всем меткам).
function M.kept(helper, key)
  local root = kept_root(false)
  local mine = root and root[helper]
  if mine == nil then return 0 end
  local n = 0
  for _, t in pairs(mine) do
    n = n + (t[key] or 0)
  end
  return n
end

--- Забыть всё отложенное помощником (удаление помощника).
function M.forget_kept(helper)
  local root = kept_root(false)
  if root ~= nil then root[helper] = nil end
end

--- Сколько из count штук предмета key в карманах можно тратить задаче task: всё, кроме отложенного;
--- задача охраны (req "reflex:evacuate") тратит и отложенное.
function M.spendable(helper, key, count, task)
  if type(task) == "table" and task.req == "reflex:evacuate" then return count end
  return math.max(0, count - M.kept(helper, key))
end

function M.release_all(helper)
  M.release_area(helper)
  M.release_items(helper)
  M.release_machines(helper)
end

return M
