local M = {}

---@type string?
local DIR_LOG = vim.fn.stdpath("log")
local FNAME_LOG = DIR_LOG .. "/cartographer.log"
local FNAME_LOG_NOTFOUND = DIR_LOG .. "/cartographer_rejects.log"
DIR_LOG = nil

---@class Timestamps
---@field earliest integer Unix timestamp
---@field latest integer Unix timestamp
---@field uses integer Accumulated use count
---@field uses_this_session integer? Use count

---@class ScriptTypeEntries
---@field command { [string]: Timestamps } Keyed by command name
---@field mapping { [string]: Timestamps } Keyed by mapping lhs (key-notation)
---@field abbrev  { [string]: Timestamps }? Keyed by abbreviation lhs

---@class UsageStat
---@field uses     integer
---@field earliest integer?
---@field latest   integer?

---@class UsageSummaryEntry
---@field mapping { [string]: UsageStat }?
---@field command { [string]: UsageStat }?

---@alias UsageSummary { [string]: UsageSummaryEntry }

---@alias HookType "command" | "mapping" | "abbrev"

---@class KnownTypeEntries
---@field command { [string]: true } Known command names
---@field mapping { [string]: true } Known mapping lhs (key-notation)
---@field abbrev  { [string]: true }? Known (insert-mode) abbrev lhs

-- Forward declarations
---@type fun(sid: integer, default: boolean|nil): string?
local scriptname
---@type fun(sid: integer, ty: HookType, entry: string)
local log_timestamp
---@type fun(map: { [integer]: any }, sid: integer, ty: HookType): table
local log_entry
---@type fun(sid: integer, ty: HookType, desc: string): Timestamps
local log_create
---@type fun(sid: integer, type: HookType, desc: string)
local log_known
---@type fun(tbl: table, filename: string): boolean
local save_table
---@type fun(filename: string): table?
local load_table
---@type fun(fname: string, home: string): integer?
local fname_to_sid
---@type fun(msg: string)
local emit_err
---@type fun(ty: HookType, key: string): boolean
local is_excluded
---@type fun()
local rebuild_lookups
---@type fun(ev: table)
local handle_atom
---@type fun(tbl: { [integer|string]: ScriptTypeEntries }, has_sid: boolean)
local show_entries
---@type fun(fname: string, vimruntime: string?): boolean
local is_runtime_script

---@type { [integer]: ScriptTypeEntries }
local scriptlog = {} --[[
	{
		[sid] = {
			command = {
				[name] = Timestamps
			},
			mapping = {
				[lhs] = Timestamps
			}
		}
	}

	Timestamps = {
		earliest = <timestamp>
		latest = <timestamp>
		uses = number
		uses_this_session = number | nil
	}
]]

---@type { [integer]: KnownTypeEntries }
-- Everything currently known to be trackable, grouped by script-id.
local known = {}

---@type { [HookType]: { [string]: true } }
-- User opt-outs via `:CartographerUnhook <type> <name>`.
local excluded = { command = {}, mapping = {}, abbrev = {} }

---@type { [HookType]: boolean }
-- Set by `:CartographerUnhook` with no args; cleared by `:CartographerHook` with no args.
local disabled = { command = false, mapping = false, abbrev = false }

---@type { [string]: true }
-- Cartographer's own commands: never tracked, so they don't show up in their own report.
local OWN_COMMANDS = {
	CartographerLog = true,
	CartographerHook = true,
	CartographerUnhook = true,
	CartographerDontSave = true,
	CartographerRejects = true,
}

---@type boolean
local autocmd_installed = false

---@type { [string]: integer }     -- command name -> sid
local cmd_lookup = {}
---@type { [string]: integer }     -- mapping lhs (key-notation) -> sid
local mapping_lookup = {}
---@type { [string]: { sid: integer, rhs: string? } } -- abbrev lhs -> { sid, rhs }
local abbrev_lookup = {}

---@type { [string]: ScriptTypeEntries }
local scripts_gone = {} -- { [fname] = <types> }
---@type boolean
local drop_scripts_gone = false

---@param ty  HookType
---@param key string Command name or mapping/abbrev lhs
---@return boolean
function is_excluded(ty, key)
	return excluded[ty][key] == true
end

---@param lhs string
---@return boolean
local function is_plug_mapping(lhs)
	return lhs:match("^<Plug>") ~= nil
end

