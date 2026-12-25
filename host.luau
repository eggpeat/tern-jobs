--!strict
-- The `list` block: every systemd --user timer on this host with the service
-- it runs, plus any user service that failed or keeps crashing. One poller
-- serves every open block: it reads systemd once a minute (every 15 s while a
-- job runs), toasts when a job newly fails or recovers, and stops when no
-- block is open.
--
-- Toasts need an open Jobs block: a host plugin can only toast through a
-- block's cx. The session daemon keeps the block, and its poller, running
-- while no window shows it. A toast raised with no window attached is lost,
-- so each block's status also says `error` until every failure resolved.
--
-- Keys: ↑/↓ (or k/j) move, Home/End jump, Enter (or l) shows or hides the
-- selected job's last-run log, s then y starts the job now, r refreshes, Esc
-- closes the log.
--
-- Everything runs as argv (no shell): `systemctl --user` list-timers,
-- list-units, show and start, and `journalctl --user`.

local jobs = require("./lib/jobs")

type Job = jobs.Job

local ui = tern.ui

local POLL_MS = 60 * 1000
local BUSY_POLL_MS = 15 * 1000
local AFTER_START_MS = 1500
local RUN_TIMEOUT_MS = 20 * 1000
local CONFIRM_MS = 5000
-- A block registers in `init` before the daemon lists its pane.
local YOUNG_MS = 2000
local LOG_LINES = 80
-- The log view keeps this much of journalctl's output, from the end.
local LOG_BYTES = 64 * 1024
-- kv: unit -> exit stamp of the failure already toasted.
local NOTIFIED = "notified"

local SYSTEMCTL = "systemctl"
local JOURNALCTL = "journalctl"
-- Plain output from systemd's tools, whatever the daemon's environment says.
-- Untranslated messages let `jobs.unknown_option` read journalctl's errors.
local TOOL_ENV = { SYSTEMD_COLORS = "0", SYSTEMD_PAGER = "", SYSTEMD_URLIFY = "0", LC_ALL = "C.UTF-8" }

type Problem = { text: string, detail: string? }

type Model = {
	jobs: { Job }?,
	fetched: number?,
	loading: boolean,
	problem: Problem?,
	-- The unresolved failures' status line, "" without any; nil before the
	-- first poll.
	failing: string?,
	timer: TimerHandle?,
	-- When the pending poll fires, in `tern.now()` milliseconds.
	due: number,
}

type Log = {
	unit: string,
	text: string?,
	clipped: boolean,
	loading: boolean,
	problem: string?,
	all_runs: boolean,
}

type Note = { text: string, tone: string }

type State = {
	cx: BlockCx,
	since: number,
	cursor: string?,
	log: Log?,
	-- The log journalctl is reading, shown or not.
	reading: Log?,
	confirm: { unit: string, at: number }?,
	note: Note?,
	-- The `model.failing` this block's status last said.
	status: string?,
}

local model: Model = { jobs = nil, fetched = nil, loading = false, problem = nil, failing = nil, timer = nil, due = 0 }
local blocks: { [number]: State } = {}

local function job_list(): { Job }
	return model.jobs or {}
end

-- Liveness ---------------------------------------------------------------

local function listed(): { [number]: boolean }
	local live: { [number]: boolean } = {}
	for _, p in tern.pane.list() do
		live[p.pane] = true
	end
	return live
end

-- Open blocks, oldest pane first; forgets blocks whose pane is gone.
local function open_blocks(): { State }
	local live = listed()
	local now = tern.now()
	local out: { State } = {}
	for pane, state in blocks do
		if live[pane] or now - state.since < YOUNG_MS then
			table.insert(out, state)
		else
			blocks[pane] = nil
		end
	end
	table.sort(out, function(a: State, b: State)
		return a.cx.pane < b.cx.pane
	end)
	return out
end

