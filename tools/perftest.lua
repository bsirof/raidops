--[[
  perftest.lua - behavioural tests for the parts of Perf that splittest does not reach.

  splittest already drives the collector hard: folding a session, excluding pets,
  deriving a rate when the API omits it, averaging across a night, ageing samples out
  of the window, and degrading when C_DamageMeter is absent. None of that is repeated
  here.

  What it never touches is everything either side of the collector:

    - ENCOUNTER_END, the only thing that triggers a collect in the actual game. The
      collector could be perfect and still never run.
    - the accessors Raid Groups and the options pane read through: Get, HasData,
      WindowSeconds, Reset.
    - FormatRate, which splittest ignores and Groups.lua calls twice.
    - /roa perf and its subcommands, which are the user's only view of any of this.

  DESIGN.md constraint 4: every check in here was verified against a deliberately
  broken implementation before being trusted. If you add one, break the thing on
  purpose first and confirm this file goes red.

  Usage: lua5.1 tools/perftest.lua <addon directory>
]]

local addonDir = (...) or "."
local toolsDir = arg[0]:match("^(.*)/[^/]+$") or "."
package.path = toolsDir .. "/?.lua;" .. package.path

local stub = require("wowstub")
local harness = require("harness")

local pass, fail = 0, 0
local function check(label, cond, detail)
  if cond then pass = pass + 1; io.write(("  ok    %s\n"):format(label))
  else fail = fail + 1; io.write(("  FAIL  %s%s\n"):format(label, detail and ("  -- " .. tostring(detail)) or "")) end
end
local function section(name) io.write(("\n-- %s\n"):format(name)) end

local h = harness.load(addonDir, stub)
local RO = h.RO