---@param map { [integer]: any }
---@param sid integer
---@param ty  HookType
---@return table
function log_entry(map, sid, ty)
	local log = map[sid]
	if not log then
		log = {}
		map[sid] = log
	end
	local t = log[ty]
	if not t then
		t = {}
		log[ty] = t
	end
	return t
end

---@param sid  integer
---@param type HookType
---@param desc string Command name or mapping/abbrev lhs
---@return nil
function log_known(sid, type, desc)
	local entry = log_entry(known, sid, type)
	entry[desc] = true
end

---@param sid  integer
---@param ty   HookType
---@param desc string Command name or mapping lhs
---@return Timestamps
function log_create(sid, ty, desc)
	local entry = log_entry(scriptlog, sid, ty)
	local ent = entry[desc]
	if not ent then
		ent = { uses = 0 } -- we don't set uses_this_session here, leave it as nil
		entry[desc] = ent
	end
	return ent
end

---@param sid   integer
---@param ty    HookType
---@param entry string Command name or mapping/abbrev lhs
---@return nil
function log_timestamp(sid, ty, entry)
	local ent = log_create(sid, ty, entry)

	local now = os.time()
	if not ent.earliest then
		ent.earliest = now
	end
	ent.latest = now
	ent.uses = ent.uses + 1
	ent.uses_this_session = (ent.uses_this_session or 0) + 1
end

---@param sid integer   Script ID (from `getscriptinfo`)
---@param default boolean|nil When `true`, return `"<builtin?>"` for unknown SIDs instead of `nil`
---@return string?      Script path, or `nil` / `"<builtin?>"` for unresolvable SIDs
function scriptname(sid, default)
	if sid > 0 then
		return vim.fn.getscriptinfo { sid = sid }[1].name
	end
	return default and "<builtin?>" or nil
end

---@param tbl      table
---@param filename string
---@return boolean success `true` if the file was written successfully
function save_table(tbl, filename)
	local file = io.open(filename, "w")
	if not file then
		return false
	end
	file:write(vim.json.encode(tbl))
	file:close()
	return true
end

---@param filename string
---@return table? decoded table, or `nil` if the file could not be opened
function load_table(filename)
	local file = io.open(filename, "r")
	if not file then
		return nil
	end
	local content = file:read("*a")
	file:close()
	local ok, x = pcall(vim.json.decode, content)
	if not ok then
		emit_err(("Cartographer: error parsing %q: %s"):format(filename, x))
		return nil
	end
	return x
end

---@param fname string  Absolute or `~/`-prefixed path to the script
---@param home  string  Expanded home directory (used to resolve `~/`)
---@return integer?     The SID, or `nil` if the script is not loaded
function fname_to_sid(fname, home)
	fname = fname:gsub("^~/", home, 1)

	local info = vim.fn.getscriptinfo { name = "^" .. fname .. "$" } -- not perfect
	for _, script in pairs(info) do
		if script.name == fname then
			return script.sid --[[@as integer]] -- actually integer
		end
	end
end

---@param msg string
---@return nil
function emit_err(msg) -- can't handle single quotes
	vim.cmd.echohl("Error")
	vim.cmd.echom(("'%s'"):format(msg))
	vim.cmd.echohl("None")
end

