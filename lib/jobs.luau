--!strict
-- The pure half of Jobs: reading systemd's output, deciding each job's state,
-- ordering the list, deciding which alerts to raise, and formatting. Nothing
-- here touches `tern`, so the tests run it under the standalone `luau` CLI.

local jobs = {}

export type Kind = "failed" | "running" | "ok" | "never"

export type Job = {
	unit: string,
	name: string,
	-- `unit` encoded one-to-one into the characters a TSP node key allows.
	key: string,
	timer: string?,
	description: string,
	kind: Kind,
	-- systemd's `ActiveState`: `active`, `activating`, `failed`, …
	active: string,
	-- systemd's `SubState`: `running`, `dead`, `auto-restart`, …
	sub: string,
	-- systemd's `Result` of the last run (`success`, `exit-code`, `signal`, …).
	result: string,
	-- `ExecMainCode`: 1 exited, 2 killed, 3 dumped core.
	code: number?,
	-- `ExecMainStatus`: the exit status, or the signal when killed.
	status: number?,
	-- `NRestarts`: automatic restarts since the service was last started.
	restarts: number,
	started: number?,
	exited: number?,
	-- When the unit last became inactive or failed.
	changed: number?,
	-- The timer's next elapse.
	next: number?,
}

export type TimerInfo = { timer: string, next: number? }

export type Alert = { kind: "failed" | "recovered", job: Job }

-- Properties `systemctl show` is asked for.
jobs.SHOW_PROPS = table.concat({
	"Id",
	"Description",
	"ActiveState",
	"SubState",
	"Result",
	"ExecMainCode",
	"ExecMainStatus",
	"ExecMainStartTimestamp",
	"ExecMainExitTimestamp",
	"InactiveEnterTimestamp",
	"NRestarts",
}, ",")

-- How long a service systemd restarted must stay up to count as recovered.
jobs.SETTLED_S = 300

-- Whether `unit` is a well-formed systemd unit name this plugin may pass to
-- systemctl or journalctl: systemd's character set, a type suffix, at most
-- 255 bytes, and no leading `-` (so it can never read as an option).
function jobs.valid_unit(unit: string): boolean
	return #unit <= 255 and string.sub(unit, 1, 1) ~= "-" and string.match(unit, "^[%w:_.\\@%-]+%.%a+$") ~= nil
end

-- `unit` as a node key: letters, digits and `-` stay, every other byte
-- becomes `_` and two hex digits, so distinct units never share a key.
function jobs.node_key(unit: string): string
	return (
		string.gsub(unit, "[^%w%-]", function(c: string): string
			return string.format("_%02x", string.byte(c))
		end)
	)
end

-- The last `max` bytes of `text`, starting at a line (or, when the last line
-- alone is longer, a character) boundary, and whether anything was cut.
function jobs.tail(text: string, max: number): (string, boolean)
	if #text <= max then
		return text, false
	end
	local cut = string.sub(text, -max)
	local nl = string.find(cut, "\n", 1, true)
	if nl and nl < #cut then
		cut = string.sub(cut, nl + 1)
	else
		cut = string.gsub(cut, "^[\128-\191]+", "")
	end
	return cut, true
end

function jobs.first_lines(text: string, n: number): string
	local out = {}
	for line in string.gmatch(text, "[^\n]+") do
		table.insert(out, line)
		if #out == n then
			break
		end
	end
	return table.concat(out, "\n")
end

-- A duration the way people say it: `45s`, `9m 59s`, `12m`, `5h 3m`, `2d 4h`.
function jobs.span(seconds: number): string
	local s = math.max(0, math.floor(seconds))
	if s < 60 then
		return s .. "s"
	elseif s < 3600 then
		local m, r = s // 60, s % 60
		return if r == 0 or m >= 10 then m .. "m" else m .. "m " .. r .. "s"
	elseif s < 86400 then
		local h, m = s // 3600, (s % 3600) // 60
		return if m == 0 then h .. "h" else h .. "h " .. m .. "m"
	end
	local d, h = s // 86400, (s % 86400) // 3600
	return if h == 0 then d .. "d" else d .. "d " .. h .. "h"
end

