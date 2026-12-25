--!strict
-- Tests for lib/jobs.luau. Run with the standalone Luau CLI from the
-- repository root: `luau tests/jobs.test.luau`. Exits non-zero on failure.

local jobs = require("../lib/jobs")

type Job = jobs.Job

local failures = 0
local checks = 0

local function same(a: any, b: any): boolean
	if type(a) ~= type(b) then
		return false
	end
	if type(a) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

local function show(v: any): string
	if type(v) ~= "table" then
		return if type(v) == "string" then string.format("%q", v) else tostring(v)
	end
	local keys = {}
	for k in v do
		table.insert(keys, k)
	end
	table.sort(keys, function(x, y)
		return tostring(x) < tostring(y)
	end)
	local parts = {}
	for _, k in keys do
		table.insert(parts, tostring(k) .. "=" .. show(v[k]))
	end
	return "{" .. table.concat(parts, ", ") .. "}"
end

local function check(name: string, got: any, want: any)
	checks += 1
	if not same(got, want) then
		failures += 1
		print("FAIL " .. name .. "\n  got:  " .. show(got) .. "\n  want: " .. show(want))
	end
end

local NOW = 1792778000

local function job(over: { [string]: any }): Job
	local j: { [string]: any } = {
		unit = "backup.service",
		name = "backup",
		key = "backup_2eservice",
		timer = "backup.timer",
		description = "",
		kind = "ok",
		active = "inactive",
		result = "success",
		code = 1,
		status = 0,
		started = NOW - 100,
		exited = NOW - 40,
		changed = NOW - 40,
		next = NOW + 3600,
	}
	for k, v in over do
		j[k] = v
	end
	return (j :: any) :: Job
end

-- valid_unit ------------------------------------------------------------------

check("valid_unit plain", jobs.valid_unit("backup.service"), true)
check("valid_unit instance", jobs.valid_unit("sync@home.service"), true)
check("valid_unit escaped", jobs.valid_unit("a\\x2db.service"), true)
check("valid_unit leading dash", jobs.valid_unit("-.slice"), false)
check("valid_unit option lookalike", jobs.valid_unit("--help.service"), false)
check("valid_unit space", jobs.valid_unit("a b.service"), false)
check("valid_unit shell metachar", jobs.valid_unit("x;rm.service"), false)
check("valid_unit newline", jobs.valid_unit("x\ny.service"), false)
check("valid_unit no suffix", jobs.valid_unit("backup"), false)
check("valid_unit too long", jobs.valid_unit(string.rep("a", 250) .. ".service"), false)
check("valid_unit empty", jobs.valid_unit(""), false)

-- formatting ------------------------------------------------------------------

local spans: { { any } } = {
	{ 0, "0s" },
	{ 59, "59s" },
	{ 60, "1m" },
	{ 61, "1m 1s" },
	{ 599, "9m 59s" },
	{ 600, "10m" },
	{ 659, "10m" },
	{ 3600, "1h" },
	{ 3660, "1h 1m" },
	{ 86399, "23h 59m" },
	{ 86400, "1d" },
	{ 90000, "1d 1h" },
	{ -5, "0s" },
}
for _, case in spans do
	check("span " .. case[1], jobs.span(case[1]), case[2])
end
check("ago", jobs.ago(NOW - 90, NOW), "1m 30s ago")
check("ahead future", jobs.ahead(NOW + 90, NOW), "in 1m 30s")
check("ahead past is due", jobs.ahead(NOW - 1, NOW), "due")
check("clock today", jobs.clock(NOW, NOW), os.date("%H:%M", NOW))
check("clock other day", jobs.clock(NOW - 3 * 86400, NOW), os.date("%b %d %H:%M", NOW - 3 * 86400))
check("first_lines", jobs.first_lines("a\n\nb\nc\n", 2), "a\nb")

local colliding = { "sync@home.service", "sync_home.service", "sync.home.service", "sync:home.service" }
local keys_seen: { [string]: boolean } = {}
for _, unit in colliding do
	local key = jobs.node_key(unit)
	check("node_key charset " .. unit, string.match(key, "^[%w_%-]+$") ~= nil, true)
	check("node_key distinct " .. unit, keys_seen[key], nil)
	keys_seen[key] = true
