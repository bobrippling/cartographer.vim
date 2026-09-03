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
---@field mapping { [string]: Timestamps } Keyed by mapping lhs
---@field abbrev  { [string]: Timestamps }? Keyed by abbreviation lhs

---@class CartographerCmd : vim.api.keyset.command_info
---@field nargs  string|number|nil  Normalised: numeric `"0"`/`"1"` are converted to `number` by `preprocess_cmd`
---@field range  string|boolean|nil Normalised: `"."` becomes `true`; dropped when `count` is also present
---@field count  string|number|nil  Normalised: may be converted to `number` by `preprocess_cmd`

---@class HookedTypeEntries
---@field command { [string]: vim.api.keyset.command_info } Original command definitions, keyed by name
---@field mapping { [string]: vim.api.keyset.get_keymap }     Original mapping definitions, keyed by lhs
---@field abbrev  { [string]: vim.api.keyset.get_keymap }?    Original abbreviation definitions, keyed by lhs

---@class HookError
---@field if_exists boolean? Raise an error if already hooked
---@field invalid boolean? Raise an error if the mapping cannot be hooked

---@class UsageStat
---@field uses     integer
---@field earliest integer?
---@field latest   integer?

---@class UsageSummaryEntry
---@field mapping { [string]: UsageStat }?
---@field command { [string]: UsageStat }?

---@alias UsageSummary { [string]: UsageSummaryEntry }

---@alias HookType "command" | "mapping" | "abbrev"

-- Forward declarations
---@type fun(str: string, values: table<string, any>): string, integer
local replace_placeholders
---@type fun(sid: integer, default: boolean|nil): string?
local scriptname
---@type fun(sid: integer, ty: HookType, entry: string)
local log_timestamp
---@type fun(map: { [integer]: any }, sid: integer, ty: HookType): table
local log_entry
---@type fun(sid: integer, ty: HookType, desc: string): Timestamps
local log_create
---@type fun(sid: integer, type: HookType, desc: string, orig: vim.api.keyset.get_keymap|vim.api.keyset.command_info)
local log_hooked
---@type fun(tbl: table): string
local serialize_table
---@type fun(tbl: table, filename: string): boolean
local save_table
---@type fun(filename: string): table?
local load_table
---@type fun(fname: string, home: string): integer?
local fname_to_sid
---@type fun(msg: string)
local emit_err
---@type fun(x: any): boolean
local nil_or_zero
---@type fun(mode: string): boolean
local can_remap_mode
---@type fun(cmd: vim.api.keyset.command_info, err: HookError|boolean)
local hook_cmd
---@type fun(mapping: vim.api.keyset.get_keymap, err: HookError, ty: HookType)
local hook_keymap
---@type fun(map: vim.api.keyset.get_keymap|vim.api.keyset.command_info): boolean
local already_hooked
---@type fun(cmd: vim.api.keyset.command_info): CartographerCmd
local preprocess_cmd
---@type fun(mapping: vim.api.keyset.get_keymap): string
local make_plug_mapping_lhs
---@type fun(cmd_obj: vim.api.keyset.command_info, err: HookError|boolean)
local unhook_cmd
---@type fun(mapping_obj: vim.api.keyset.get_keymap, err: HookError, ty: HookType)
local unhook_keymap
---@type fun(name: string, err: HookError|boolean, hook_type: HookType, cb: fun(orig: any))
local unhook
---@type fun()
local hook_all
---@type fun() -- TODO: not yet implemented
local unhook_keymaps
---@type fun() -- TODO: not yet implemented
local unhook_cmds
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

---@type { [integer]: HookedTypeEntries }
local hooked = {} --[[
	{
		[sid] = {
			command = { [name] = <orig> },
			mapping = { [lhs] = <orig> },
		}
	}
]]

---@type string[]
local unhookable = {}
---@type { [string]: ScriptTypeEntries }
local scripts_gone = {} -- { [fname] = <types> }
---@type boolean
local drop_scripts_gone = false

---@return nil
local function hook_keymaps()
	local keymap = vim.api.nvim_get_keymap('')
	for _, mapping in pairs(keymap) do
		hook_keymap(mapping, {}, "mapping")
	end

	local abbrmap = vim.api.nvim_get_keymap('!a')
	for _, abbr in pairs(abbrmap) do
		hook_keymap(abbr, {}, "abbrev")
	end
end

---@param map vim.api.keyset.get_keymap|vim.api.keyset.command_info
---@return boolean
function already_hooked(map)
	return map.desc and map.desc:match("^cartographer: ")