function jobs.ago(t: number, now: number): string
	return jobs.span(now - t) .. " ago"
end

function jobs.ahead(t: number, now: number): string
	local left = t - now
	return if left <= 0 then "due" else "in " .. jobs.span(left)
end

-- Local wall-clock time: `14:02` today, `Oct 24 09:00` on another day.
function jobs.clock(t: number, now: number): string
	if os.date("%Y-%m-%d", t) == os.date("%Y-%m-%d", now) then
		return os.date("%H:%M", t)
	end
	return os.date("%b %d %H:%M", t)
end

-- Seconds since the epoch of a `--timestamp=unix` value (`@1792746004`).
function jobs.stamp(v: string?): number?
	if v == nil then
		return nil
	end
	local n = string.match(v, "^@(%d+)$")
	return if n then tonumber(n) else nil
end

-- Seconds of a `list-timers` microsecond field; nil when unset or zero.
function jobs.usec(v: any): number?
	if type(v) == "number" and v > 0 then
		return v // 1000000
	end
	return nil
end

-- `systemctl show` output: KEY=VALUE lines, one blank-line-separated block
-- per unit, keyed here by each block's `Id`.
function jobs.parse_show(text: string): { [string]: { [string]: string } }
	local units: { [string]: { [string]: string } } = {}
	local current: { [string]: string } = {}
	for line in string.gmatch(text .. "\n", "([^\n]*)\n") do
		if line == "" then
			if current.Id then
				units[current.Id] = current
			end
			current = {}
		else
			local k, v = string.match(line, "^(%w+)=(.*)$")
			if k and v then
				current[k] = v
			end
		end
	end
	if current.Id then
		units[current.Id] = current
	end
	return units
end

-- Whether `sub` is one of the states of a service that ended and that systemd
-- is about to restart: `auto-restart`, `failed-before-auto-restart`, …
local function auto_restarting(sub: string): boolean
	return string.find(sub, "auto-restart", 1, true) ~= nil
end

-- A service waiting for its automatic restart isn't running: its last run
-- failed or ended well.
function jobs.kind_of(active: string, sub: string, result: string, exited: number?): Kind
	if active == "failed" then
		return "failed"
	elseif auto_restarting(sub) then
		return if result == "success" then "ok" else "failed"
	elseif active == "activating" or active == "deactivating" or active == "reloading" then
		return "running"
	elseif active == "active" and sub == "running" then
		return "running"
	elseif exited then
		return "ok"
	end
	return "never"
end

-- What the last run ended with: `ok`, `exit 3`, `signal 9`, `timeout`, …
function jobs.outcome(job: Job): string
	if job.kind == "running" then
		return "running"
	elseif job.kind == "never" then
		return "never ran"
	elseif job.result == "success" then
		return "ok"
	elseif job.code == 1 and job.status and job.status ~= 0 then
		-- A main process that exited 0 didn't fail the job (an `ExecStartPost`
		-- did); the service's own `Result` says why.
		return "exit " .. job.status
	elseif (job.code == 2 or job.code == 3) and job.status then
		return "signal " .. job.status
	elseif job.result ~= "" then
		return job.result
	end
	return "failed"
end

-- The row's summary of the last run: `exit 3 · 8h ago`, `running 2m`.
function jobs.last_run(job: Job, now: number): string
	if job.kind == "running" then
		return if job.started then "running " .. jobs.span(now - job.started) else "running"
	elseif job.kind == "never" then
		return "never ran"
	end
	local at = job.exited or job.changed
	return jobs.outcome(job) .. (if at then " · " .. jobs.ago(at, now) else "")
end

