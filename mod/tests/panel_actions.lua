-- Окно хозяина: кнопки «Все стоп»/«Продолжайте» прямым путём, выбор тела после смерти, «Применить», галки.
local S = require("stubs")
local B = require("stubs_b")
local P = require("stubs_panel")

local perms_table
local perms_stub = {
  get = function(key) return perms_table[key] or "auto" end,
  enforce = function() end, demand = function() end, refusal = function() return nil end,
  check = function() return nil end, find = function() return nil end, snapshot = function() return {} end,
  leave_set = function() return nil end, allowed = function() return false end,
  add = function(keys, key) keys[#keys + 1] = key return keys end,
  add_spend = function(keys) return keys end, dig_keys = function(_, keys) return keys or {} end,
  owner_built = function() return false end, label = function(key) return "подпись " .. tostring(key) end,
}

local function setup()
  perms_table = {}
  local p, h = B.setup({ load = { replace = { ["scripts.core.perms"] = perms_stub } } })
  P.attach(p)
  return p, h
end

local function el(p, name) return P.find(P.window(p), name) end
local function last_of(kind)
  local r
  for _, e in ipairs(B.events()) do if e.kind == kind then r = e end end
  return r
end
local function note(p) return el(p, "partner_panel_note").caption end

S.suite("panel_actions", {
  { "«Все стоп» и «Продолжайте» работают при выключенных словах хозяина и убранном «стоп» из списка", function()
      local p = setup()
      B.act("wait", { seconds = 600 })
      B.tick(3)
      S.set_setting("partner-owner-words", false)
      S.set_setting("partner-stop-words", "замри")
      P.shortcut(p)
      P.click(p, el(p, "partner_panel_hold"))
      local jobs = require("scripts.core.jobs")
      S.eq(jobs.active("h1"), nil)
      local h = storage.owner_hold.h1
      S.eq({ h.kind, h.by, h.named }, { "stop", "panel", false })
      local panel_ev = last_of("owner_panel")
      S.eq(panel_ev.data, { action = "hold" })
      local stop = last_of("owner_stop")
      S.eq({ stop.data.by, stop.data.named, stop.data.seq, stop.data.helpers }, { "panel", false, panel_ev.seq, { "h1" } })
      S.eq(h.seq, panel_ev.seq)
      S.eq(game.printed[#game.printed], "Claude: Стою.")
      P.click(p, el(p, "partner_panel_resume"))
      S.eq(storage.owner_hold.h1, nil)
      local res = last_of("owner_resume")
      S.eq({ res.data.by, res.data.helpers }, { "panel", { "h1" } })
      S.eq(last_of("owner_panel").data, { action = "resume" })
  end },

  { "кнопка, которая ничего не изменила, события не шлёт, окно пишет почему", function()
      local p = setup()
      P.shortcut(p)
      P.click(p, el(p, "partner_panel_resume"))
      S.eq(note(p)[1], "partner-panel.note-resume-none")
      S.eq(#B.events("owner_panel"), 0)
      S.eq(#B.events("owner_resume"), 0)
      S.okr(S.req("helper_remove", {}, "h1"))
      B.tick(61)
      P.click(p, el(p, "partner_panel_hold"))
      S.eq(note(p)[1], "partner-panel.note-hold-none")
      S.eq(#B.events("owner_panel"), 0)
      S.eq(#B.events("owner_stop"), 0)
  end },

  { "«Продолжайте» снимает и слежку «иди ко мне»", function()
      local p = setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      local jobs = require("scripts.core.jobs")
      S.eq(jobs.active("h1")["do"], "follow")
      P.shortcut(p)
      P.click(p, el(p, "partner_panel_resume"))
      S.eq(jobs.active("h1"), nil)
      S.eq(storage.owner_hold.h1, nil)
  end },

  { "выбор тела для охраны сбрасывается, когда оно погибло; берётся ближайшее", function()
      local p = setup()
      S.okr(S.req("helper_limit", { max = 2 }))
      S.okr(S.req("helper_spawn", {}, "h2"))
      B.tick(61)
      P.shortcut(p)
      local who = el(p, "partner_panel_guard_who")
      S.fire(defines.events.on_gui_selection_state_changed, { player_index = p.index, element = who })
      who.selected_index = 2 -- первое по порядку окна: Claude (h1)
      S.fire(defines.events.on_gui_selection_state_changed, { player_index = p.index, element = who })
      S.eq(storage.panel[p.index].guard_who, "h1")
      storage.helpers.h1.entity.die()
      B.tick(61)
      S.eq(storage.panel[p.index].guard_who, nil, "выбор мёртвого тела забыт")
      P.click(p, el(p, "partner_panel_guard"))
      S.eq(last_of("owner_panel").data.helper, "h2")
      S.eq(last_of("owner_panel").data.refused, nil)
  end },

  { "«Применить» шлёт число живых тел; совпало — окно говорит, что перезапуска не будет", function()
      local p = setup()
      P.shortcut(p)
      P.click(p, el(p, "partner_panel_apply"))
      S.eq(last_of("owner_panel").data, { action = "scale", n = 1, alive = 1 })
      S.eq(note(p)[1], "partner-panel.note-scale-same")
      P.click(p, el(p, "partner_panel_plus"))
      P.click(p, el(p, "partner_panel_apply"))
      S.eq(last_of("owner_panel").data, { action = "scale", n = 2, alive = 1 })
      S.eq(note(p)[1], "partner-panel.note-scale")
  end },

  { "галка боевого режима раз в секунду показывает реальный набор рефлексов", function()
      local p = setup()
      P.shortcut(p)
      S.eq(el(p, "partner_panel_combat").state, false)
      S.okr(S.req("reflexes", { set = { { type = "shoot" }, { type = "ammo" } } }, "h1"))
      B.tick(61)
      S.eq(el(p, "partner_panel_combat").state, true)
      S.okr(S.req("reflexes", { set = {} }, "h1"))
      B.tick(61)
      S.eq(el(p, "partner_panel_combat").state, false)
  end },

  { "мысли стратега и AUTO: окно честно пишет «запрошено», отказ сервера скажет сервер", function()
      local p = setup()
      P.shortcut(p)
      P.check(p, el(p, "partner_panel_auto"), true)
      local n = note(p)
      S.eq(n[1], "partner-panel.note-requested")
      S.eq(n[2][1], "partner-panel.auto")
      P.check(p, el(p, "partner_panel_thoughts"), true)
      S.eq(note(p)[2][1], "partner-panel.thoughts")
  end },

  { "строка тела в окне: hold и охрана видны, «свободен» нет", function()
      local p = setup()
      P.shortcut(p)
      S.chat(1, "стоп")
      B.tick(61)
      S.eq(el(p, "status_h1").caption, "Стою по твоему слову.")
      S.chat(1, "продолжай")
      local ev = require("scripts.reflexes.evacuate")
      local keep = ev.summary
      ev.summary = function() return { phase = "watch" } end
      B.tick(61)
      S.eq(el(p, "status_h1").caption, "Охраняю область.")
      ev.summary = keep
  end },
})