end
check("node_key", jobs.node_key("a-b_c.service"), "a-b_5fc_2eservice")

local function tail(text: string, max: number): { any }
	local out, clipped = jobs.tail(text, max)
	return { out, clipped }
end
local function pair(a: any, b: any): { any }
	return { a, b }
end
check("tail short", tail("abc", 10), pair("abc", false))
check("tail at a line", tail("line1\nline2\nline3", 8), pair("line3", true))
check("tail at a character", tail(string.rep("é", 10), 5), pair("éé", true))
check("tail of one long last line", tail("line1\n" .. string.rep("x", 20) .. "\n", 8), pair("xxxxxxx\n", true))

-- stamps ----------------------------------------------------------------------

check("stamp", jobs.stamp("@1792746004"), 1792746004)
check("stamp empty", jobs.stamp(""), nil)
check("stamp nil", jobs.stamp(nil), nil)
check("stamp junk", jobs.stamp("@12x"), nil)
check("usec", jobs.usec(1792777440000000), 1792777440)
check("usec zero", jobs.usec(0), nil)
check("usec string", jobs.usec("5"), nil)
check("usec nil", jobs.usec(nil), nil)

-- parse_show ------------------------------------------------------------------

local shown = jobs.parse_show(table.concat({
	"Id=backup.service",
	"Description=Nightly backup = offsite",
	"ActiveState=failed",
	"",
	"Description=no id, ignored",
	"",
	"Id=sync@home.service",
	"ActiveState=inactive",
	"",
}, "\n"))
check("parse_show keys", shown["backup.service"].Description, "Nightly backup = offsite")
check("parse_show second", shown["sync@home.service"].ActiveState, "inactive")
local count = 0
for _ in shown do
	count += 1
end
check("parse_show skips blocks without Id", count, 2)
check(
	"parse_show without trailing blank",
	jobs.parse_show("Id=a.service\nResult=success")["a.service"].Result,
	"success"
)

-- kind_of and outcome ---------------------------------------------------------

check("kind failed", jobs.kind_of("failed", "failed", NOW), "failed")
check("kind activating", jobs.kind_of("activating", "start", nil), "running")
check("kind active running", jobs.kind_of("active", "running", nil), "running")
check("kind oneshot remain", jobs.kind_of("active", "exited", NOW), "ok")
check("kind done", jobs.kind_of("inactive", "dead", NOW), "ok")
check("kind never", jobs.kind_of("inactive", "dead", nil), "never")

check("outcome ok", jobs.outcome(job({})), "ok")
check("outcome exit", jobs.outcome(job({ kind = "failed", result = "exit-code", code = 1, status = 3 })), "exit 3")
check("outcome signal", jobs.outcome(job({ kind = "failed", result = "signal", code = 2, status = 9 })), "signal 9")
-- ExecMainCode 0: no process ran (a start timeout or a dependency failure).
check("outcome result", jobs.outcome(job({ kind = "failed", result = "timeout", code = 0 })), "timeout")
-- A main process that exited 0 (an `ExecStartPost` failed): the result says why.
check("outcome exit 0", jobs.outcome(job({ kind = "failed", result = "exit-code", code = 1, status = 0 })), "exit-code")
check("outcome bare", jobs.outcome(job({ kind = "failed", result = "", code = 0 })), "failed")
check("outcome never", jobs.outcome(job({ kind = "never" })), "never ran")
check(
	"last_run failed",
	jobs.last_run(job({ kind = "failed", result = "exit-code", status = 3 }), NOW),
	"exit 3 · 40s ago"
)
check("last_run running", jobs.last_run(job({ kind = "running", started = NOW - 125 }), NOW), "running 2m 5s")

-- collect -----------------------------------------------------------------------

