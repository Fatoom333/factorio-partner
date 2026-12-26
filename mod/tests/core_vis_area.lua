-- scripts.core.vis.share: доля области в видимом помощнику (по точке на чанк).
local S = require("stubs")

local function setup()
  S.load_mod()
  S.add_player{ name = "Tartaluga", position = { x = 0, y = 0 } }
  S.okr(S.req("helper_spawn", {}, "h1"))
  return storage.helpers.h1.entity
end

local function hide(cx, cy) game.forces.player.invisible[S.chunk_key(S.nauvis, { x = cx, y = cy })] = true end

S.suite("core_vis_area", {
  { "вся область видна — 1; половина чанков скрыта — 0.5; рядом с телом — видно", function()
      local h = setup()
      local vis = require("scripts.core.vis")
      local area = { left_top = { x = 100, y = 100 }, right_bottom = { x = 150, y = 120 } } -- чанки (3,3), (4,3)
      S.move(h, { x = 0, y = 0 })
      S.eq(vis.share("h1", S.nauvis, area), 1)
      hide(4, 3)
      S.eq(vis.share("h1", S.nauvis, area), 0.5)
      hide(3, 3)
      S.eq(vis.share("h1", S.nauvis, area), 0)
      S.move(h, { x = 100, y = 110 }) -- глаза тела достают до середины части чанка (3,3), не (4,3)
      S.eq(vis.share("h1", S.nauvis, area), 0.5)
  end },
  { "граница области ровно на краю чанка не добавляет пустой чанк", function()
      setup()
      local vis = require("scripts.core.vis")
      hide(1, 0)
      S.eq(vis.share(nil, S.nauvis, { left_top = { x = 0, y = 0 }, right_bottom = { x = 32, y = 32 } }), 1)
  end },
})
