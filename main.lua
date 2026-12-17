--- @since 26.9.1
-- places.yazi: replaces the parent pane with a places column (Back / Drives / Devices / Places / Trash).
-- Layout: places (fixed width) | current | preview. Falls back to Yazi's layout on narrow terminals.

local HOME = os.getenv("HOME") or "/root"
local USER = os.getenv("USER") or ""
local MEDIA = { "/run/media/" .. USER, "/media/" .. USER } -- where udisks mounts removable media
local DATA_HOME = os.getenv("XDG_DATA_HOME") or (HOME .. "/.local/share")
local THROTTLE = 5 -- seconds between usage refreshes triggered by cd

local ICONS = {
	hdd = "\u{f0a0}",
	power = "\u{f011}",
	windows = "\u{f17a}",
	usb = "\u{f287}",
	phone = "\u{f10b}",
	home = "\u{f015}",
	folder = "\u{f07b}",
	trash = "\u{f1f8}",
}
local PLACE_ICONS = {
	Desktop = "\u{f108}",
	Documents = "\u{f15c}",
	Downloads = "\u{f019}",
	Pictures = "\u{f03e}",
	Music = "\u{f001}",
	Videos = "\u{f03d}",
	Projects = "\u{f121}",
}
-- filesystems that are never shown as drives
local SKIP_FS = { squashfs = true, erofs = true, iso9660 = true, udf = true, swap = true }

-- Effective options, filled by setup() (only valid in the sync context: setup, render, ya.sync, ya.async).
local CFG = {
	width = 28,
	min_width = 100,
	drives = nil, -- nil = auto-detect
	labels = {},
	phone = nil,
	places = {},
	trash = DATA_HOME .. "/Trash",
	colors = {},
}

local M = {
	_focus = false,
	_sel = nil,
	_hist = {}, -- tab id -> { stack = { url strings }, cur = index }, mirrors Yazi's backstack
	_data = { drives = {}, mounted = {}, usage = {}, devices = {}, missing = {}, phone = false, trash = nil },
	_visible = false,
	_busy = false,
	_again = false,
	_stamp = 0,
	_trash_dirty = false, -- set by delete / trash events, which can change sizes inside trashed folders
	_width = nil, -- column width set by dragging the left rail (nil = CFG.width)
}

-- Helpers ------------------------------------------------------------------

local function expand(p)
	if p == "~" then
		p = HOME
	elseif p:sub(1, 2) == "~/" then
		p = HOME .. p:sub(2)
	end
	if #p > 1 then
		p = p:gsub("/+$", "")
	end
	return p
end

