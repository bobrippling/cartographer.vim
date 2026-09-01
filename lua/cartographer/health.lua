local M = {}

---@param summary UsageSummary
---@return string? earliest Formatted as `"YYYY-MM-DD HH:MM:SS"`, or `nil` if no stats exist
---@return string? latest  Formatted as `"YYYY-MM-DD HH:MM:SS"`, or `nil` if no stats exist
local function stats(summary)
	local earliest, latest

	for _, types in pairs(summary) do
		for _, ents in pairs(types) do
			for _, summary in pairs(ents) do
				if earliest == nil or (summary.earliest and summary.earliest < earliest) then
					earliest = summary.earliest
				end
				if latest == nil or (summary.latest and summary.latest > latest) then
					latest = summary.latest
				end
			end
		end
	end

	if earliest then
		-- @as: format string guarantees string
		local earliest_str = os.date("%Y-%m-%d %H:%M:%S", earliest) --[[@as string]]
		local latest_str = os.date("%Y-%m-%d %H:%M:%S", latest) --[[@as string]]
		return earliest_str, latest_str
	end
end

---@return nil
M.check = function()
	local C = require("cartographer")
	local script_summary = C.usage_summary()
	local OLD = os.time() - 60 * 60 * 24 * 28

	vim.health.start("General hooks")

	local earliest, latest = stats(script_summary)
	if earliest then
		vim.health.info(("Oldest event %s, newest event %s"):format(earliest, latest))
	else
		vim.health.warn("No gathered statistics")
	end

	for _, ent in pairs(C.unhookable()) do
		vim.health.warn(ent)
	end

	---@param entry UsageSummaryEntry
	---@return number fraction In the range `[0, 1]`
	function entry_use_percent(entry)
		local uses = 0
		local total = 0

		for _, ents in pairs(entry) do
			for _, summary in pairs(ents) do
				if summary.uses > 0 then
					uses = uses + 1
				end
				total = total + 1
			end
		end

		return total > 0 and uses / total or 0
	end

	local script_summary_keys = {}
	for k, _ in pairs(script_summary) do
		table.insert(script_summary_keys, k)
	end
	table.sort(script_summary_keys, function(a, b)
		return entry_use_percent(script_summary[a]) < entry_use_percent(script_summary[b])
	end)

	for _, fname in pairs(script_summary_keys) do
		local types = script_summary[fname]
		---@type string[]
		local used = {}
		---@type table<HookType, string[]>
		local no_uses = {}
		---@type string[]
		local old_uses = {}
		local uses_script = 0
		local total_script = 0

		vim.health.start(("Script %s:"):format(fname))

		for ty, ents in pairs(types) do -- mapping/command
			local total = 0
			local uses = 0

			for name, summary in pairs(ents) do
				if summary.uses == 0 then
					if not no_uses[ty] then
						no_uses[ty] = {}
					end

					table.insert(no_uses[ty], name)
				else
					local tbl
					local old_warn = ""
					if summary.latest < OLD then
						tbl = old_uses
						old_warn = ", last used > a month ago"
					else
						tbl = used
					end

					local latest_str = os.date("%Y-%m-%d %H:%M:%S", summary.latest)
					table.insert(
						tbl,
						("%s: %q: used %d times (latest %s%s)"):format(
							ty,
							name,
							summary.uses,
							latest_str,
							old_warn
						)
					)
					uses = uses + 1
				end
				total = total + 1
			end
			uses_script = uses_script + uses
			total_script = total_script + total

			local fn
			if uses == 0 then
				fn = vim.health.error
			else
				fn = vim.health.info
			end
			fn(("%.0f%% of %ss used (%d / %d)"):format(uses / total * 100, ty, uses, total))
		end

		-- only bother logging if there are some uses and not entire uses
		if uses_script > 0 and uses_script < total_script then
			for ty, unused in pairs(no_uses) do
				local unused_s = table.concat(unused, ", ")
				vim.health.warn(("unused %s%s: %s"):format(ty, #unused > 1 and "s" or "", unused_s))
			end
			for _, ent in pairs(old_uses) do
				vim.health.warn(ent)
			end
			for _, ent in pairs(used) do
				vim.health.info(ent)
			end
		end
	end
end

return M