local timer_input: { any } = {
	{ unit = "backup.timer", activates = "backup.service", next = 1792780000000000 },
	{ unit = "backup-weekly.timer", activates = "backup.service", next = 1792790000000000 },
	{ unit = "backup-unset.timer", activates = "backup.service" },
	{ unit = "idle.timer", activates = "idle.service" },
	{ unit = "idle-daily.timer", activates = "idle.service", next = 1792785000000000 },
	{ unit = "bad.timer", activates = "--evil.service" },
	{ unit = "odd.timer" },
	"not a table",
}
local failed_input: { any } = {
	{ unit = "backup.service" },
	{ unit = "web.service" },
	{ unit = "web.service" },
	{ unit = "x y.service" },
}
local units, timers = jobs.collect(timer_input, failed_input, nil)
check("collect units", units, { "backup.service", "idle.service", "web.service" })
check("collect earliest timer wins", timers["backup.service"], { timer = "backup.timer", next = 1792780000 })
check("collect scheduled beats unset", timers["idle.service"], { timer = "idle-daily.timer", next = 1792785000 })
check("collect failed has no timer", timers["web.service"], nil)
local watch: { [any]: any } = {
	["web.service"] = "1",
	["zz.service"] = "2",
	["daemon.service"] = "3",
	["--evil.service"] = "4",
	[5] = "x",
}
check(
	"collect keeps watching toasted failures",
	(jobs.collect(timer_input, failed_input, watch)),
	{ "backup.service", "idle.service", "web.service", "daemon.service", "zz.service" }
)
local none_units = jobs.collect(nil, "junk", "junk")
check("collect junk input", none_units, {})

-- build ---------------------------------------------------------------------------

local built = jobs.build({ "c.service", "a.service", "b.service", "d@x.service", "e.service" }, {
	["a.service"] = { timer = "a.timer", next = NOW + 600 },
	["b.service"] = { timer = "b.timer", next = NOW + 60 },
	["c.service"] = { timer = "c.timer", next = NOW + 30 },
	["d@x.service"] = { timer = "d.timer", next = nil },
}, {
	["a.service"] = { Id = "a.service", ActiveState = "failed", Result = "exit-code", ExecMainExitTimestamp = "@100" },
	["b.service"] = { Id = "b.service", ActiveState = "inactive", ExecMainExitTimestamp = "@200", Result = "success" },
	["c.service"] = { Id = "c.service", ActiveState = "activating", SubState = "start" },
	["d@x.service"] = { Id = "d@x.service", ActiveState = "inactive", Result = "success" },
	["e.service"] = {
		Id = "e.service",
		ActiveState = "failed",
		Result = "signal",
		ExecMainCode = "2",
		ExecMainStatus = "9",
	},
})
local order = {}
for _, j in built do
	table.insert(order, j.name .. ":" .. j.kind)
end
-- failed (scheduled before unscheduled), running, then idle by next run.
check("build order", order, { "a:failed", "e:failed", "c:running", "b:ok", "d@x:never" })
check("build key", built[5].key, jobs.node_key("d@x.service"))
check("build active state", built[1].active, "failed")
check("build exit stamp", built[1].exited, 100)
check("build signal", jobs.outcome(built[2]), "signal 9")
check("build missing show block", jobs.build({ "z.service" }, {}, {})[1].kind, "never")

-- ran_between -------------------------------------------------------------------

local idle = job({})
local begun = job({ kind = "running", active = "active", started = NOW })
begun.exited = nil
local ended = job({ started = NOW, exited = NOW + 5 })
check("ran_between nothing new", jobs.ran_between({ idle }, { job({ next = NOW + 9 }) }, "backup.service"), false)
check("ran_between a run started", jobs.ran_between({ idle }, { begun }, "backup.service"), true)
check("ran_between a run ended", jobs.ran_between({ begun }, { ended }, "backup.service"), true)
check("ran_between another unit", jobs.ran_between({ idle }, { begun }, "web.service"), false)
check("ran_between newly listed", jobs.ran_between({}, { begun }, "backup.service"), false)

-- transitions -----------------------------------------------------------------