local function tilde(p)
	if p == HOME then
		return "~"
	elseif p:sub(1, #HOME + 1) == HOME .. "/" then
		return "~" .. p:sub(#HOME + 1)
	end
	return p
end

local function basename(p)
	if p == "/" then
		return "/"
	end
	return p:match("([^/]+)/*$") or p
end

local function under(p, dir) return p == dir or p:sub(1, #dir + 1) == dir .. "/" end

local function in_media(p)
	for _, dir in ipairs(MEDIA) do
		if p:sub(1, #dir + 1) == dir .. "/" then
			return true
		end
	end
	return false
end

local function argv(cmd)
	if type(cmd) == "string" then
		local t = {}
		for w in cmd:gmatch("%S+") do
			t[#t + 1] = w
		end
		return t
	end
	return cmd
end

local function drive_icon(path, fstype)
	if fstype and fstype:match("^ntfs") then
		return ICONS.windows
	elseif path == "/boot" or path == "/efi" or path == "/boot/efi" then
		return ICONS.power
	end
	return ICONS.hdd
end

local function label_of(p)
	for _, d in ipairs(M._data.drives) do
		if d.path == p then
			return d.label
		end
	end
	for _, it in ipairs(CFG.places) do
		if it.path == p then
			return it.label
		end
	end
	if CFG.phone and p == CFG.phone.path then
		return CFG.phone.label
	end
	return basename(p)
end

local function readable(bytes)
	local units = { "B", "K", "M", "G", "T", "P" }
	local i = 1
	while bytes >= 1000 and i < #units do
		bytes = bytes / 1024
		i = i + 1
	end
	if i == 1 then
		return string.format("%dB", bytes)
	end
	-- not %.1f: that follows the locale's decimal comma
	local tenths = math.floor(bytes * 10 + 0.5)
	return string.format("%d.%d%s", tenths // 10, tenths % 10, units[i])
end

-- "332.1 / 929.5G": used / size, the unit written once when both share it
local function used_of(u)
	local used, size = readable(u.used), readable(u.size)
	if used:sub(-1) == size:sub(-1) then
		used = used:sub(1, -2)
	end
	return used .. " / " .. size
end

local function fit(s, max)
	if max <= 0 then
		return ""
	elseif ui.width(s) <= max then
		return s
	end
	return ui.truncate(s, { max = max })
end

-- Colours come from the theme, so the column follows the user's flavor; `colors` in setup() overrides them.
local function colors()
	local o = CFG.colors
	local nm, sm, um = th.mode.normal_main, th.mode.select_main, th.mode.unset_main
	local dim = o.dim or th.mgr.border_style:fg() or "darkgray"
	return {
		p = o.primary or nm:bg() or "blue",
		on_p = o.on_primary or nm:fg() or "black",
		s = o.secondary or sm:bg() or "magenta",
		on_s = o.on_secondary or sm:fg() or "black",
		t = o.tertiary or th.which.desc:fg() or "yellow",
		e = o.error or um:bg() or "red",
		dim = dim,
		track = o.on_secondary or sm:fg() or dim, -- unused part of a usage bar
	}
end

-- Back history (mirror of Yazi's backstack, fed by the stash preflight event) -

local function hist(id)
	local h = M._hist[id]
	if not h then
		h = { stack = {}, cur = 0 }
		M._hist[id] = h
	end
	return h
end

local function track(body)
	local url = body.target
	if not url or not url.is_absolute then
		return
	end
	local s = tostring(url)
	if s:match("^search://") then
		return
	end

	local h = hist(cx.active.id.value)
	if body.source == "back" and h.cur > 1 then
		h.cur = h.cur - 1
	elseif body.source == "forward" and h.cur < #h.stack then
		h.cur = h.cur + 1
	end

	if #h.stack == 0 then
		h.stack, h.cur = { s }, 1
	elseif h.stack[h.cur] ~= s then
		h.cur = h.cur + 1
		h.stack[h.cur] = s
		for i = #h.stack, h.cur + 1, -1 do
			h.stack[i] = nil
		end
		if #h.stack > 60 then
			local drop = math.max(h.cur - 31, 0) -- keep 30 entries before the cursor, like Yazi
			table.move(h.stack, drop + 1, #h.stack, 1)
			for i = #h.stack - drop + 1, #h.stack do
				h.stack[i] = nil
			end
			h.cur = h.cur - drop
		end
	end
end

-- Closed tabs leave their history behind; drop every entry whose tab is gone.
local function prune_hist()
	local live = {}
	for i = 1, #cx.tabs do
		live[cx.tabs[i].id.value] = true
	end
	for id in pairs(M._hist) do
		if not live[id] then
			M._hist[id] = nil
		end
	end
end

local function prev_dir()
	local h = M._hist[cx.active.id.value]
	return h and h.cur > 1 and h.stack[h.cur - 1] or nil
end

-- Data refresh (async, never on render) -------------------------------------

-- An unmounted removable block device worth listing: it has a medium (size > 0, so not an empty
-- card reader or DVD drive) and nothing sits on top of it (an unlocked LUKS container has holders).
local function usable_block(src)
	local sys = "/sys/class/block/" .. basename(src)
	local f = io.open(sys .. "/size")
	local size = f and tonumber(f:read("l"))
	if f then
		f:close()
	end
	if not size or size == 0 then
		return false
	end
	local holders = fs.read_dir(Url(sys .. "/holders"), {})
	return not holders or #holders == 0
end

-- Fixed drives: one row per block device (btrfs subvolumes and bind mounts share the source,
-- so the shortest mount point wins), without loop devices, removable media and the phone.
local function detect_drives(parts)
	local best = {}
	for _, p in ipairs(parts) do
		local src, dist = tostring(p.src), p.dist and tostring(p.dist)
		local fstype = p.fstype and tostring(p.fstype) or ""
		local ok = dist
			and src:match("^/dev/")
			and not src:match("^/dev/loop")
			and not src:match("^/dev/zram")
			and not SKIP_FS[fstype]
			and not fstype:match("^fuse")
			and p.removable ~= true
			and not in_media(dist)
			and not (CFG.phone and dist == CFG.phone.path)
		if ok then
			local cur = best[src]
			if not cur or #dist < #cur.path then
				best[src] = {
					id = "drive:" .. src,
					path = dist,
					label = CFG.labels[dist]
						or (p.label and tostring(p.label))
						or (dist == "/" and "Root" or basename(dist)),
					icon = drive_icon(dist, fstype),
					mounted = true,
				}
			end
		end
	end
	local drives = {}
	for _, d in pairs(best) do
		drives[#drives + 1] = d
	end
	table.sort(drives, function(a, b) return a.path < b.path end) -- "/" first
	return drives
end

local function collect()
	local data = { drives = {}, mounted = {}, usage = {}, devices = {}, missing = {}, phone = false, trash = nil }

	local parts = fs.partitions() or {}
	local srcs = {}
	for _, p in ipairs(parts) do
		srcs[#srcs + 1] = tostring(p.src)
		if p.dist then
			data.mounted[tostring(p.dist)] = true
		end
	end

	if CFG.drives then
		for _, d in ipairs(CFG.drives) do
			data.drives[#data.drives + 1] = {
				id = d.id,
				path = d.path,
				label = d.label,
				icon = d.icon,
				mounted = data.mounted[d.path] or false,
			}
		end
	else
		data.drives = detect_drives(parts)
	end

	local seen = {}
	for _, p in ipairs(parts) do
		local src, dist = tostring(p.src), p.dist and tostring(p.dist)
		if CFG.phone and dist == CFG.phone.path then
			data.phone = true
		elseif
			(dist and in_media(dist))
			or (p.removable and src:match("^/dev/") and usable_block(src))
		then
			-- skip a whole disk when its partitions are listed too (sda vs sda1, nvme0n1 vs nvme0n1p1)
			local whole = false
			-- kernel naming: a disk ending in a digit gets "p<N>" partitions, others just "<N>"
			local part_of = "^" .. src:gsub("%p", "%%%0") .. (src:match("%d$") and "p%d+$" or "%d+$")
			for _, other in ipairs(srcs) do
				if other:match(part_of) then
					whole = true
					break
				end
			end
			local key = dist or src
			if not whole and not seen[key] then
				seen[key] = true
				data.devices[#data.devices + 1] = {
					id = "dev:" .. src,
					src = src,
					path = dist,
					label = (dist and CFG.labels[dist])
						or (p.label and tostring(p.label))
						or (dist and basename(dist))
						or basename(src),
				}
			end
		end
	end
	table.sort(data.devices, function(a, b) return a.label < b.label end)

	-- usage of mounted drives and devices (not the phone: df on a stale FUSE mount can hang)
	local paths = {}
	for _, d in ipairs(data.drives) do
		if d.mounted then
			paths[#paths + 1] = d.path
		end
	end
	for _, d in ipairs(data.devices) do
		if d.path then
			paths[#paths + 1] = d.path
		end
	end
	if #paths > 0 then
		local out = Command("df"):arg({ "-B1", "--output=size,used,pcent,target", "--" }):arg(paths):output()
		if out and out.stdout then
			for line in out.stdout:gmatch("[^\n]+") do
				local size, used, pct, target = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)%%%s+(.+)$")
				if size then
					data.usage[target] = { size = tonumber(size), used = tonumber(used), pct = tonumber(pct) }
				end
			end
		end
	end

	for _, it in ipairs(CFG.places) do
		if not fs.cha(Url(it.path)) then
			data.missing[it.path] = true
		end
	end

	if CFG.trash then
		local dir = CFG.trash .. "/files"
		local files = fs.read_dir(Url(dir), {})
		if files then
			-- du walks the whole trash, so it runs only when the files/ dir changed since the last count
			-- or Yazi deleted or trashed something (maybe inside a trashed folder, which files/ doesn't show)
			local cha = fs.cha(Url(dir))
			local key = string.format("%s:%d", cha and cha.mtime or "", #files)
			local old = M._data.trash
			local tsize = not M._trash_dirty and old and old.key == key and old.size or nil
			M._trash_dirty = false
			if not tsize then
				local out = Command("du"):arg({ "-sb", "--", dir }):output()
				if out and out.status and out.status.success then
					tsize = tonumber(out.stdout:match("^(%d+)"))
				end
			end
			data.trash = { count = #files, size = tsize, key = key }
		end
	end

	M._data = data
end

local function refresh()
	if M._busy then
		M._again = true
		return
	end
	M._busy = true
	ya.async(function()
		repeat
			M._again = false
			local ok, err = pcall(collect)
			if not ok then
				ya.err("places: refresh failed: " .. tostring(err))
			end
		until not M._again
		M._busy, M._stamp = false, ya.time()
		ui.render()
	end)
end

-- Rows ---------------------------------------------------------------------

-- Every entry in display order; section heads have `head`, selectable rows have `id`.
local function entries()
	local d = M._data
	local cwd = cx.active.current.cwd
	local up = cwd.parent and tostring(cwd.parent) or nil
	local prev = prev_dir()

	local list = {
		{ head = "Back" },
		{ id = "back:up", kind = "up", icon = "↰", target = up, empty = "(already at /)", badge = "h" },
		{ id = "back:prev", kind = "prev", icon = "↶", target = prev, empty = "(no history yet)", badge = "H" },
		{ head = "Drives" },
	}
	for _, it in ipairs(d.drives) do
		list[#list + 1] = {
			id = it.id,
			kind = "drive",
			icon = it.icon,
			label = it.label,
			path = it.path,
			mounted = it.mounted,
			usage = d.usage[it.path],
		}
	end

	list[#list + 1] = { head = "Devices" }
	for _, dev in ipairs(d.devices) do
		list[#list + 1] = {
			id = dev.id,
			kind = "dev",
			icon = ICONS.usb,
			label = dev.label,
			path = dev.path,
			src = dev.src,
			mounted = dev.path ~= nil,
			usage = dev.path and d.usage[dev.path],
		}
	end
	local ph = CFG.phone
	if ph then
		list[#list + 1] = {
			id = "phone",
			kind = "phone",
			icon = ph.icon,
			label = ph.label,
			path = ph.path,
			mounted = d.phone,
			mount_cmd = ph.mount_cmd,
			unmount_cmd = ph.unmount_cmd,
		}
	elseif #d.devices == 0 then
		list[#list + 1] = { id = "none", kind = "none", icon = " ", label = "(none)", mounted = false }
	end

	list[#list + 1] = { head = "Places" }
	for _, it in ipairs(CFG.places) do
		if not d.missing[it.path] then
			list[#list + 1] =
				{ id = it.id, kind = "place", icon = it.icon, label = it.label, path = it.path, mounted = true }
		end
	end

	if CFG.trash then
		list[#list + 1] = { head = "Trash" }
		list[#list + 1] = {
			id = "trash",
			kind = "trash",
			icon = ICONS.trash,
			label = "Trash",
			path = CFG.trash .. "/files",
			mounted = true,
			trash = d.trash,
		}
	end
	return list
end

local function selectable(list)
	local ids = {}
	for _, e in ipairs(list) do
		if e.id and e.kind ~= "none" then
			ids[#ids + 1] = e.id
		end
	end
	return ids
end

local function find(list, id)
	for _, e in ipairs(list) do
		if e.id == id then
			return e
		end
	end
end

local function bar(pct, sel, C)
	local fill = math.floor(pct / 10 + 0.5)
	local col = pct >= 80 and C.e or C.p
	local fs, rs, ps
	if sel then
		fs, rs, ps = ui.Style():fg(C.on_p):bold(), ui.Style():fg(C.on_p):dim(), ui.Style():fg(C.on_p)
	else
		fs, rs, ps = ui.Style():fg(col), ui.Style():fg(C.track), ui.Style():fg(col)
	end
	return {
		ui.Span("    "),
		ui.Span(string.rep("━", fill)):style(fs),
		ui.Span(string.rep("━", 10 - fill)):style(rs),
		ui.Span(string.format(" %d%%", pct)):style(ps),
	}
end

-- Builds the screen lines of one entry.
local function render_entry(e, w, C, here, sel, full)
	if e.head then
		return { ui.Line(e.head):style(ui.Style():fg(C.s):bold()) }
	end

	local base = sel and ui.Style():fg(C.on_p):bg(C.p) or ui.Style()
	local function pad(spans, used)
		if used < w then
			spans[#spans + 1] = ui.Span(string.rep(" ", w - used))
		end
		return ui.Line(spans):style(base)
	end
	local function plain(style) return sel and ui.Style():fg(C.on_p) or style end
	local lines = {}

	-- first line: mark icon label ... right
	local label, right, rstyle, lstyle = e.label, "", ui.Style():fg(C.dim), ui.Style()
	if e.kind == "up" or e.kind == "prev" then
		label = e.target and label_of(e.target) or e.empty
		right = " " .. e.badge .. " "
		rstyle = sel and ui.Style():fg(C.on_p):bold() or ui.Style():fg(C.on_s):bg(C.s):bold()
		if not e.target then
			lstyle = ui.Style():fg(C.dim)
		end
	elseif e.kind == "drive" then
		right = e.usage and (full and used_of(e.usage) or readable(e.usage.size)) or (e.mounted and "" or "off")
	elseif e.kind == "dev" or e.kind == "phone" then
		-- ⏏ marks an ejectable device; the keys (e / m) are in the hint line while the column is focused
		right = e.mounted and "⏏" or "off"
		if e.usage and full then
			right = used_of(e.usage) .. " ⏏"
		end
	elseif e.kind == "trash" and e.trash then
		right = e.trash.size and string.format("%d · %s", e.trash.count, readable(e.trash.size))
			or tostring(e.trash.count)
		rstyle = ui.Style():fg(C.t)
	end
	if not e.mounted and e.kind ~= "up" and e.kind ~= "prev" then
		lstyle = ui.Style():fg(C.dim)
	elseif here then
		lstyle = ui.Style():fg(C.p):bold()
	end

	local rw = ui.width(right)
	label = fit(label, w - 4 - rw - (rw > 0 and 1 or 0))
	local used = 4 + ui.width(label)
	local spans = {
		ui.Span(here and "▌" or " "):style(plain(ui.Style():fg(C.p))),
		ui.Span(" " .. e.icon .. " "):style(plain(lstyle)),
		ui.Span(label):style(sel and ui.Style():fg(C.on_p):bold() or lstyle),
	}
	if used + rw < w then
		spans[#spans + 1] = ui.Span(string.rep(" ", w - used - rw))
	end
	spans[#spans + 1] = ui.Span(right):style(sel and ui.Style():fg(C.on_p):bold() or rstyle)
	lines[1] = pad(spans, math.max(used + rw, w))

	-- second line: usage bar, or a dim sub line
	if e.usage then
		local b = bar(e.usage.pct, sel, C)
		lines[2] = pad(b, 4 + 10 + ui.width(string.format(" %d%%", e.usage.pct)))
	else
		local sub
		if e.kind == "up" or e.kind == "prev" then
			sub = e.target and tilde(e.target)
		elseif e.kind == "dev" or e.kind == "phone" then
			sub = e.mounted and tilde(e.path) or "not mounted"
		end
		if sub then
			sub = fit(sub, w - 4)
			lines[2] = pad({ ui.Span("    " .. sub):style(plain(ui.Style():fg(C.dim))) }, 4 + ui.width(sub))
		end
	end
	return lines
end

-- The bottom line: navigation keys, or the actions of the selected row while the column is focused.
local function hint(list)
	if not M._focus then
		return "b places  h up  H back"
	end
	local e = find(list, M._sel)
	if e and (e.kind == "dev" or e.kind == "phone") then
		return e.mounted and "Enter open  e unmount  Esc" or "m mount  Esc"
	end
	return "j/k  Enter open  Esc"
end

-- Lays out all rows for an area; returns { { line = ui.Line, id = id|nil } } of at most area.h rows.
local function layout_rows(area)
	local C = colors()
	local list = entries()
	local cwd = tostring(cx.active.current.cwd)
	local w = area.w

	-- "used / size" on every usage row, or on none, so the column stays even
	local full = true
	for _, e in ipairs(list) do
		if e.usage then
			local right = used_of(e.usage) .. (e.kind == "drive" and "" or " ⏏")
			if 4 + ui.width(e.label) + 1 + ui.width(right) > w then
				full = false
			end
		end
	end

	local blocks, total, heads = {}, 0, 0
	for _, e in ipairs(list) do
		local here = e.path ~= nil and e.path == cwd and e.kind ~= "up" and e.kind ~= "prev"
		local sel = M._focus and e.id ~= nil and e.id == M._sel
		local lines = render_entry(e, w, C, here, sel, full)
		blocks[#blocks + 1] = { lines = lines, id = e.kind ~= "none" and e.id or nil, head = e.head ~= nil }
		total = total + #lines
		heads = heads + (e.head and 1 or 0)
	end

	-- room for one hint line at the bottom; blank lines between sections if they fit
	local gaps = total + (heads - 1) + 1 <= area.h
	local rows = {}
	for i, b in ipairs(blocks) do
		if b.head and gaps and i > 1 then
			rows[#rows + 1] = { line = ui.Line("") }
		end
		for _, l in ipairs(b.lines) do
			rows[#rows + 1] = { line = l, id = b.id }
		end
	end

	local limit = area.h - 1
	-- short terminal: scroll so the selected entry stays visible
	local last = 0
	for i, r in ipairs(rows) do
		if M._focus and r.id == M._sel then
			last = i
		end
	end
	if last > limit then
		local drop = last - limit
		table.move(rows, drop + 1, #rows, 1)
		for i = #rows - drop + 1, #rows do
			rows[i] = nil
		end
	end
	while #rows > limit do
		rows[#rows] = nil
	end
	while #rows < limit do
		rows[#rows + 1] = { line = ui.Line("") }
	end
	rows[#rows + 1] = { line = ui.Line(fit(hint(list), w)):style(ui.Style():fg(C.dim)) }
	return rows, list
end

-- Component ----------------------------------------------------------------

local Places = { _id = "places" }

function Places:new(area, tab) return setmetatable({ _area = area, _tab = tab }, { __index = self }) end

function Places:reflow() return { self } end

function Places:redraw()
	if self._area.w <= 0 or self._area.h <= 0 then
		return {}
	end
	local rows = layout_rows(self._area)
	local lines = {}
	for i, r in ipairs(rows) do
		lines[i] = r.line
	end
	return { ui.List(lines):area(self._area) }
end

local function go(e)
	if e.kind == "up" then
		if e.target then
			ya.emit("leave", {})
		else
			ya.notify { title = "Places", content = "Already at /", timeout = 2 }
		end
	elseif e.kind == "prev" then
		if e.target then
			ya.emit("back", {})
		else
			ya.notify { title = "Places", content = "No previous directory", timeout = 2 }
		end
	elseif not e.mounted or not e.path then
		local hint = (e.kind == "dev" or e.kind == "phone") and ", press m to mount" or ""
		ya.notify { title = "Places", content = e.label .. " is not mounted" .. hint, timeout = 3 }
	else
		ya.emit("cd", { Url(e.path) })
	end
end

function Places:click(event, up)
	if up or not event.is_left then
		return
	end
	local rows = layout_rows(self._area)
	local r = rows[event.y - self._area.y + 1]
	if not r or not r.id then
		return
	end
	local e = find(entries(), r.id)
	if e then
		M._sel = e.id
		go(e)
	end
end

function Places:scroll(event, step) end

function Places:touch(event, step) end

-- Sync blocks used from the async key loop -----------------------------------

-- Returns nil on success, or the minimum terminal width when the column is hidden.
local set_focus = ya.sync(function(st, on)
	if on and not st._visible then
		return CFG.min_width
	end
	st._focus = on
	if on then
		local list = entries()
		local cur = st._sel and find(list, st._sel)
		if not cur or cur.kind == "none" then
			local cwd = tostring(cx.active.current.cwd)
			st._sel = "back:up"
			for _, e in ipairs(list) do
				if e.id and e.path == cwd and e.kind ~= "up" and e.kind ~= "prev" then
					st._sel = e.id
					break
				end
			end
		end
	end
	ui.render()
end)

local move = ya.sync(function(st, delta)
	local ids = selectable(entries())
	local at = 1
	for i, id in ipairs(ids) do
		if id == st._sel then
			at = i
		end
	end
	st._sel = ids[(at - 1 + delta) % #ids + 1]
	ui.render()
end)

-- Returns a plain copy of the selected entry (or the entry with the given id).
local selected = ya.sync(function(st, id)
	local e = find(entries(), id or st._sel)
	if not e or e.kind == "none" then
		return nil
	end
	return {
		id = e.id,
		kind = e.kind,
		label = e.label,
		path = e.path,
		src = e.src,
		mounted = e.mounted,
		target = e.target,
		mount_cmd = e.mount_cmd,
		unmount_cmd = e.unmount_cmd,
		cwd = tostring(cx.active.current.cwd),
	}
end)

local first_device = ya.sync(function()
	for _, dev in ipairs(M._data.devices) do
		if dev.path then
			return dev.path
		end
	end
end)

local function run(cmd, args)
	local out, err = Command(cmd):arg(args):stdout(Command.PIPED):stderr(Command.PIPED):output()
	if not out then
		return false, string.format("%s: %s", cmd, err), true
	elseif not out.status.success then
		local msg = (out.stderr ~= "" and out.stderr or out.stdout):gsub("%s+$", "")
		return false, msg ~= "" and msg or string.format("%s failed (exit code %s)", cmd, out.status.code)
	end
	return true
end

-- Runs a configured command list with the path appended as the last argument.
local function run_with(list, path)
	local args = {}
	for i = 2, #list do
		args[#args + 1] = list[i]
	end
	args[#args + 1] = path
	return run(list[1], args)
end

local function notify(content, level)
	ya.notify { title = "Places", content = content, timeout = level == "error" and 6 or 3, level = level or "info" }
end

local refresh_now = ya.sync(function() refresh() end)

local function unmount(e)
	if (e.kind ~= "dev" and e.kind ~= "phone") or not e.mounted then
		return
	end
	if under(e.cwd, e.path) then
		ya.emit("cd", { Url(HOME) })
		ya.sleep(0.2)
	end
	local ok, err
	if e.kind == "phone" then
		ok, err = run_with(e.unmount_cmd, e.path)
		if ok then
			fs.remove("dir", Url(e.path)) -- the empty mount point, so it does not clutter its parent
		end
	else
		-- udiskie-umount when installed (it also locks LUKS devices), plain udisks2 otherwise
		local missing
		ok, err, missing = run("udiskie-umount", { e.path })
		if missing then
			ok, err = run("udisksctl", { "unmount", "--no-user-interaction", "-b", e.src })
		end
	end
	if ok then
		refresh_now()
		notify("Unmounted " .. e.label)
	else
		notify(err, "error")
	end
end

local function mount(e)
	if (e.kind ~= "dev" and e.kind ~= "phone") or e.mounted then
		return
	end
	local ok, err
	if e.kind == "phone" then
		local existed = fs.cha(Url(e.path)) ~= nil
		fs.create("dir_all", Url(e.path))
		ok, err = run_with(e.mount_cmd, e.path)
		if not ok and not existed then
			fs.remove("dir", Url(e.path)) -- the mount point we just made, only while empty
		end
	else
		ok, err = run("udisksctl", { "mount", "--no-user-interaction", "-b", e.src })
	end
	if ok then
		refresh_now()
		notify("Mounted " .. e.label)
	else
		notify(err, "error")
	end
end

local KEYS = {
	{ on = "j", act = "down" },
	{ on = "<Down>", act = "down" },
	{ on = "k", act = "up" },
	{ on = "<Up>", act = "up" },
	{ on = "<Enter>", act = "go" },
	{ on = "l", act = "go" },
	{ on = "<Right>", act = "go" },
	{ on = "h", act = "leave" },
	{ on = "<Left>", act = "leave" },
	{ on = "H", act = "back" },
	{ on = "e", act = "unmount" },
	{ on = "m", act = "mount" },
	{ on = "b", act = "quit" },
	{ on = "<Esc>", act = "quit" },
	{ on = "q", act = "quit" },
}

local function focus_loop()
	local cands = {}
	for i, k in ipairs(KEYS) do
		cands[i] = { on = k.on }
	end

	local hidden = set_focus(true)
	if hidden then
		return notify(string.format("The places column is hidden below %d terminal columns", hidden))
	end
	while true do
		local i = ya.which { cands = cands, silent = true }
		local act = i and KEYS[i].act or "quit"
		if act == "down" then
			move(1)
		elseif act == "up" then
			move(-1)
		elseif act == "go" then
			local e = selected()
			if e then
				go(e)
				if e.mounted or e.kind == "up" or e.kind == "prev" then
					break
				end
			end
		elseif act == "leave" then
			ya.emit("leave", {})
			break
		elseif act == "back" then
			ya.emit("back", {})
			break
		elseif act == "unmount" then
			local e = selected()
			if e then
				unmount(e)
			end
		elseif act == "mount" then
			local e = selected()
			if e then
				mount(e)
			end
		else
			break
		end
	end
	set_focus(false)
end

-- Entry points -------------------------------------------------------------

function M:entry(job)
	local action, arg = job.args[1], job.args[2]
	if action == "jump" then
		if arg == "usb" then
			local path = first_device()
			if path then
				ya.emit("cd", { Url(path) })
			else
				notify("No removable device mounted")
			end
		elseif arg == "phone" then
			local e = selected("phone")
			if not e then
				notify("No phone configured, see the phone option in setup()")
			elseif e.mounted then
				ya.emit("cd", { Url(e.path) })
			else
				notify(e.label .. " is not mounted, press b, select it and press m")
			end
		end
		return
	end
	focus_loop()
end

local function place(it)
	if type(it) == "string" then
		it = { path = it }
	end
	local path = expand(it.path)
	local name = basename(path)
	return {
		id = "place:" .. path,
		path = path,
		label = it.label or (path == HOME and "Home" or name),
		icon = it.icon or (path == HOME and ICONS.home) or PLACE_ICONS[name] or ICONS.folder,
	}
end

function M:setup(opts)
	opts = opts or {}

	CFG.width = opts.width or CFG.width
	CFG.min_width = opts.min_width or CFG.min_width
	CFG.colors = opts.colors or {}
	for k, v in pairs(opts.labels or {}) do
		CFG.labels[expand(k)] = v
	end

	if opts.drives then
		CFG.drives = {}
		for _, d in ipairs(opts.drives) do
			local path = expand(type(d) == "string" and d or d.path)
			d = type(d) == "table" and d or {}
			CFG.drives[#CFG.drives + 1] = {
				id = "drive:" .. path,
				path = path,
				label = d.label or CFG.labels[path] or (path == "/" and "Root" or basename(path)),
				icon = d.icon or drive_icon(path),
			}
		end
	end

	if opts.phone and opts.phone.path then
		local ph = opts.phone
		local path = expand(ph.path)
		CFG.phone = {
			path = path,
			label = ph.label or basename(path),
			icon = ph.icon or ICONS.phone,
			mount_cmd = argv(ph.mount_cmd or { "simple-mtpfs" }),
			unmount_cmd = argv(ph.unmount_cmd or { "fusermount", "-u" }),
		}
	end

	local places = opts.places
		or { "~", "~/Desktop", "~/Documents", "~/Downloads", "~/Pictures", "~/Music", "~/Videos" }
	CFG.places = {}
	for _, it in ipairs(places) do
		CFG.places[#CFG.places + 1] = place(it)
	end

	if opts.trash == false then
		CFG.trash = nil
	elseif opts.trash then
		CFG.trash = expand(opts.trash)
	end

	local layout, build = Tab.layout, Tab.build

	function Tab:layout()
		self._places = self._area.w >= CFG.min_width
		M._visible = self._places
		if not self._places then
			return layout(self)
		end

		local r = rt.mgr.ratio
		local cur, pre = r[2], r[3]
		if cur + pre == 0 then
			cur, pre = 4, 3
		end
		local width = math.max(1, math.min(M._width or CFG.width, self._area.w - 20))
		local outer = ui.Layout()
			:direction(ui.Layout.HORIZONTAL)
			:constraints({ ui.Constraint.Length(width), ui.Constraint.Fill(1) })
			:split(self._area)
		local inner = ui.Layout()
			:direction(ui.Layout.HORIZONTAL)
			:constraints({ ui.Constraint.Ratio(cur, cur + pre), ui.Constraint.Ratio(pre, cur + pre) })
			:split(outer[2])
		self._chunks = { outer[1], inner[1], inner[2] }
	end

	function Tab:build()
		if not self._places then
			return build(self)
		end
		local c = self._chunks
		local p = c[2].w > 0 and 0 or 1
		self._children = {
			Places:new(c[1]:pad(ui.Pad(0, 1, 0, 1)), self._tab),
			Current:new(c[2]:pad(ui.Pad.x(1)), self._tab),
			Preview:new(c[3]:pad(ui.Pad(0, 1, 0, p)), self._tab),
			Rails:new(c, self._tab),
			-- markers of the current pane only (Markers:new would also mark the parent in c[1])
			setmetatable({ _chunks = c, _tab = self._tab, _children = { Marker:new(c[2], self._tab.current) } }, {
				__index = Markers,
			}),
		}
	end

	-- Yazi's left rail sets the parent:current:preview ratio, but this layout has a fixed-width
	-- column and splits the rest by current:preview, so the built-in drag moved the right rail.
	-- Dragging it resizes the column instead and keeps current and preview at their widths in cells.
	local drag = Rail.drag
	function Rail:drag(event)
		if self._id ~= "rail-left" or not M._visible then
			return drag(self, event)
		elseif event.type ~= "legacy" then
			return
		end
		local c = self._chunks
		-- same cap as Tab:layout, and at least 10 cells for the current pane
		local upper = math.min(c[1].w + c[2].w - 10, c[1].w + c[2].w + c[3].w - 20)
		if upper < 16 then
			return
		end
		local width = math.min(math.max(16, event.x - c[1].x), upper)
		if width ~= c[1].w then
			M._width = width
			-- r[1] only matters in Yazi's own layout on a narrow terminal; keep it in proportion there.
			-- A hidden preview (width 0) stays hidden.
			rt.mgr.ratio = { width, math.max(1, c[1].w + c[2].w - width), c[3].w }
			ui.render()
		end
	end

	-- While the column has focus the current pane's hovered row is only underlined, so the
	-- reversed bar marks where the keys go.
	local style = Entity.style
	function Entity:style()
		if M._focus and M._visible and self._file.is_hovered and self._file.in_current then
			return (self._file:style() or ui.Style()):underline()
		end
		return style(self)
	end

	Status:children_add(function()
		if not M._focus then
			return ""
		end
		local C = colors()
		local alt = th.mode.normal_alt:bg() or "reset"
		return ui.Line {
			ui.Span(" PLACES "):style(ui.Style():fg(C.on_s):bg(C.s):bold()),
			ui.Span(th.status.sep_left.close):style(ui.Style():fg(C.s):bg(alt)),
		}
	end, 1500, Status.LEFT)

	-- "ind-stash" fires before every cd with its source (cd, enter, leave, back, forward…).
	-- It is undocumented; returning nil would skip Yazi's backstack push (never the cd itself).
	ps.sub("ind-stash", function(body)
		local ok, err = pcall(track, body)
		if not ok then
			ya.err("places: history tracking failed: " .. tostring(err))
		end
		return body
	end)
	-- closing a tab switches the active one, so "tab" also fires after every close
	ps.sub("tab", prune_hist)
	ps.sub("cd", function()
		if ya.time() - M._stamp > THROTTLE then
			refresh()
		end
	end)
	ps.sub("mount", refresh)
	local function trash_changed()
		M._trash_dirty = true
		refresh()
	end
	ps.sub("trash", trash_changed)
	ps.sub("delete", trash_changed)

	refresh()
end

return M
