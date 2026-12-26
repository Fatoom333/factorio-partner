-- Операция state: hold, flee, evacuate, reflexes, job.by.
local S = require("stubs")
local B = require("stubs_b")

S.suite("perception_state_hold", {
  { "без hold, отступления и рефлексов: полей hold/flee/evacuate нет, reflexes пусто", function()
      B.setup()
      local st = S.okr(S.req("state", {}, "h1"))
      S.eq({ st.hold, st.flee, st.evacuate }, { nil, nil, nil })
      S.eq(st.reflexes, {})
      S.eq(st.job, nil)
  end },

  { "hold: kind, tick, named, by, failed; job.by = owner у слежки «иди ко мне»", function()
      B.setup()
      S.chat(1, "иди ко мне")
      B.tick(2)
      local st = S.okr(S.req("state", {}, "h1"))
      S.eq(st.hold, { kind = "come", tick = storage.owner_hold.h1.tick, named = false, by = "chat" })
      S.eq(st.job.by, "owner")
      S.eq(st.job["do"], "follow")
      storage.owner_hold.h1.failed = "owner_no_body"
      S.eq(S.okr(S.req("state", {}, "h1")).hold.failed, "owner_no_body")
      S.chat(1, "стоп")
      st = S.okr(S.req("state", {}, "h1"))
      S.eq(st.hold.kind, "stop")
      S.eq(st.job, nil)
  end },

  { "job.by: задача агента без поля, рефлекс — reflex", function()
      B.setup()
      B.act("wait", { seconds = 600 })
      B.tick(3)
      S.eq(S.okr(S.req("state", {}, "h1")).job.by, nil)
      require("scripts.core.jobs").active("h1").req = "reflex:flee"
      S.eq(S.okr(S.req("state", {}, "h1")).job.by, "reflex")
      require("scripts.core.jobs").active("h1").req = "resume:flee"
      S.eq(S.okr(S.req("state", {}, "h1")).job.by, "reflex")
  end },

  { "flee и reflexes в порядке набора", function()
      B.setup()
      S.okr(S.req("reflexes", { set = { { type = "flee" }, { type = "shoot" } } }, "h1"))
      storage.reflex_state = { h1 = { flee = { started = 42, threat = { name = "small-biter", pos = { x = 3.04, y = 5 } } } } }
      local st = S.okr(S.req("state", {}, "h1"))
      S.eq(st.reflexes, { "flee", "shoot" })
      S.eq(st.flee, { since_tick = 42, threat = { name = "small-biter", pos = { x = 3, y = 5 } } })
  end },

  { "evacuate: ответ evacuate.summary как есть, нет охраны — нет поля", function()
      B.setup()
      local ev = require("scripts.reflexes.evacuate")
      local keep = ev.summary
      ev.summary = function(id)
        if id == "h1" then return { owner = true, phase = "away", held = 3, waiting = "owner_hold" } end
        return nil
      end
      S.eq(S.okr(S.req("state", {}, "h1")).evacuate, { owner = true, phase = "away", held = 3, waiting = "owner_hold" })
      ev.summary = function() return nil end
      S.eq(S.okr(S.req("state", {}, "h1")).evacuate, nil)
      ev.summary = keep
  end },
})