-- The units to show from `list-timers` and failed `list-units` JSON: every
-- service a timer activates, every failed or automatically restarting service
-- no timer covers, then each unit in `watch` (the failures already toasted)
-- not listed yet, so a failed service that leaves the failed state stays in
-- view until it resolves. A service several timers activate gets the one that
-- elapses first. Malformed entries and invalid unit names are skipped.
function jobs.collect(timer_list: any, failed_list: any, watch: any): ({ string }, { [string]: TimerInfo })
	local units: { string } = {}
	local timers: { [string]: TimerInfo } = {}
	local seen: { [string]: boolean } = {}
	local function add(unit: string)
		if not seen[unit] then
			seen[unit] = true
			table.insert(units, unit)
		end
	end
	if type(timer_list) == "table" then
		for _, t in timer_list do
			if
				type(t) == "table"
				and type(t.unit) == "string"
				and type(t.activates) == "string"
				and jobs.valid_unit(t.activates)
			then
				add(t.activates)
				local info = { timer = t.unit, next = jobs.usec(t.next) }
				local prev = timers[t.activates]
				if prev == nil or (info.next and (prev.next == nil or info.next < prev.next)) then
					timers[t.activates] = info
				end
			end
		end
	end
	if type(failed_list) == "table" then
		for _, u in failed_list do
			if type(u) == "table" and type(u.unit) == "string" and jobs.valid_unit(u.unit) then
				add(u.unit)
			end
		end
	end
	if type(watch) == "table" then
		local extra: { string } = {}
		for unit in watch do
			if type(unit) == "string" and jobs.valid_unit(unit) and not seen[unit] then
				table.insert(extra, unit)
			end
		end
		table.sort(extra)
		for _, unit in extra do
			add(unit)
		end
	end
	return units, timers
end

local RANK: { [Kind]: number } = { failed = 1, running = 2, ok = 3, never = 3 }

-- Jobs from the units, their timers and `parse_show` properties: failed
-- first, then running, then by next run (unscheduled last), then by name.
-- A service no timer starts is left out unless it failed or is in `watch`.
function jobs.build(
	units: { string },
	timers: { [string]: TimerInfo },
	shown: { [string]: { [string]: string } },
	watch: { [string]: string }
): { Job }
	local list: { Job } = {}
	for _, unit in units do
		local p: { [string]: string } = shown[unit] or {}
		local t = timers[unit]
		local exited = jobs.stamp(p.ExecMainExitTimestamp)
		local kind: Kind = jobs.kind_of(p.ActiveState or "", p.SubState or "", p.Result or "", exited)
		if t == nil and kind ~= "failed" and watch[unit] == nil then
			continue
		end
		local name = string.gsub(unit, "%.service$", "")
		local key = jobs.node_key(unit)
		table.insert(list, {
			unit = unit,
			name = name,
			key = key,
			timer = if t then t.timer else nil,
			description = p.Description or "",
			kind = kind,
			active = p.ActiveState or "",
			sub = p.SubState or "",
			result = p.Result or "",
			code = tonumber(p.ExecMainCode or ""),
			status = tonumber(p.ExecMainStatus or ""),
			restarts = tonumber(p.NRestarts or "") or 0,
			started = jobs.stamp(p.ExecMainStartTimestamp),
			exited = exited,
			changed = jobs.stamp(p.InactiveEnterTimestamp),
			next = if t then t.next else nil,
		})
	end
	table.sort(list, function(a: Job, b: Job)
		if RANK[a.kind] ~= RANK[b.kind] then
			return RANK[a.kind] < RANK[b.kind]
		end
		local an, bn = a.next or math.huge, b.next or math.huge
		if an ~= bn then
			return an < bn
		end
		return a.name < b.name
	end)
	return list
end

-- Whether a run of `unit` started or ended between two polls that list it.
function jobs.ran_between(before: { Job }, after: { Job }, unit: string): boolean
	for _, old in before do
		if old.unit == unit then
			for _, new in after do
				if new.unit == unit then
					return new.started ~= old.started or new.exited ~= old.exited
				end
			end
		end
	end
	return false
end

-- Marks a `notified` stamp as a crash loop's.
local LOOP = "loop:"