end

---@param mapping vim.api.keyset.get_keymap
---@return string
function make_plug_mapping_lhs(mapping)
	return "<Plug>(cart_" .. mapping.lhs .. ")"
end

---@param mapping vim.api.keyset.get_keymap
---@param err HookError
---@param ty HookType
---@return nil
function hook_keymap(mapping, err, ty)
	if already_hooked(mapping) then
		if err.if_exists then
			error(("%s %s already hooked"):format(ty, mapping.lhs))
		end
		return
	end

	local remap = nil_or_zero(mapping.noremap)
	local is_plug = mapping.lhs:match("^<Plug>")

	if mapping.rhs == nil
		or not can_remap_mode(mapping.mode)
		or is_plug
	then
		if err.invalid then
			error(("can't hook mapping %s"):format(mapping.lhs))
		end
		return
	end

	local scriptpath = scriptname(mapping.sid, true)

	log_hooked(mapping.sid, ty, mapping.lhs, mapping)

	local rhs_desc = mapping.rhs
	local plug_mapping
	if not nil_or_zero(mapping.silent) then
		plug_mapping = make_plug_mapping_lhs(mapping)
		rhs_desc = plug_mapping .. " (then on to " .. rhs_desc .. ")"
		remap = false

		vim.api.nvim_set_keymap(
			mapping.mode,
			plug_mapping,
			mapping.rhs,
			{
				silent = true,
				noremap = not remap,
				expr = not nil_or_zero(mapping.expr),
				nowait = not nil_or_zero(mapping.nowait),
				script = not nil_or_zero(mapping.script),
			}
		)
	end

	vim.api.nvim_set_keymap(
		mapping.mode,
		mapping.lhs,
		"", --mapping.rhs, -- ignored
		{
			noremap = mapping.noremap,
			nowait = not nil_or_zero(mapping.nowait),
			script = not nil_or_zero(mapping.script),
			silent = not nil_or_zero(mapping.silent),
			--abbr = mapping.abbr,
			-- ^ no key here, implied via `mapping.mode` (!a, ia, ca), from what's passed in (e.g. from nvim_get_keymap(<type>, ...))
			-- abbrev mappings aren't shown with a description, despite setting it here, oddly
			--buffer = mapping.buffer, TODO

			expr = true, -- this allows us to return a string from `callback`

			-- we need to replace keycodes if:
			-- - we're using `<Plug>` to perform a `<silent>` map, so we need the `<Plug>` expanding
			-- - we're wrapping an expr mapping, which might give back "<Left>" instead of "\<Left>"
			--   > nmap <expr> R "<Left>" behaves as a left-key
			-- - we're a non-<Plug>, non-<expr> mapping - still replace
			replace_keycodes = false,

			desc =
				"cartographer: " .. mapping.lhs .. " -> " .. rhs_desc ..
				" (" .. "Last set from " .. scriptpath .. " line " .. mapping.lnum .. ")",

			callback = function()
				log_timestamp(mapping.sid, ty, mapping.lhs)

				local out
				if plug_mapping then
					out = plug_mapping
				elseif not nil_or_zero(mapping.expr) then
					-- FIXME: what if the original was a lua func/callback? use `mapping.callback` ?
					out = vim.fn.eval(mapping.rhs)
				else
					out = mapping.rhs
				end

				-- replace termcodes, unless we see a termcode already
				-- (e.g. "\<Left>" is "\x80kl")
				--
				-- this prevents us from replacing termcodes in a string
				-- which already has them replaced, which breaks for the
				-- command line (see the test)
				if not out:match("\x80") then
					out = vim.api.nvim_replace_termcodes(
						out,
						true, -- from_part
						false, -- do_lt <lt>
						true -- special (<CR>, etc)
					)
				end

				return out
			end,
		}
	)
end

---@param mode string
---@return boolean
function can_remap_mode(mode)
	return mode:gsub("%s+", ""):len() > 0
end

---@param d table<string, any>
---@param key string
---@return nil
local function ensure_int(d, key)
	local n = type(d[key]) == "string" and d[key]:match("^(%d+)$")

	if n then
		d[key] = tonumber(n)
	end
end

---@return nil
local function hook_cmds()
	local cmds = vim.api.nvim_get_commands {}

	for _, cmd in pairs(cmds) do
		local ok, e = pcall(hook_cmd, cmd, false)
		if not ok then
			table.insert(unhookable, e.msg)
		end
	end
