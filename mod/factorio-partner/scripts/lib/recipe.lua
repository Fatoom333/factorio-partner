-- Чтение рецептов: категории (у рецепта их список) и вероятность продукта.
local M = {}

--- Категории рецепта (LuaRecipe или LuaRecipePrototype) списком по имени; не прочесть — пусто.
function M.categories(r)
  local ok, list = pcall(function() return r.categories end)
  local out = {}
  if ok and type(list) == "table" then
    for _, c in ipairs(list) do out[#out + 1] = c end
  end
  table.sort(out)
  return out
end

--- Есть ли среди категорий list хоть одна из набора cats ({имя = true}, crafting_categories машины)?
function M.any(list, cats)
  for _, c in ipairs(list) do
    if cats[c] then return true end
  end
  return false
end

--- Берётся ли за рецепт машина или рука с категориями cats?
function M.fits(r, cats) return M.any(M.categories(r), cats) end

--- Вероятность продукта: своя, умноженная на долю общего броска (продукты «или — или»).
function M.chance(p)
  local own = type(p.independent_probability) == "number" and p.independent_probability or 1
  local s = p.shared_probability
  if type(s) == "table" and type(s.min) == "number" and type(s.max) == "number" then
    return own * (s.max - s.min)
  end
  return own
end

return M