--> Chat into a buffer, so the tests can assert on what the user would have been told.
local chat = {}
rawset(_G, "print", function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
  chat[#chat + 1] = table.concat(parts, " ")
end)
local function chatHas(needle)
  for _, line in ipairs(chat) do if line:find(needle, 1, true) then return line end end
end

--> A fixed clock. Every average is window-relative, so a real one makes the
--> sample-ageing checks depend on how long the test takes to run.
local NOW = 1700000000
rawset(_G, "time", function() return NOW end)

harness.start(h)

local Perf = RO:GetModule("Perf")
assert(Perf, "Perf did not register")

--> The one fixture this file needs: a single clean session to fold.
local function oneSession(id, rate)
  stub.setMeter({
    { id = id or 201, duration = 300, name = "Fixture",
      dps = { { name = "Gray-Illidan", class = "MONK", rate = rate or 500000 } },
      hps = { { name = "Healer-Illidan", class = "PRIEST", rate = 300000 } } },
  })
end

------------------------------------------------------------------ FormatRate

section("FormatRate")

local fmt = Perf.FormatRate
check("nil renders as zero rather than erroring", fmt(nil) == "0", fmt(nil))
check("zero renders as zero", fmt(0) == "0", fmt(0))
--> Values are only ever read off a rate, so sub-thousand is the raw number.
check("under a thousand is unsuffixed", fmt(999) == "999", fmt(999))
check("thousands get K", fmt(1200) == "1K", fmt(1200))
check("just under a million stays in K", fmt(999999) == "1000K", fmt(999999))
--> The boundary is >=, so exactly 1e6 is the first value that should flip to M.
check("a million flips to M", fmt(1e6) == "1.00M", fmt(1e6))
check("millions keep two decimals", fmt(2500000) == "2.50M", fmt(2500000))

------------------------------------------------------------------ WindowSeconds

section("WindowSeconds")

check("defaults to the stored hours", Perf:WindowSeconds() == 8 * 3600, Perf:WindowSeconds())
Perf.db.windowHours = 2
check("follows a changed setting", Perf:WindowSeconds() == 2 * 3600, Perf:WindowSeconds())
Perf.db.windowHours = 8

------------------------------------------------------------------ accessors

section("Get, HasData")

Perf:Reset()
check("no data means HasData is false", Perf:HasData() == false, tostring(Perf:HasData()))
check("Get on an unknown player is nil", Perf:Get("Nobody") == nil)

oneSession(201)
check("fixture folded in", Perf:FoldSession(201, "Fixture", 300) == 2)
check("HasData flips once something is stored", Perf:HasData() == true)

local d, hps, dn, hn = Perf:Get("Gray-Illidan")
check("Get returns the mean dps", d == 500000, tostring(d))
check("Get reports the dps sample count", dn == 1, tostring(dn))
--> A damage dealer has no healing samples; those must come back nil, not zero, or the
--> balancer cannot tell "healed nothing" from "never measured".
check("a damage dealer has no healing average", hps == nil and hn == 0, tostring(hps) .. "/" .. tostring(hn))

--> The meter reports realms, the raid roster usually does not. Both spellings have to
--> land on the same entry or every lookup from Groups misses.
local short = Perf:Get("gray")
check("Get is realm and case insensitive", short == 500000, tostring(short))

local hd, hh = Perf:Get("Healer")
check("the healer has hps and no dps", hd == nil and hh == 300000,
  tostring(hd) .. "/" .. tostring(hh))

--> Samples outside the window must not reach Get either. Snapshot's ageing is covered
--> in splittest; this is the single-player path, which reads through its own average.
NOW = NOW + (9 * 3600)
check("Get ignores samples past the window", Perf:Get("gray") == nil, tostring(Perf:Get("gray")))
check("and HasData goes back to false", Perf:HasData() == false)
NOW = NOW - (9 * 3600)

------------------------------------------------------------------ Reset

section("Reset")

oneSession(202)
Perf:FoldSession(202, "Fixture", 300)
Perf.db.lastEncounter = "Something"
check("something is stored before the reset", Perf:HasData() == true)

Perf:Reset()
check("reset clears the players", Perf:HasData() == false)
--> The refold guard lives in db.seen. If reset wipes players but not seen, the same
--> fight can never be folded again and a reset is a one-way door.
check("reset clears the refold guard too", Perf:FoldSession(202, "Fixture", 300) == 2,
  "a session folded before the reset was refused after it")

------------------------------------------------------------------ ENCOUNTER_END

section("ENCOUNTER_END")

Perf:Reset()
oneSession(203)

--> Reading the moment the encounter ends returns a truncated fight, so the handler
--> defers. runTimers counts rounds rather than seconds, so this proves the collect is
--> deferred at all - not that the delay is three seconds specifically.
stub.fireEvent("ENCOUNTER_END", 3513, "Fixture Boss")
check("the collect is deferred, not run inline", Perf:HasData() == false,
  "ENCOUNTER_END folded synchronously")

stub.runTimers(4)
check("the deferred collect folds the fight in", Perf:HasData() == true)
check("the encounter name is recorded", Perf.db.lastEncounter == "Fixture Boss",
  tostring(Perf.db.lastEncounter))

--> A throw inside the deferred callback must reach RO.onModuleError. Core pcalls
--> module code so one bad module cannot take the addon down, which means an error in
--> here is otherwise only a printed line and the harness would call it clean.
Perf:Reset()
oneSession(204)
local reported = {}
RO.onModuleError = function(context, err) reported[#reported + 1] = tostring(context) .. ": " .. tostring(err) end

local realCollect = Perf.CollectLatest
Perf.CollectLatest = function() error("deliberate failure") end
stub.fireEvent("ENCOUNTER_END", 3513, "Fixture Boss")
local ok = pcall(stub.runTimers, 4)
Perf.CollectLatest = realCollect

check("a throw while collecting does not escape the handler", ok, "the error propagated out")
check("and is reported through onModuleError", #reported == 1, table.concat(reported, " | "))
check("the report names what failed", reported[1] and reported[1]:find("collecting", 1, true),
  reported[1])
RO.onModuleError = nil

------------------------------------------------------------------ /roa perf

section("/roa perf")

Perf:Reset()
oneSession(205)
Perf:FoldSession(205, "Fixture", 300)

chat = {}
RO.commands.perf.fn("store")
check("perf store lists what is stored", chatHas("Gray-Illidan"), table.concat(chat, " | "))
check("perf store reports the window", chatHas("8h window"), table.concat(chat, " | "))

chat = {}
Perf:Reset()
RO.commands.perf.fn("store")
--> An empty store is the first thing a new user sees, so it has to say how to fill it
--> rather than printing an empty list.
check("an empty store explains itself", chatHas("Nothing stored"), table.concat(chat, " | "))

chat = {}
oneSession(206)
RO.commands.perf.fn("scan")
check("perf scan folds the last fight in", chatHas("folded in 2 samples"), table.concat(chat, " | "))

chat = {}
RO.commands.perf.fn("reset")
check("perf reset says so", chatHas("cleared"), table.concat(chat, " | "))
check("and actually clears", Perf:HasData() == false)

--> Bare /roa perf dumps the API. On a client with no meter it has to say that plainly
--> instead of erroring on a nil C_DamageMeter.
chat = {}
stub.setMeter({}, false)
local dumpOk = pcall(RO.commands.perf.fn, "")
check("bare perf survives a client with no meter", dumpOk, "DumpApi errored")
check("and reports the meter as unavailable", chatHas("meter available"), table.concat(chat, " | "))

chat = {}
oneSession(207)
local dumpOk2 = pcall(RO.commands.perf.fn, "")
check("bare perf survives a client with a meter", dumpOk2, "DumpApi errored")
check("and lists the sessions it found", chatHas("sessions available"), table.concat(chat, " | "))

--> An unrecognised subcommand falls through to the dump rather than silently doing
--> nothing, which is what the command table's else branch is for.
chat = {}
local junkOk = pcall(RO.commands.perf.fn, "nonsense")
check("an unknown subcommand still does something", junkOk and chatHas("meter available"),
  table.concat(chat, " | "))

------------------------------------------------------------------ done

io.write(("\n  %d passed, %d failed\n\n"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