-- Which alerts the new `list` raises against `notified` (unit -> the stamp of
-- the failure already alerted). Each failure alerts once, keyed by its exit
-- stamp; a job that fails again later alerts again. A crash loop alerts once:
-- its further crashes only update the stamp, and it recovers once the service
-- stayed up for `SETTLED_S`. A recovery alerts when a run that ended after the
-- alerted failure succeeded, or when a service no timer starts is up again (a
-- restarted daemon), so `systemctl reset-failed` alone is quiet. A running job
-- keeps its entry, and so does a timer's job whose runs systemd forgot (a
-- reboot); a job that disappeared drops it silently. Returns the alerts, the
-- new map and whether it changed; `notified` itself is not modified.
function jobs.transitions(
	list: { Job },
	notified: { [string]: string },
	now: number
): ({ Alert }, { [string]: string }, boolean)
	local alerts: { Alert } = {}
	local out: { [string]: string } = {}
	for unit, key in notified do
		out[unit] = key
	end
	local changed = false
	local present: { [string]: Job } = {}
	for _, job in list do
		present[job.unit] = job
		if job.kind == "failed" then
			local stamp = tostring(job.exited or job.changed or 0)
			local looping = auto_restarting(job.sub)
			local key = if looping then LOOP .. stamp else stamp
			local prev = out[job.unit]
			if prev ~= key then
				out[job.unit] = key
				changed = true
				local in_loop = prev ~= nil and string.sub(prev, 1, #LOOP) == LOOP
				if prev ~= stamp and not (in_loop and (looping or job.restarts > 0)) then
					table.insert(alerts, { kind = "failed", job = job })
				end
			end
		end
	end
	for unit, key in notified do
		local job = present[unit]
		local failed_at = tonumber((string.gsub(key, "^" .. LOOP, "")))
		if job and job.kind == "never" and job.timer and job.changed == nil then
			continue
		elseif job == nil or job.kind == "ok" or job.kind == "never" then
			out[unit] = nil
			changed = true
			if
				job
				and job.kind == "ok"
				and job.result == "success"
				and job.exited
				and failed_at
				and job.exited > failed_at
			then
				table.insert(alerts, { kind = "recovered", job = job })
			end
		elseif
			job.kind == "running"
			and job.timer == nil
			and job.active == "active"
			and (job.restarts == 0 or job.started == nil or now - job.started >= jobs.SETTLED_S)
		then
			out[unit] = nil
			changed = true
			if job.started and failed_at and job.started > failed_at then
				table.insert(alerts, { kind = "recovered", job = job })
			end
		end
	end
	return alerts, out, changed
end

-- What the block's status says while failures in `notified` are unresolved:
-- `backup failed`, `2 jobs failed`; nil without any.
function jobs.failing(notified: { [string]: string }): string?
	local count, unit = 0, ""
	for u in notified do
		count += 1
		unit = u
	end
	if count == 0 then
		return nil
	end
	return if count == 1 then string.gsub(unit, "%.service$", "") .. " failed" else count .. " jobs failed"
end

-- A toast's text and secondary line for `alert`.
function jobs.alert_text(alert: Alert, now: number): (string, string)
	local job = alert.job
	if alert.kind == "failed" then
		local at = job.exited or job.changed
		return job.name .. " failed", jobs.outcome(job) .. (if at then " · " .. jobs.clock(at, now) else "")
	end
	if job.kind == "running" then
		return job.name .. " recovered",
			"running again" .. (if job.started then " · " .. jobs.clock(job.started, now) else "")
	end
	local took = if job.started and job.exited then " in " .. jobs.span(job.exited - job.started) else ""
	return job.name .. " recovered", "ran" .. took .. (if job.exited then " · " .. jobs.clock(job.exited, now) else "")
end

function jobs.counts(list: { Job }): (number, number)
	local failed, running = 0, 0
	for _, job in list do
		if job.kind == "failed" then
			failed += 1
		elseif job.kind == "running" then
			running += 1
		end
	end
	return failed, running
end

-- The block's title: `Jobs`, `Jobs · 2 failed`, `Jobs · 1 running`.
function jobs.title(list: { Job }?): string
	if list == nil then
		return "Jobs"
	end
	local failed, running = jobs.counts(list)
	if failed > 0 then
		return "Jobs · " .. failed .. " failed"
	elseif running > 0 then
		return "Jobs · " .. running .. " running"
	end
	return "Jobs"
end

-- Whether journalctl rejected an option it is too old to know.
function jobs.unknown_option(stderr: string): boolean
	local s = string.lower(stderr)
	return string.find(s, "unrecognized option", 1, true) ~= nil
		or string.find(s, "unknown option", 1, true) ~= nil
		or string.find(s, "invalid option", 1, true) ~= nil
end

return jobs