end

---@param in_cmd vim.api.keyset.command_info
---@return CartographerCmd
function preprocess_cmd(in_cmd)
	---@type CartographerCmd
	local cmd = in_cmd --[[@as CartographerCmd]] -- narrow / convert to our type

	if cmd.nargs:match("^[01]$") ~= nil then
		cmd.nargs = tonumber(cmd.nargs)
	end

	-- convert in to out
	if cmd.range == "." then
		cmd.range = true
	end

	-- if there is count and range (from nvim:api/command.c),
	-- then we use count (EX_COUNT | EX_RANGE) as opposed
	-- to range (EX_RANGE)
	if cmd.range and cmd.count then
		cmd.range = nil
	end

	ensure_int(cmd, "range")
	ensure_int(cmd, "count")

	if cmd.complete ~= nil then
		if cmd.nargs == nil then
			cmd.nargs = '*'
		end
		if cmd.complete:match("^custom") then
			cmd.complete = cmd.complete .. "," .. cmd.complete_arg
		end
	end

	return cmd
end

---@param cmd vim.api.keyset.command_info
---@param err HookError|boolean
---@return nil
function hook_cmd(cmd, err)
	if already_hooked(cmd) then
		if err.if_exists then
			error(("command %s already hooked"):format(cmd.name))
		end
		return
	end

	local script_var = cmd.definition:match("s:[A-Za-z0-9_]*[^A-Za-z0-9_(]")
	if script_var then
		error({
			what = "script_var",
			msg =
				("can't hook %s: contains a reference to a script-variable (%q)"):format(
					cmd.name,
					script_var:sub(0, script_var:len() - 1)
				)
		})
	end

	if cmd.callback then
		-- as of neovim 612b2e78508757be5b7a3ef0e9bf1ed0f0b27cd2, this works

	elseif cmd.definition == "" then
		error({
			what = "empty command def / lua callback",
			msg = ("can't hook %s: command is empty or a lua callback%s"):format(cmd.name, cmd.compl and cmd.compl or "")
		})

	elseif type(cmd.complete) == "function" or cmd.complete == "<Lua function>"  then
		-- a heuristic to detect commands which might have a lua callback, but have
		-- set their description (which ends up in .definition)
		error({
			what = "probably a lua callback",
			msg = ("can't hook %s: completion is lua, so definition probably is too"):format(cmd.name)
		})
	end

	-- TODO: handle cmd.buffer

	cmd = preprocess_cmd(cmd)

	log_hooked(cmd.script_id, "command", cmd.name, cmd)

	-- save the definition here so we don't pick up the changed one ('cartographer: ...`)
	local cmddef = cmd.definition
	local callback = cmd.callback

	vim.api.nvim_create_user_command(
		cmd.name,
		function(details)
			log_timestamp(cmd.script_id, "command", cmd.name)

			-- tack trailing space onto the final arg, to not break
			-- plugins like `:Tabular / `
			local trailing_space = details.args:match("%s+$")
			if trailing_space then
				details.fargs[#details.fargs] = details.fargs[#details.fargs] .. trailing_space
			end

			local ok, e = pcall(function()
				if callback then
					return callback(details)
				else
					-- deal with q- and f-<...>
					local generated_cmd =
						replace_placeholders(
							cmddef,
							{
								args = details.fargs, -- table
								--args = details.args, -- string
								bang = details.bang and "!" or "",
								count = details.count, -- allow -1
								line1 = details.line1,
								line2 = details.line2,
								range = details.range,
								reg = details.reg,
								register = details.reg,
								mods = details.mods, -- smods: {}, mods: string
								lt = "<", -- <lt> -> literal
							}
						)
						:gsub(
							"%f[%a]s:",
							function(key)
								return ("<SNR>%d_"):format(cmd.script_id)
							end
						)

					vim.cmd(generated_cmd)
				end
			end)

			if not ok then
				e = e:gsub(".*nvim_exec2%(%), line %d+: *Vim[^:]*:", "")

				-- error() will wrap our string with a backtrace, etc
				-- to avoid this, we can provide an object with a tostring()
				-- so that'll be used instead of the default error one
				local e_unwrapper = setmetatable({}, {
					__tostring = function()
						return e
					end,
				})

				error(e_unwrapper)
			end
		end,
		{
			force = true,

			-- true/1 and false/0 are interchangeable here
			addr = cmd.addr,
			bang = cmd.bang,
			bar = cmd.bar,
			complete = cmd.complete,
			--complete_arg = cmd.complete_arg, -- bundled as part of cmd.complete
			count = cmd.count,
			keepscript = cmd.keepscript,
			nargs = cmd.nargs,
			--preview = cmd.preview, -- we only get a boolean, not the preview function (lua or vimscript)
			range = cmd.range,
			register = cmd.register,

			desc =
				"cartographer: " .. cmd.name .. " -> " .. cmd.definition ..
				" (" .. "Last set from " .. scriptname(cmd.script_id, true) .. ")",

		}
	)
end

---@param name string command-name or mapping-lhs being unhooked
---@param hook_type HookType
---@param cb fun(orig: vim.api.keyset.get_keymap|vim.api.keyset.command_info) Called with the saved original definition
---@return nil
function unhook(name, err, hook_type, cb)
	-- restore original command/mapping, don't delete
	local orig
	local sid

	for sid_, hooked_types in pairs(hooked) do
		for name_, orig_ in pairs(hooked_types[hook_type] or {}) do
			if name_ == name then
				orig = orig_
				sid = sid_
				goto found
			end
		end
	end
	::found::

	if orig == nil then
		error(("no %s-hook found for \"%s\""):format(hook_type, name))
	end

	cb(orig)

	hooked[sid][hook_type][name] = nil
end

---@param cmd_obj vim.api.keyset.command_info
---@param err HookError|boolean
---@return nil
function unhook_cmd(cmd_obj, err)
	unhook(cmd_obj.name, err, "command", function(orig)
		--preprocess_cmd(orig) -- TODO: only do this once? necessary at all? think so

		vim.api.nvim_create_user_command(
			orig.name,
			orig.definition,
			{
				force = true,

				addr = orig.addr,
				bang = orig.bang,
				bar = orig.bar,
				complete = orig.complete,
				--complete_arg = orig.complete_arg, -- bundled as part of orig.complete
				count = orig.count,
				keepscript = orig.keepscript, -- true, -- don't refer back to here for `:verbose <command>`
				nargs = orig.nargs,
				--preview = orig.preview, -- we only get a boolean, not the preview function (lua or vimscript)
				range = orig.range,
				register = orig.register,

				desc = nil,
			}
		)
	end)
end

---@param mapping_obj vim.api.keyset.get_keymap
---@param err HookError
---@param ty HookType
---@return nil
function unhook_keymap(mapping_obj, err, ty)
	unhook(mapping_obj.lhs, err, ty, function(orig)
		-- delete the <Plug> keymap we installed (if we did)
		if not nil_or_zero(orig.silent) then
			local plug_mapping = make_plug_mapping_lhs(orig)
			vim.api.nvim_del_keymap(orig.mode, plug_mapping)
		end

		local scriptpath = scriptname(orig.sid, true)

		-- restore original mapping
		vim.api.nvim_set_keymap(
			orig.mode,
			orig.lhs,
			orig.rhs,
			{
				noremap = orig.noremap,
				nowait = not nil_or_zero(orig.nowait),
				script = not nil_or_zero(orig.script),
				silent = not nil_or_zero(orig.silent),
				--abbr = orig.abbr, -- implied by `orig.mode`
				--buffer = orig.buffer, TODO
				expr = orig.expr,
				--replace_keycodes = true, -- this requires `expr`

				desc =
					"cartographer unhooked mapping: " .. orig.lhs .. " -> " .. orig.rhs ..
					" (" .. "Orig set from " .. scriptpath .. " line " .. orig.lnum .. ")",
			}
		)
	end)
end

---@param str string    The command string containing placeholders
---@param values table<string, any> Map of placeholder names to their values
---@return string       The string with all placeholders substituted
---@return integer      Number of substitutions made (from `string.gsub`)
function replace_placeholders(str, values)
	return str:gsub("<(.-)>", function(key)
		local prefix, name = key:match("^(.-)%-(.+)$")
		if not prefix then
			-- no f- or q-
			name = key
		end

		local value = values[name]
		if value == nil then
			return "<" .. key .. ">"
		end

		if prefix == "f" then
			if type(value) == "table" then
				local quoted = {}
				for _, v in ipairs(value) do
					table.insert(quoted, string.format("%q", v))
				end
				return table.concat(quoted, ", ")
			else
				return string.format("%q", tostring(value))
			end
		elseif prefix == "q" then
			return string.format("%q", type(value) == "table" and table.concat(value, " ") or tostring(value))
		else
			if type(value) == "table" then
				return table.concat(value, " ")
			else
				return tostring(value)
			end
		end
	end)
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
---@param desc string  Command name or mapping lhs
---@param orig vim.api.keyset.get_keymap|vim.api.keyset.command_info
---@return nil
function log_hooked(sid, type, desc, orig)
	local entry = log_entry(hooked, sid, type)
	entry[desc] = orig
end

---@param sid  integer
---@param ty   HookType
---@param desc string  Command name or mapping lhs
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
---@param entry string  Command name or mapping lhs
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
			return script.sid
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

---@param x any
---@return boolean
function nil_or_zero(x)
	return x == nil or x == 0
end

---@return nil
function hook_all()
	hook_cmds()
	hook_keymaps()
end

---@param tbl      { [integer|string]: ScriptTypeEntries }
---@param has_sid  boolean  When `true`, keys are SIDs; when `false`, they are file-paths
---@return nil
function show_entries(tbl, has_sid)
	for sid_or_fname, types in pairs(tbl) do
		local latest, earliest
		local uses = 0

		for _ty, entries in pairs(types) do
			for _entry, stat in pairs(entries) do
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
			has_sid and scriptname(sid_or_fname, true) or sid_or_fname
		))
	end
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

---@return nil
function M.install()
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
			for fname, _types in pairs(scripts_gone) do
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
		for sid, _types in pairs(hooked) do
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

	-- User must do this
	--name = name:gsub("<", "<lt>")

	if type == nil then
		hook_all()
		return
	end

	local found = false

	if type == "mapping" or type == "abbrev" then
		local keymap = type == "mapping" and vim.api.nvim_get_keymap('') or vim.api.nvim_get_keymap('!a')

		for i, mapping in pairs(keymap) do
			if mapping.lhs == name then
				hook_keymap(mapping, { if_exists = not bang, invalid = true }, type)
				found = true
			end
		end
	elseif type == "command" then
		local cmds = vim.api.nvim_get_commands {}

		for _, cmd in pairs(cmds) do
			if cmd.name == name then
				hook_cmd(cmd, not bang)
				found = true
			end
		end
	else
		usage()
	end

	if not found then
		error(("no %s found for \"%s\""):format(type, name))
	end
end

---@param args    string[]  Either `{}` (unhook all) or `{ type, name }` (unhook one)
---@param q_bang  string    `"!"` to suppress "not hooked" errors
---@return nil
function M.unhook(args, q_bang)
	-- TODO: merge this code with M.hook()
	local function usage()
		error("usage: unhook | unhook <type> <name>")
	end
	local type, name
	local bang = q_bang:len() > 0

	if #args == 2 then
		type, name = unpack(args)
	elseif #args ~= 0 then
		usage()
	end

	if type == nil then
		unhook_keymaps() -- TODO
		unhook_cmds() -- TODO
		return
	end

	local found = false

	if type == "mapping" or type == "abbrev" then
		local keymap = type == "mapping" and vim.api.nvim_get_keymap('') or vim.api.nvim_get_keymap('!a')

		for i, mapping in pairs(keymap) do
			if mapping.lhs == name then
				unhook_keymap(mapping, { if_exists = not bang, invalid = true }, type)
				found = true
			end
		end
	elseif type == "command" then
		local cmds = vim.api.nvim_get_commands {}

		for _, cmd in pairs(cmds) do
			if cmd.name == name then
				unhook_cmd(cmd, not bang)
				found = true
			end
		end
	else
		usage()
	end

	if not found then
		error(("no %s found for \"%s\""):format(type, name))
	end
end

---@param type HookType
---@param name string   Command name or mapping lhs
---@return integer      Total use count across all sessions
function M.uses(type, name)
	local uses = 0
	local found = false

	-- User must do this
	--name = name:gsub("<[^>]*<", "<lt>")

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
		local is_hooked = false
		for _sid, hooked_types in pairs(hooked) do
			for name_, _orig in pairs(hooked_types[type] or {}) do
				if name_ == name then
					is_hooked = true
					goto fin
				end
			end
		end
		::fin::

		error(("no %s uses for \"%s\" (%s)"):format(
			type,
			name,
			is_hooked and "hooked but not used" or "not hooked"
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

	for sid, hooked_types in pairs(hooked) do
		local fname = scriptname(sid, false)

		if fname then
			summary[fname] = {}

			for ty, hook_entries in pairs(hooked_types) do
				for entry, _orig in pairs(hook_entries) do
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

---@return string[]
function M.unhookable()
	return unhookable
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

return M