---@param fname      string
---@param vimruntime string? Defaults to `vim.env.VIMRUNTIME`
---@return boolean
function is_runtime_script(fname, vimruntime)
	if vimruntime == nil then
		vimruntime = vim.env.VIMRUNTIME
	end

	return fname:sub(1, #vimruntime) == vimruntime
end

---@param tbl      { [integer|string]: ScriptTypeEntries }
---@param has_sid  boolean  When `true`, keys are SIDs; when `false`, they are file-paths
---@return nil
function show_entries(tbl, has_sid)
	for sid_or_fname, types in pairs(tbl) do
		local latest, earliest
		local uses = 0

		for _, entries in pairs(types) do
			for _, stat in pairs(entries) do
				uses = uses + stat.uses
				if latest == nil or stat.latest > latest then
					latest = stat.latest
				end
				if earliest == nil or stat.earliest < earliest then
					earliest = stat.earliest
				end
			end
		end

		local earliest_str = os.date("%Y-%m-%d %H:%M:%S", earliest)
		local latest_str = os.date("%Y-%m-%d %H:%M:%S", latest)

		print(("%s .. %s: %d use%s for %s"):format(
			earliest_str,
			latest_str,
			uses,
			uses == 1 and "" or "s",
			has_sid and scriptname(sid_or_fname --[[@as integer]], true) or sid_or_fname
		))
	end
end

---@return nil
local function register_commands()
	for name, cmd in pairs(vim.api.nvim_get_commands {}) do
		if not OWN_COMMANDS[name] and not is_excluded("command", name) then
			log_known(cmd.script_id, "command", name)
			cmd_lookup[name] = cmd.script_id
		end
	end

	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			for name, cmd in pairs(vim.api.nvim_buf_get_commands(buf, {})) do
				if not OWN_COMMANDS[name] and not is_excluded("command", name) then
					log_known(cmd.script_id, "command", name)
				end
			end
		end
	end
end

---@return nil
local function register_mappings()
	for _, m in pairs(vim.api.nvim_get_keymap('')) do
		if not is_plug_mapping(m.lhs) and not is_excluded("mapping", m.lhs) then
			log_known(m.sid, "mapping", m.lhs)
			mapping_lookup[m.lhs] = m.sid
		end
	end

	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			for _, m in pairs(vim.api.nvim_buf_get_keymap(buf, '')) do
				if not is_plug_mapping(m.lhs) and not is_excluded("mapping", m.lhs) then
					log_known(m.sid, "mapping", m.lhs)
				end
			end
		end
	end
end

---@return nil
local function register_abbrevs()
	for _, a in pairs(vim.api.nvim_get_keymap('ia')) do
		if not is_excluded("abbrev", a.lhs) then
			log_known(a.sid, "abbrev", a.lhs)
			abbrev_lookup[a.lhs] = { sid = a.sid, rhs = a.rhs }
		end
	end

	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			for _, a in pairs(vim.api.nvim_buf_get_keymap(buf, 'ia')) do
				if not is_excluded("abbrev", a.lhs) then
					log_known(a.sid, "abbrev", a.lhs)
				end
			end
		end
	end
end

---@return nil
function rebuild_lookups()
	known = {}
	cmd_lookup = {}
	mapping_lookup = {}
	abbrev_lookup = {}

	register_commands()
	register_mappings()
	register_abbrevs()
end

---@param lhs string Known abbrev lhs
---@param rhs string? Known abbrev rhs
---@param text string Raw insert-session text (`CmdAtom` `data.text`)
---@return boolean
local function match_abbrev(text, lhs, rhs)
	if rhs == nil or rhs == "" then
		return false -- <expr> abbrev, or otherwise no static rhs to match against
	end
	local backspaces = ("\b"):rep(vim.fn.strchars(lhs))
	local needle = lhs .. backspaces .. rhs
	return text:find(needle, 1, true) ~= nil
end

---@param text string?  Ex cmdline text (`CmdAtom` `data.text`)
---@return nil
local function handle_excmd(text)
	if disabled.command then
		return
	end

	-- `nvim_parse_cmd` always resolves the command name against the
	-- current buffer's buffer-local commands (+globals).
	--
	-- `CmdAtom` is deferred (`vim.schedule`),
	-- but nothing runs between the action and the deferred callback to change the current buffer,
	-- so "current buffer" and the buffer the atom happened in should match
	while text ~= nil and text ~= "" do
		local ok, parsed = pcall(vim.api.nvim_parse_cmd, text, {})
		if not ok or type(parsed) ~= "table" then
			return
		end

		local name = parsed.cmd
		if name ~= nil and name ~= "" and not OWN_COMMANDS[name] and not is_excluded("command", name) then
			local ok_buf, buf_cmd = pcall(vim.api.nvim_buf_get_commands, 0, {})
			if ok_buf and buf_cmd[name] then
				log_timestamp(buf_cmd[name].script_id, "command", name)
			else
				local sid = cmd_lookup[name]
				if sid then
					log_timestamp(sid, "command", name)
				end
			end
		end

		text = parsed.nextcmd
	end
end

---@param text string?  Insert-session text (`CmdAtom` `data.text`)
---@param bufnr integer?
---@return nil
local function handle_insert(text, bufnr)
	if disabled.abbrev or text == nil or text == "" then
		return
	end

	for lhs, ent in pairs(abbrev_lookup) do
		if not is_excluded("abbrev", lhs) and match_abbrev(text, lhs, ent.rhs) then
			log_timestamp(ent.sid, "abbrev", lhs)
		end
	end

	if bufnr then
		local ok, buf_abbrevs = pcall(vim.api.nvim_buf_get_keymap, bufnr, "ia")
		if ok then
			for _, a in pairs(buf_abbrevs) do
				if not is_excluded("abbrev", a.lhs) and match_abbrev(text, a.lhs, a.rhs) then
					log_timestamp(a.sid, "abbrev", a.lhs)
				end
			end
		end
	end
end

---@param atom table `vim.event.cmdatom.data`, or one of its `atoms` subatoms
---@param bufnr integer?
---@return nil
local function walk_atom(atom, bufnr)
	if atom.type == "excmd" then
		handle_excmd(atom.text)
	elseif atom.type == "insert" then
		handle_insert(atom.text, bufnr)
	end

	if atom.atoms then
		for _, sub in ipairs(atom.atoms) do
			walk_atom(sub, bufnr)
		end
	end
end

---@param data table `vim.event.cmdatom.data`, top-level only (not a subatom)
---@param bufnr integer?
---@return nil
local function handle_mapping_lhs(data, bufnr)
	if disabled.mapping then
		return
	end

	local lhs = data.lhs
	if lhs == nil or lhs == "" then
		return
	end

	local notation = vim.fn.keytrans(lhs)
	if is_plug_mapping(notation) or is_excluded("mapping", notation) then
		return
	end

	local sid = mapping_lookup[notation]
	if sid then
		log_timestamp(sid, "mapping", notation)
	end

	if bufnr then
		local ok, buf_maps = pcall(vim.api.nvim_buf_get_keymap, bufnr, '')
		if ok then
			for _, m in pairs(buf_maps) do
				if m.lhs == notation and not is_excluded("mapping", notation) then
					log_timestamp(m.sid, "mapping", notation)
				end
			end
		end
	end
end

---@param ev table Autocmd-event table for `CmdAtom`
---@return nil
function handle_atom(ev)
	local ok, err = pcall(function()
		walk_atom(ev.data, ev.buf)
		handle_mapping_lhs(ev.data, ev.buf)
	end)

	if not ok and vim.o.verbose >= 1 then
		print(("Cartographer: error handling CmdAtom: %s"):format(err))
	end
end

---@return nil
local function ensure_autocmd()
	if autocmd_installed then
		return
	end
	autocmd_installed = true

	vim.api.nvim_create_autocmd("CmdAtom", {
		group = vim.api.nvim_create_augroup("CartographerAtoms", { clear = true }),
		callback = handle_atom,
		desc = "cartographer: observe command/mapping/abbrev usage",
	})
end

---@return nil
local function hook_all()
	ensure_autocmd()
	rebuild_lookups()
end

---@param name  string Command name
---@return integer? sid
local function find_command(name)
	local cmd = vim.api.nvim_get_commands({})[name]
	if cmd then
		return cmd.script_id
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			local buf_cmd = vim.api.nvim_buf_get_commands(buf, {})[name]
			if buf_cmd then
				return buf_cmd.script_id
			end
		end
	end
end

---@param mode "mapping"|"abbrev"
---@param name string lhs
---@return integer? sid
local function find_keymap(mode, name)
	local nmode = mode == "abbrev" and "ia" or ""
	for _, m in pairs(vim.api.nvim_get_keymap(nmode)) do
		if m.lhs == name then
			return m.sid
		end
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			for _, m in pairs(vim.api.nvim_buf_get_keymap(buf, nmode)) do
				if m.lhs == name then
					return m.sid
				end
			end
		end
	end
end

---@return nil
function M.install()
	if vim.fn.exists("##CmdAtom") ~= 1 then
		error(
			"Cartographer: this Neovim build does not support the `CmdAtom` autocmd event (:h CmdAtom); "
			.. "Cartographer requires it and has no fallback."
		)
	end

	hook_all()

	local log_with_scriptnames = load_table(FNAME_LOG) or {}
	local got_reject = false
	local home = vim.fn.expand("~/")
	local vimruntime = vim.env.VIMRUNTIME

	for fname, types in pairs(log_with_scriptnames) do
		local sid = fname_to_sid(fname, home)
		if sid then
			if vim.o.verbose >= 1 then
				print(("Cartographer: resolved fname %q to SID %d"):format(fname, sid))
			end
			scriptlog[sid] = types
		else
			if fname:match("/after/") then
				if vim.o.verbose >= 1 then
					print(("Cartographer: ignoring `after/` script %q"):format(fname))
				end
			elseif is_runtime_script(fname, vimruntime) then
				if vim.o.verbose >= 1 then
					print(("Cartographer: ignoring unloaded $VIMRUNTIME script %q"):format(fname))
				end
			else
				emit_err(("Cartographer: no loaded script (SID) found for filename %q"):format(fname))
				scripts_gone[fname] = types
				got_reject = true
			end
		end
	end

	if got_reject then
		save_table(scripts_gone, FNAME_LOG_NOTFOUND)
		emit_err(("Cartographer: rejects/missing scripts saved to %q (use `:CartographerRejects!` to drop)"):format(FNAME_LOG_NOTFOUND))
	end
end

---@return nil
function M.save_stats()
	local log_with_scriptnames = {}

	for sid, types in pairs(scriptlog) do
		local fname = scriptname(sid, false)
		if fname and not is_runtime_script(fname) then
			log_with_scriptnames[fname] = types
		end
	end

	local existing = load_table(FNAME_LOG)
	if existing then
		-- uses += uses_this_session
		-- latest <-- max()
		-- earliest <-- min()

		if drop_scripts_gone then
			for fname, _ in pairs(scripts_gone) do
				existing[fname] = nil
				if vim.o.verbose >= 1 then
					print(("Dropping %q"):format(fname))
				end
			end
		end

		for fname_this, types_this in pairs(log_with_scriptnames) do
			for ty_this, entries_this in pairs(types_this) do
				for entry_this, stats_this in pairs(entries_this) do
					if existing[fname_this] then
						if existing[fname_this][ty_this] then
							local stats_existing = existing[fname_this]
								and existing[fname_this][ty_this]
								and existing[fname_this][ty_this][entry_this]

							if stats_existing then
								stats_existing.uses = stats_existing.uses + (stats_this.uses_this_session or 0)

								if stats_this.latest > stats_existing.latest then
									stats_existing.latest = stats_this.latest
								end
								if stats_this.earliest < stats_existing.earliest then
									stats_existing.earliest = stats_this.earliest
								end
							else
								-- no entry for specific mapping/command - create
								-- .uses_this_session is filtered out later
								existing[fname_this][ty_this][entry_this] = stats_this
							end
						else
							-- no entry for mappings/commands - create
							existing[fname_this][ty_this] = entries_this
						end
					else
						-- no entry for this script - create
						existing[fname_this] = types_this
					end
				end
			end
		end

		log_with_scriptnames = existing
	end

	-- filter out .uses_this_session (and anything else)
	for fname, types in pairs(log_with_scriptnames) do
		for ty, entries in pairs(types) do
			for entry, stats in pairs(entries) do
				log_with_scriptnames[fname][ty][entry] = {
					uses = stats.uses,
					latest = stats.latest,
					earliest = stats.earliest,
				}
			end
		end
	end

	save_table(log_with_scriptnames, FNAME_LOG)
end

---@param q_bang string Empty string for a normal call; `"!"` to include zero-use scripts
---@return nil
function M.show_log(q_bang)
	show_entries(scriptlog, true)

	if q_bang:len() > 0 then
		for sid, _ in pairs(known) do
			if not scriptlog[sid] then
				local fname = scriptname(sid, false)

				if fname then
					print(("%s: no uses!"):format(fname))
				end
			end
		end
	end
end

---@param args    string[]  Either `{}` (hook all) or `{ type, name }` (hook one)
---@param q_bang  string    `"!"` to suppress "already hooked" errors
---@return nil
function M.hook(args, q_bang)
	local function usage()
		error("usage: hook | hook <type> <name>")
	end
	local type, name
	local bang = q_bang:len() > 0

	if #args == 2 then
		type, name = unpack(args)
	elseif #args ~= 0 then
		usage()
	end

	if type == nil then
		disabled.command = false
		disabled.mapping = false
		disabled.abbrev = false
		hook_all()
		return
	end

	if type ~= "mapping" and type ~= "abbrev" and type ~= "command" then
		usage()
	end

	local was_excluded = is_excluded(type, name)
	excluded[type][name] = nil

	local sid
	if type == "command" then
		sid = find_command(name)
	else
		sid = find_keymap(type, name)
	end

	if sid == nil then
		if was_excluded then
			excluded[type][name] = true -- not found: restore the exclusion
		end
		error(("no %s found for \"%s\""):format(type, name))
	end

	local already_known = known[sid] and known[sid][type] and known[sid][type][name]
	if already_known and not was_excluded then
		if not bang then
			error(("%s %s already hooked"):format(type, name))
		end
		return
	end

	log_known(sid, type, name)
	if type == "command" then
		cmd_lookup[name] = sid
	elseif type == "mapping" then
		mapping_lookup[name] = sid
	else
		local rhs
		for _, a in pairs(vim.api.nvim_get_keymap("ia")) do
			if a.lhs == name then
				rhs = a.rhs
			end
		end
		abbrev_lookup[name] = { sid = sid, rhs = rhs }
	end
end

---@param args    string[]  Either `{}` (unhook all) or `{ type, name }` (unhook one)
---@return nil
function M.unhook(args)
	local function usage()
		error("usage: unhook | unhook <type> <name>")
	end
	local type, name

	if #args == 2 then
		type, name = unpack(args)
	elseif #args ~= 0 then
		usage()
	end

	if type == nil then
		disabled.command = true
		disabled.mapping = true
		disabled.abbrev = true
		return
	end

	if type ~= "mapping" and type ~= "abbrev" and type ~= "command" then
		usage()
	end

	local sid
	if type == "command" then
		sid = find_command(name)
	else
		sid = find_keymap(type, name)
	end

	if sid == nil then
		error(("no %s found for \"%s\""):format(type, name))
	end

	excluded[type][name] = true

	if known[sid] and known[sid][type] then
		known[sid][type][name] = nil
	end
	if type == "command" then
		cmd_lookup[name] = nil
	elseif type == "mapping" then
		mapping_lookup[name] = nil
	else
		abbrev_lookup[name] = nil
	end
end

---@param type HookType
---@param name string   Command name or mapping lhs
---@return integer      Total use count across all sessions
function M.uses(type, name)
	local uses = 0
	local found = false

	for _, types in pairs(scriptlog) do
		for ty, entries in pairs(types) do
			if ty == type then
				for name_, stat in pairs(entries) do
					if name_ == name then
						uses = uses + stat.uses
						found = true
					end
				end
			end
		end
	end

	if not found then
		local is_known = false
		for _, known_types in pairs(known) do
			for name_, _ in pairs(known_types[type] or {}) do
				if name_ == name then
					is_known = true
					goto fin
				end
			end
		end
		::fin::

		error(("no %s uses for \"%s\" (%s)"):format(
			type,
			name,
			is_known and "known but not used" or "not known"
		))
	end

	return uses
end

---@return nil
function M.clear()
	scriptlog = {}
end

---@return UsageSummary  Keyed by script file-path
function M.usage_summary()
	local summary = {} --[[
		{ [fname] = {
			mapping = { [lhs] = { uses } } -- including 0 uses
			command = { [cmd] = { uses } }
		}}
	]]

	for sid, known_types in pairs(known) do
		local fname = scriptname(sid, false)

		if fname then
			summary[fname] = {}

			for ty, entries in pairs(known_types) do
				for entry, _ in pairs(entries) do
					local stat = scriptlog[sid]
						and scriptlog[sid][ty]
						and scriptlog[sid][ty][entry]

					local uses = 0
					local earliest, latest

					if stat then
						uses = stat.uses or 0
						earliest = stat.earliest
						latest = stat.latest
					end

					if not summary[fname][ty] then
						summary[fname][ty] = {}
					end

					summary[fname][ty][entry] = {
						uses = uses,
						earliest = earliest,
						latest = latest,
					}
				end
			end
		end
	end

	return summary
end

---@param q_bang string `"!"` to toggle the "drop missing scripts on next save" flag
---@return nil
function M.rejects(q_bang)
	local bang = q_bang:len() > 0

	if bang then
		drop_scripts_gone = not drop_scripts_gone
		if drop_scripts_gone then
			print("Dropping missing scripts")
		else
			print("Not dropping missing scripts")
		end
	else
		show_entries(scripts_gone, false)
	end
end

-- Exposed only for `test/cartographer.vader`'s `Execute`-only unit tests,
-- which can't exercise real `CmdAtom` events.
M._test = {
	match_abbrev = match_abbrev,
	walk_atom = walk_atom,
	handle_mapping_lhs = handle_mapping_lhs,
	handle_atom = handle_atom,
	scriptlog = function() return scriptlog end,
}

return M
