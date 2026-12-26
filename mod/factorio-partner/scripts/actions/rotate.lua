-- Действие `rotate` (руки). Контракт: docs/ACTIONS.md («rotate»), PROTOCOL.md §6.
--
-- args: target, direction (0│4│8│12). Поворачивает постройку своей силы, как игрок клавишей R:
-- только в досягаемости (reach_distance — помощник сначала подходит), только то, что игра даёт
-- поворачивать (supports_direction и rotatable). Чужую силу и нейтральные сущности не трогает.
-- Нужно перекладке ленты (plan_belt{from:"resume"} → resumed.rotate): последняя построенная
-- лента смотрит в помеху, а новый путь уходит от неё вбок.
-- done.detail = {name, pos, direction, was}. Уже смотрит туда — done с тем же was.
-- Постройку хозяина (perms.owner_built) — только с разрешением perm-rotate-owner: повёрнутая лента
-- или манипулятор останавливают его линию. Свои постройки помощников — без разрешений.
local inv = require("scripts.lib.inventory")
local util = require("scripts.core.util")
local perms = require("scripts.core.perms")

local M = {}
M.name = "rotate"

--- Разрешения хозяина на поворот сущности e.
function M.entity_keys(e)
  if e ~= nil and perms.owner_built(e) then return { "perm-rotate-owner" } end
  return {}
end

--- Ключи по аргументам — ранний отказ при постановке; окончательно — в start по постройке, которая
--- найдена, когда задача началась.
function M.perms(a, ctx)
  return M.entity_keys(perms.find(ctx, a.target))
end
M.schema = {
  target = { type = "target", required = true },
  direction = { type = "enum", values = { 0, 4, 8, 12 }, required = true },
}

function M.start(task, ctx)
  local t = inv.resolve_target(ctx, task.args.target)
  local f = t.force
  local fname = type(f) == "string" and f or (f and f.name)
  if fname ~= ctx.entity.force.name then
    return inv.failed("bad_args", "args.target: only buildings of the owner's force can be rotated")
  end
  if not t.supports_direction or not t.rotatable then
    return inv.failed("bad_args", "args.target: this entity cannot be rotated")
  end
  local pcode, ptext, pdata = perms.refusal(M.entity_keys(t), task)
  if pcode ~= nil then return inv.failed(pcode, ptext, pdata) end
  task.target = t
  return nil
end

function M.tick(task, ctx)
  local t = task.target
  if t == nil or not t.valid then
    inv.stop_approach(task, ctx)
    return inv.failed("not_found", "target disappeared")
  end
  local r = inv.approach(task, ctx, t, "reach")
  if r == nil then return nil end
  if r ~= true then return r end

  local want = task.args.direction
  local was = t.direction
  local detail = { name = t.name, pos = util.pos(t.position), direction = want, was = was }
  if was == want then return inv.done(detail) end
  local ok = pcall(function() t.direction = want end)
  if not ok or not t.valid or t.direction ~= want then
    detail.direction = t.valid and t.direction or nil
    return inv.failed("cannot_place", "the game did not let the entity turn this way", detail)
  end
  return inv.done(detail)
end

function M.stop(task, ctx)
  inv.stop_approach(task, ctx)
end

return M