local failed = job({ kind = "failed", result = "exit-code", status = 3, exited = NOW - 40 })
local stored = {}
local alerts, notified, changed = jobs.transitions({ failed }, stored)
check("new failure alerts", #alerts, 1)
check("new failure kind", alerts[1].kind, "failed")
check("new failure recorded", notified, { ["backup.service"] = tostring(NOW - 40) })
check("new failure changed", changed, true)
check("transitions does not modify its input", stored, {})

alerts, notified, changed = jobs.transitions({ failed }, notified)
check("same failure is quiet", #alerts, 0)
check("same failure unchanged", changed, false)

local again = job({ kind = "failed", result = "exit-code", status = 1, exited = NOW - 5 })
alerts, notified = jobs.transitions({ again }, notified)
check("a later failure alerts again", #alerts, 1)

local rerun = job({ kind = "running", active = "active", exited = NOW - 5 })
alerts, notified, changed = jobs.transitions({ rerun }, notified)
check("running keeps the entry", notified["backup.service"], tostring(NOW - 5))
check("running is quiet", #alerts, 0)

-- A service no timer starts (a daemon) recovers once it is up again; one
-- still activating (a oneshot) keeps waiting for its result.
local up = job({ kind = "running", active = "active", started = NOW - 2 })
up.timer = nil
local up_alerts, up_notified = jobs.transitions({ up }, notified)
check("a timerless service up again recovers", #up_alerts, 1)
check("a timerless service up again clears the entry", up_notified, {})
local starting = job({ kind = "running", active = "activating", started = NOW - 2 })
starting.timer = nil
local starting_alerts, starting_notified = jobs.transitions({ starting }, notified)
check("a timerless oneshot still running is quiet", #starting_alerts, 0)
check("a timerless oneshot keeps the entry", starting_notified, notified)

local reset = job({ kind = "ok", exited = NOW - 5 })
local reset_alerts, reset_notified = jobs.transitions({ reset }, notified)
check("reset-failed is not a recovery", #reset_alerts, 0)
check("reset-failed clears the entry", reset_notified, {})

local recovered = job({ kind = "ok", exited = NOW })
alerts, notified = jobs.transitions({ recovered }, notified)
check("a later success recovers", #alerts, 1)
check("recovery kind", alerts[1].kind, "recovered")
check("recovery clears the entry", notified, {})

-- systemd forgets past runs when the user manager restarts.
local entry = { ["backup.service"] = tostring(NOW - 5) }
local forgotten = job({ kind = "never" })
forgotten.started, forgotten.exited, forgotten.changed = nil, nil, nil
alerts, notified, changed = jobs.transitions({ forgotten }, entry)
check("a reboot is quiet", #alerts, 0)
check("a reboot keeps a timer job's failure", notified, entry)
check("a reboot changes nothing", changed, false)
alerts = jobs.transitions({ recovered }, notified)
check("a success after a reboot recovers", #alerts, 1)
-- No process ran before the failure (a dependency failed), then reset-failed.
local unstarted = job({ kind = "never", changed = NOW - 5 })
unstarted.started, unstarted.exited = nil, nil
alerts, notified = jobs.transitions({ unstarted }, entry)
check("reset-failed without a run is quiet", #alerts, 0)
check("reset-failed without a run clears the entry", notified, {})

alerts, notified, changed = jobs.transitions({}, { ["gone.service"] = "5" })
check("a vanished unit is dropped quietly", #alerts, 0)
check("a vanished unit is dropped", notified, {})
check("a vanished unit counts as a change", changed, true)

-- toasts, titles, journalctl ----------------------------------------------------

local text, sub = jobs.alert_text({ kind = "failed", job = failed }, NOW)
check("failure toast", { text, sub }, { "backup failed", "exit 3 · " .. jobs.clock(NOW - 40, NOW) })
text, sub = jobs.alert_text({ kind = "recovered", job = job({ started = NOW - 1080, exited = NOW }) }, NOW)
check("recovery toast", { text, sub }, { "backup recovered", "ran in 18m · " .. jobs.clock(NOW, NOW) })
text, sub = jobs.alert_text({ kind = "recovered", job = up }, NOW)
check("running-again toast", { text, sub }, { "backup recovered", "running again · " .. jobs.clock(NOW - 2, NOW) })

check("title loading", jobs.title(nil), "Jobs")
check("title failed", jobs.title({ failed, rerun }), "Jobs · 1 failed")
check("title running", jobs.title({ rerun, reset }), "Jobs · 1 running")
check("title calm", jobs.title({ reset }), "Jobs")

check("unknown option", jobs.unknown_option("journalctl: unrecognized option '--invocation=0'"), true)
check("other journalctl error", jobs.unknown_option("No journal files were found."), false)

print(string.format("%d checks, %d failed", checks, failures))
if failures > 0 then
	error("tests failed", 0)
end