-- Whether `state` is still this pane's block run (Restart reuses the pane id).
local function alive(state: State): boolean
	if blocks[state.cx.pane] ~= state then
		return false
	end
	if tern.now() - state.since < YOUNG_MS then
		return true
	end
	return listed()[state.cx.pane] == true
end

local function render_all()
	for _, state in open_blocks() do
		state.cx:render()
	end
end

-- Running systemd's tools --------------------------------------------------

local function run(argv: { string }, done: (ProcessResult) -> ()): string?
	local ok, err = pcall(function()
		tern.process.run(argv, { timeout_ms = RUN_TIMEOUT_MS, env = TOOL_ENV }, function(result: ProcessResult, _)
			done(result)
		end)
	end)
	return if ok then nil else tostring(err)
end

local function failure(what: string, result: ProcessResult): Problem
	if result.timed_out then
		return { text = what .. " did not answer within " .. RUN_TIMEOUT_MS // 1000 .. " seconds." }
	end
	return { text = what .. " exited with status " .. result.status .. ".", detail = jobs.first_lines(result.stderr, 6) }
end

local function spawn_problem(err: string): Problem
	return { text = "Tern could not start systemctl.", detail = err }
end

local function decode(stdout: string): any
	local ok, data = pcall(tern.json.decode, stdout)
	return if ok and type(data) == "table" then data else nil
end

-- The `notified` map; empty when unset or unreadable.
local function stored_notified(): { [string]: string }
	local ok, stored = pcall(tern.kv.get, NOTIFIED)
	return if ok and type(stored) == "table" then stored else {}
end

local function show_status(state: State)
	local failing = model.failing
	if failing == nil or failing == state.status then
		return
	end
	state.status = failing
	if failing == "" then
		state.cx:status(nil)
	else
		state.cx:status("error", { msg = failing })
	end
end

-- Toasts each new failure and recovery through the oldest open block, and
-- sets every block's status. With no block left to toast through, nothing is
-- recorded, so the next poll after a block opens raises the same alerts.
local function notify(list: { Job })
	local open = open_blocks()
	local target = open[1]
	if target == nil then
		return
	end
	local now = os.time()
	local alerts, updated, changed = jobs.transitions(list, stored_notified(), now)
	for _, alert in alerts do
		local text, sub = jobs.alert_text(alert, now)
		target.cx:toast(if alert.kind == "failed" then "error" else "success", text, sub)
	end
	if changed then
		pcall(tern.kv.set, NOTIFIED, updated)
	end
	model.failing = jobs.failing(updated) or ""
	for _, state in open do
		show_status(state)
	end
end

local schedule: () -> ()
local load_log: (state: State, unit: string) -> ()

-- Reads each open log again when its job ran since the list `before`.
local function refresh_logs(before: { Job }, list: { Job })
	for _, state in open_blocks() do
		local log = state.log
		if log and jobs.ran_between(before, list, log.unit) then
			-- A read in flight may have missed the new run.
			state.reading = nil
			load_log(state, log.unit)
		end
	end
end

local function finish(list: { Job }?, problem: Problem?)
	model.loading = false
	if list then
		refresh_logs(job_list(), list)
		model.jobs = list
		model.fetched = os.time()
		model.problem = nil
		notify(list)
	else
		model.problem = problem
	end
	render_all()
	schedule()
end

local function read_show(units: { string }, timers: { [string]: jobs.TimerInfo }, watch: { [string]: string })
	local argv =
		{ SYSTEMCTL, "--user", "show", "--timestamp=unix", "--no-pager", "--property=" .. jobs.SHOW_PROPS, "--" }
	for _, u in units do
		table.insert(argv, u)
	end
	local err = run(argv, function(result)
		if result.status ~= 0 then
			return finish(nil, failure("systemctl show", result))
		end
		finish(jobs.build(units, timers, jobs.parse_show(result.stdout), watch), nil)
	end)
	if err then
		finish(nil, spawn_problem(err))
	end
end

local function read_failed(timer_list: any)
	local argv = {
		SYSTEMCTL,
		"--user",
		"list-units",
		"--all",
		"--type=service",
		"--state=failed,auto-restart,auto-restart-queued",
		"--output=json",
		"--no-pager",
	}
	local err = run(argv, function(result)
		if result.status ~= 0 then
			return finish(nil, failure("systemctl list-units", result))
		end
		local failed_list = decode(result.stdout)
		if failed_list == nil then
			return finish(nil, {
				text = "systemctl list-units printed something other than JSON.",
				detail = jobs.first_lines(result.stdout, 4),
			})
		end
		local watch = stored_notified()
		local units, timers = jobs.collect(timer_list, failed_list, watch)
		if #units == 0 then
			return finish({}, nil)
		end
		read_show(units, timers, watch)
	end)
	if err then
		finish(nil, spawn_problem(err))
	end
end

-- Reads timers, then failed and restarting services, then the properties of
-- every job.
local function refresh()
	if model.loading or #open_blocks() == 0 then
		return
	end
	if tern.runtime.os ~= "linux" then
		return finish(nil, {
			text = "Jobs reads systemd user units, so it works only where the panes run on Linux; this host is "
				.. tern.runtime.os
				.. ".",
		})
	end
	model.loading = true
	local err = run({ SYSTEMCTL, "--user", "list-timers", "--all", "--output=json", "--no-pager" }, function(result)
		if result.status ~= 0 then
			return finish(nil, failure("systemctl list-timers", result))
		end
		local timer_list = decode(result.stdout)
		if timer_list == nil then
			return finish(nil, {
				text = "systemctl list-timers printed something other than JSON.",
				detail = jobs.first_lines(result.stdout, 4),
			})
		end
		read_failed(timer_list)
	end)
	if err then
		finish(nil, spawn_problem(err))
	end
end

-- Replaces the pending poll with one `ms` from now.
local function soon(ms: number)
	if model.timer then
		model.timer:cancel()
	end
	model.due = tern.now() + ms
	model.timer = tern.timer(ms, function()
		model.timer = nil
		refresh()
	end)
end

-- One pending poll while any block is open: every minute, or every 15 s
-- while a job runs. A pending poll due sooner stays.
schedule = function()
	if #open_blocks() == 0 or tern.runtime.os ~= "linux" then
		return
	end
	local _, running = jobs.counts(job_list())
	local ms = if running > 0 then BUSY_POLL_MS else POLL_MS
	if model.timer and model.due <= tern.now() + ms then
		return
	end
	soon(ms)
end

-- Actions ------------------------------------------------------------------

local function selected(state: State): (Job?, number)
	local list = job_list()
	for i, job in list do
		if job.unit == state.cursor then
			return job, i
		end
	end
	if list[1] then
		state.cursor = list[1].unit
		return list[1], 1
	end
	return nil, 0
end

-- The selected unit's journal: its last run where journalctl knows
-- `--invocation` (systemd 257+), else its most recent lines. A read of the
-- same unit still in flight is reused, so a held key can't pile them up.
load_log = function(state: State, unit: string)
	if not jobs.valid_unit(unit) then
		state.log = nil
		return
	end
	local reading = state.reading
	if reading and reading.unit == unit then
		state.log = reading
		return
	end
	local log: Log = { unit = unit, text = nil, clipped = false, loading = true, problem = nil, all_runs = false }
	state.log = log
	state.reading = log
	local function done()
		log.loading = false
		if state.reading == log then
			state.reading = nil
		end
	end
	local function query(last_run_only: boolean)
		local argv = { JOURNALCTL, "--user", "--unit=" .. unit }
		if last_run_only then
			table.insert(argv, "--invocation=0")
		end
		for _, a in { "--lines=" .. LOG_LINES, "--no-pager", "--no-hostname", "--output=short-iso" } do
			table.insert(argv, a)
		end
		local err = run(argv, function(result)
			if not alive(state) or state.log ~= log then
				return done()
			end
			if result.status ~= 0 and last_run_only and jobs.unknown_option(result.stderr) then
				log.all_runs = true
				return query(false)
			end
			done()
			if result.status ~= 0 then
				log.problem = jobs.first_lines(result.stderr, 3)
				if log.problem == "" then
					log.problem = "journalctl exited with status " .. result.status .. "."
				end
			else
				log.text, log.clipped = jobs.tail(result.stdout, LOG_BYTES)
			end
			state.cx:render()
		end)
		if err then
			done()
			log.problem = err
		end
	end
	query(true)
end

local function start(state: State, job: Job)
	if not jobs.valid_unit(job.unit) then
		return
	end
	local err = run({ SYSTEMCTL, "--user", "start", "--no-block", "--", job.unit }, function(result)
		if not alive(state) then
			return
		end
		if result.status == 0 then
			state.note = { text = "Started " .. job.name, tone = "success" }
			soon(AFTER_START_MS)
		else
			state.note =
				{ text = "Could not start " .. job.name .. ": " .. jobs.first_lines(result.stderr, 1), tone = "error" }
		end
		state.cx:render()
	end)
	if err then
		state.note = { text = "Could not start " .. job.name .. ": " .. err, tone = "error" }
	end
end

-- Views --------------------------------------------------------------------

local LIST_ID = "main.jobs."
local ICON: { [jobs.Kind]: string } = { failed = "x", running = "activity", ok = "check", never = "clock" }
local TONE: { [jobs.Kind]: string } = { failed = "error", running = "pending", ok = "neutral", never = "muted" }

local function button(label: string, act: string, tone: string): Node
	local node = ui.badge(label, tone)
	local p: { [string]: any } = node.p or {}
	p.actions = { click = act }
	node.p = p
	return node
end

local function problem_view(problem: Problem): Node
	local children: { Node } = { ui.text({ ui.span(problem.text), ui.span("  Press r to try again.", "muted") }) }
	if problem.detail and problem.detail ~= "" then
		table.insert(children, ui.code(problem.detail))
	end
	table.insert(children, ui.row({ button("Retry", "retry", "accent") }))
	local card = ui.card({ ui.span("Could not read systemd jobs", "strong") }, children)
	local p: { [string]: any } = card.p or {}
	p.tone = "error"
	card.p = p
	return card
end

local function list_view(state: State, list: { Job }): Node
	local now = os.time()
	local items: { Item } = {}
	for _, job in list do
		local value: { Span | string } = if job.next
			then { ui.span("next ", "muted"), ui.span(jobs.ahead(job.next, now), "num") }
			else { ui.span("no timer", "dim") }
		table.insert(items, {
			label = { ui.span(job.name, if job.kind == "failed" then "strong error" else "strong") },
			detail = { ui.span(jobs.last_run(job, now), if job.kind == "failed" then "error" else "muted") },
			value = value,
			icon = ICON[job.kind],
			tone = TONE[job.kind],
		})
	end
	local node = ui.list(items)
	local kids = node.c or {}
	for i, job in list do
		local p: { [string]: any } = kids[i].p or {}
		p.key = job.key
		kids[i].p = p
	end
	local cursor = selected(state)
	local p: { [string]: any } = node.p or {}
	p.key = "jobs"
	p.selected = if cursor then LIST_ID .. cursor.key else nil
	p.empty = { ui.span("No systemd --user timers or failed services on this host.", "muted") }
	p.max = { lines = math.max(4, math.floor((state.cx.rows - 6) * 0.45)) }
	node.p = p
	return node
end

local function fact(name: string, value: Spans): { Spans }
	return { name, value }
end

local function detail_view(state: State, job: Job): Node
	local now = os.time()
	local facts: { { Spans } } = { fact("Unit", { ui.span(job.unit, "code") }) }
	if job.description ~= "" then
		table.insert(facts, fact("Description", job.description))
	end
	if job.started then
		table.insert(
			facts,
			fact("Last start", jobs.clock(job.started, now) .. "  (" .. jobs.ago(job.started, now) .. ")")
		)
	end
	if job.started and job.exited and job.exited >= job.started then
		table.insert(facts, fact("Took", jobs.span(job.exited - job.started)))
	end
	local result_style = if job.kind == "failed" then "error" elseif job.kind == "ok" then "success" else "muted"
	table.insert(facts, fact("Result", { ui.span(jobs.outcome(job), result_style) }))
	table.insert(
		facts,
		fact(
			"Next run",
			if job.next then jobs.clock(job.next, now) .. "  (" .. jobs.ahead(job.next, now) .. ")" else "no timer"
		)
	)
	if job.timer then
		table.insert(facts, fact("Timer", { ui.span(job.timer, "code") }))
	end
	local children: { Node } = { ui.kv(facts) }
	local log = state.log
	if log and log.unit == job.unit then
		if log.loading then
			table.insert(children, ui.progress(nil, "Reading the journal…"))
		elseif log.problem then
			table.insert(children, ui.text({ ui.span(log.problem, "warning") }))
		elseif log.text and log.text ~= "" then
			if log.all_runs then
				table.insert(
					children,
					ui.text({ ui.span("Recent lines from every run: this journalctl has no --invocation.", "muted") })
				)
			end
			if log.clipped then
				table.insert(
					children,
					ui.text({ ui.span("The last " .. LOG_BYTES // 1024 .. " KB of the log.", "muted") })
				)
			end
			table.insert(children, ui.code(log.text))
		else
			table.insert(children, ui.text({ ui.span("The journal has nothing for its last run.", "muted") }))
		end
	else
		table.insert(children, ui.text({ ui.span("⏎ shows the last run's log", "dim") }))
	end
	local card = ui.card({ ui.span(job.name, "strong") }, children)
	local p: { [string]: any } = card.p or {}
	p.key = "detail"
	if job.kind == "failed" then
		p.tone = "error"
	end
	card.p = p
	return card
end

local function dock_view(state: State, list: { Job }): Node
	local failed, running = jobs.counts(list)
	local status: { Span | string } = { ui.span(#list .. " jobs", "strong") }
	if failed > 0 then
		table.insert(status, ui.span("  " .. failed .. " failed", "error"))
	end
	if running > 0 then
		table.insert(status, ui.span("  " .. running .. " running", "accent"))
	end
	if model.loading then
		table.insert(status, ui.span("  refreshing…", "muted"))
	elseif model.fetched then
		table.insert(status, ui.span("  updated " .. os.date("%H:%M", model.fetched), "muted"))
	end
	local lines: { Node } = { ui.text(status) }
	local problem = model.problem
	if problem then
		table.insert(lines, ui.text({ ui.span(problem.text, "warning"), ui.span("  showing the last list", "muted") }))
	end
	local confirm = state.confirm
	if confirm and tern.now() - confirm.at <= CONFIRM_MS then
		table.insert(lines, ui.text({ ui.span("Press y to start " .. confirm.unit .. " now", "warning") }))
	elseif state.note then
		table.insert(lines, ui.text({ ui.span(state.note.text, state.note.tone) }))
	end
	table.insert(
		lines,
		ui.text({ ui.span("↑↓ move  ⏎ log  s then y: start now  r refresh  esc close log", "dim") })
	)
	return ui.col({ ui.lines(lines) })
end

-- Key and event handlers ---------------------------------------------------

local function pick(state: State, unit: string)
	if unit ~= state.cursor then
		state.cursor = unit
		state.confirm = nil
		state.note = nil
	end
end

local function move(state: State, to: number)
	local list = job_list()
	local job = list[math.clamp(to, 1, math.max(1, #list))]
	if job then
		pick(state, job.unit)
	end
end

local function toggle_log(state: State)
	local job = selected(state)
	if not job then
		return
	end
	if state.log and state.log.unit == job.unit then
		state.log = nil
	else
		load_log(state, job.unit)
	end
end

-- The start waiting for its `y`, if it is still the selected job's and fresh.
local function asked(state: State): Job?
	local job = selected(state)
	local c = state.confirm
	return if job and c and c.unit == job.unit and tern.now() - c.at <= CONFIRM_MS then job else nil
end

-- Asks for a `y`, not a second `s`: a held key arrives as repeated presses.
local function ask_start(state: State)
	local job = selected(state)
	if not job or asked(state) then
		return
	end
	local ask = { unit = job.unit, at = tern.now() }
	state.confirm = ask
	state.note = nil
	tern.timer(CONFIRM_MS + 50, function()
		if alive(state) and state.confirm == ask then
			state.confirm = nil
			state.cx:render()
		end
	end)
end

local function confirm_start(state: State): boolean
	local job = asked(state)
	if not job then
		return false
	end
	state.confirm = nil
	start(state, job)
	return true
end

local function refresh_now(state: State)
	refresh()
	local log = state.log
	if log then
		load_log(state, log.unit)
	end
end

tern.block.define("list", {
	init = function(cx: BlockCx, _args: { string }, saved: any): State
		local state: State = {
			cx = cx,
			since = tern.now(),
			cursor = if type(saved) == "table" and type(saved.cursor) == "string" then saved.cursor else nil,
			log = nil,
			reading = nil,
			confirm = nil,
			note = nil,
			status = nil,
		}
		blocks[cx.pane] = state
		show_status(state)
		if type(saved) == "table" and type(saved.log) == "string" then
			load_log(state, saved.log)
		end
		if model.jobs == nil or model.fetched == nil or os.time() - model.fetched > 30 then
			refresh()
		end
		schedule()
		return state
	end,

	title = function(_state: State): string?
		return jobs.title(model.jobs)
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local list = model.jobs
		if list == nil then
			local problem = model.problem
			if problem then
				return { main = ui.col({ problem_view(problem) }) }
			end
			return { main = ui.col({ ui.progress(nil, "Reading systemd jobs…") }) }
		end
		local parts: { Node } = { list_view(state, list) }
		local job = selected(state)
		if job then
			table.insert(parts, detail_view(state, job))
		end
		return { main = ui.col(parts), dock = dock_view(state, list) }
	end,

	key = function(state: State, key: Key, _cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local _, i = selected(state)
		local k = key.text or key.name
		if key.name == "up" or k == "k" then
			move(state, i - 1)
		elseif key.name == "down" or k == "j" then
			move(state, i + 1)
		elseif key.name == "page_up" then
			move(state, i - 10)
		elseif key.name == "page_down" then
			move(state, i + 10)
		elseif key.name == "home" or k == "g" then
			move(state, 1)
		elseif key.name == "end" or k == "G" then
			move(state, #job_list())
		elseif key.name == "enter" or k == "l" then
			toggle_log(state)
		elseif key.name == "escape" then
			if state.log == nil and state.confirm == nil then
				return false
			end
			state.log = nil
			state.confirm = nil
		elseif k == "s" then
			ask_start(state)
		elseif k == "y" then
			return confirm_start(state)
		elseif k == "r" then
			refresh_now(state)
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, _cx: BlockCx)
		if ev.ev == "action" and ev.act == "retry" then
			refresh_now(state)
		elseif (ev.ev == "select" or ev.ev == "activate") and type(ev.item) == "string" then
			local key = string.sub(ev.item, #LIST_ID + 1)
			for _, job in job_list() do
				if job.key == key then
					pick(state, job.unit)
					break
				end
			end
			if ev.ev == "activate" then
				toggle_log(state)
			end
		end
	end,

	save = function(state: State): any
		local log = state.log
		return { cursor = state.cursor, log = if log then log.unit else nil }
	end,
})
