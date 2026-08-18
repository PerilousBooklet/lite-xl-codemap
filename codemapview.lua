-- codemapview.lua
--
-- Custom View for the "codemap" plugin.
--
-- Draws one "card" per source file. Each card shows the file name (header),
-- then a bold "Variables" title with the variable/field/constant names found
-- in that file, then a bold "Functions" title with the function/method names.
--
-- Names that occur in more than one file are connected with a thin line so
-- you can visually spot files that share a symbol name.
--
-- NOTE on lines: Lite XL's renderer only exposes axis-aligned rectangle and
-- text drawing (renderer.draw_rect / renderer.draw_text) -- there is no
-- built-in primitive for arbitrary diagonal lines. draw_link() below fakes a
-- line by stamping small square dots along it. It looks fine at normal zoom
-- levels but is not a "real" vector line, and drawing thousands of them is
-- not free -- see min_link_name_length / ignored_names in init.lua for ways
-- to cut down clutter/cost.
--
-- Scrolling/zooming follow the pattern from the official "Writing Plugins:
-- Views" guide (https://lite-xl.com/developer-guide/writing-plugins/views/):
-- self.scrollable = true plus get_scrollable_size()/get_h_scrollable_size()
-- gives us Lite XL's own scrollbar dragging and layout math for free; we
-- only add our own logic for click-to-open, hover highlighting, panning and
-- zoom.

local core = require "core"
local style = require "core.style"
local keymap = require "core.keymap"

local View = require "core.view"

local CodeMapView = View:extend()

-- TODO: lines should be anchored better
-- TODO: fix small layout errors
-- TODO: separate lists of vars/functions more clearly

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end


local function short_filename(path)
  return path:match("[^\\/]+$") or path
end


-- Faux-bold: draw the text twice, offset by one pixel. Lite XL does not
-- ship a bold font variant by default, so this is the cheap approximation
-- other plugins commonly use instead of shipping/loading a second font file.
local function draw_text_bold(font, text, x, y, color)
  renderer.draw_text(font, text, x + 1, y, color)
  return renderer.draw_text(font, text, x, y, color)
end


-- Approximates a straight line by stamping small dots along it, since the
-- renderer has no native line-drawing call.
local function draw_link(x1, y1, x2, y2, color, thickness, dot_gap)
  local dx, dy = x2 - x1, y2 - y1
  local dist = math.sqrt(dx * dx + dy * dy)
  if dist < 1 then return end
  dot_gap = dot_gap or 3
  local steps = math.max(1, math.ceil(dist / dot_gap))
  local sx, sy = dx / steps, dy / steps
  local half = thickness / 2
  for i = 0, steps do
    local px, py = x1 + sx * i, y1 + sy * i
    renderer.draw_rect(px - half, py - half, thickness, thickness, color)
  end
end


-- somber, low-contrast palette; overridable via config.plugins.codemap.colors
CodeMapView.default_colors = {
  background     = { 24, 26, 30, 255 },
  card_bg        = { 32, 34, 39, 255 },
  card_border    = { 48, 51, 58, 255 },
  filename       = { 210, 212, 218, 255 },
  section_title  = { 150, 155, 165, 255 },
  var_name       = { 140, 170, 180, 255 },
  func_name      = { 175, 150, 170, 255 },
  row_hover      = { 45, 48, 55, 255 },
  link           = { 90, 100, 115, 140 },
  overlay_bg     = { 0, 0, 0, 120 },
  overlay_text   = { 200, 200, 200, 255 },
}


function CodeMapView:new(codemap)
  CodeMapView.super.new(self)
  self.codemap = codemap
  self.colors = (codemap.config and codemap.config.colors) or CodeMapView.default_colors

  self.scrollable = true -- lets the base View draw+drag both scrollbars for us

  self.zoom = 1.0
  self.min_zoom = 0.4
  self.max_zoom = 3.0
  self.base_font_size = 13
  self.font_cache = {}

  self.cards = {}
  self.rows = {}
  self.name_positions = {}
  self.content_w = 0
  self.content_h = 0
  self.data_version = -1

  self.hovered_row = nil
  self.hovered_card = nil
  self.panning = nil
  self.cursor = "arrow"
end


function CodeMapView:get_name()
  return "Code Map"
end


function CodeMapView:get_scrollable_size()
  return self.content_h
end


function CodeMapView:get_h_scrollable_size()
  return self.content_w
end


function CodeMapView:get_font()
  local size = clamp(math.floor(self.base_font_size * self.zoom + 0.5), 6, 96)
  if not self.font_cache[size] then
    -- font:copy(size) is the same technique the bundled "scale" plugin uses
    -- to redraw the UI at a different font size.
    self.font_cache[size] = style.font:copy(size)
  end
  return self.font_cache[size]
end


-- Recomputes card sizes/positions and symbol row rectangles (in content
-- space, i.e. unaffected by scroll). Called whenever the underlying data
-- changes, the view is resized, or the zoom level changes.
function CodeMapView:relayout()
  local files = self.codemap.data.files
  local font = self:get_font()
  local line_h = font:get_height() + 4 * self.zoom
  local card_w = 240 * self.zoom
  local gap = 24 * self.zoom
  local pad = 8 * self.zoom
  local header_h = font:get_height() + 12 * self.zoom
  local title_h = line_h

  self.cards = {}
  self.rows = {}
  self.name_positions = {}

  local n = #files
  if n == 0 then
    self.content_w, self.content_h = 0, 0
    self.data_version = self.codemap.data.version
    return
  end

  local cols = math.max(1, math.floor(self.size.x / (card_w + gap)))

  -- pass 1: card heights
  local heights = {}
  for i, f in ipairs(files) do
    heights[i] = header_h + title_h + #f.variables * line_h
                          + title_h + #f.functions * line_h + pad * 2
  end

  -- pass 2: grid-row (not symbol-row) max heights
  local row_of, row_max_h = {}, {}
  for i = 1, n do
    local r = math.floor((i - 1) / cols)
    row_of[i] = r
    row_max_h[r] = math.max(row_max_h[r] or 0, heights[i])
  end

  local row_y, r, y = {}, 0, gap
  while row_max_h[r] do
    row_y[r] = y
    y = y + row_max_h[r] + gap
    r = r + 1
  end

  -- pass 3: place cards + symbol rows
  local function add_symbol(list, kind, cx, yy)
    for _, sym in ipairs(list) do
      local row = {
        x = cx + pad, y = yy, w = card_w - pad * 2, h = line_h,
        name = sym.name, line = sym.line, col = sym.col,
        file = sym._file, kind = kind,
      }
      table.insert(self.rows, row)
      local positions = self.name_positions[sym.name]
      if not positions then positions = {}; self.name_positions[sym.name] = positions end
      table.insert(positions, { x = cx + card_w, y = yy + line_h / 2, file = sym._file })
      yy = yy + line_h
    end
    return yy
  end

  for i, f in ipairs(files) do
    local c = (i - 1) % cols
    local cx = gap + c * (card_w + gap)
    local cy = row_y[row_of[i]]

    local card = {
      x = cx, y = cy, w = card_w, h = heights[i],
      header_h = header_h, filename = f.filename, label = short_filename(f.filename),
    }
    table.insert(self.cards, card)

    -- tag each symbol with its owning file (cheap, avoids passing it through
    -- add_symbol's arg list)
    for _, v in ipairs(f.variables) do v._file = f.filename end
    for _, fn in ipairs(f.functions) do fn._file = f.filename end

    local yy = cy + header_h
    card.var_title_y = yy
    yy = add_symbol(f.variables, "variable", cx, yy + title_h)
    card.func_title_y = yy
    add_symbol(f.functions, "function", cx, yy + title_h)
  end

  self.content_w = gap + cols * (card_w + gap)
  self.content_h = y
  self.data_version = self.codemap.data.version

  self.scroll.x = clamp(self.scroll.x, 0, math.max(0, self.content_w - self.size.x))
  self.scroll.y = clamp(self.scroll.y, 0, math.max(0, self.content_h - self.size.y))
  self.scroll.to.x, self.scroll.to.y = self.scroll.x, self.scroll.y
end


function CodeMapView:set_zoom(z)
  z = clamp(z, self.min_zoom, self.max_zoom)
  if z == self.zoom then return end
  local ratio = z / self.zoom
  self.zoom = z
  self.scroll.x = self.scroll.x * ratio
  self.scroll.y = self.scroll.y * ratio
  self:relayout()
end


function CodeMapView:update(...)
  CodeMapView.super.update(self, ...)
  if self.data_version ~= self.codemap.data.version
     or self._last_w ~= self.size.x or self._last_h ~= self.size.y then
    self._last_w, self._last_h = self.size.x, self.size.y
    self:relayout()
  end
end


function CodeMapView:row_at(cx, cy)
  for _, row in ipairs(self.rows) do
    if cx >= row.x and cx <= row.x + row.w and cy >= row.y and cy <= row.y + row.h then
      return row
    end
  end
end


function CodeMapView:card_header_at(cx, cy)
  for _, card in ipairs(self.cards) do
    if cx >= card.x and cx <= card.x + card.w
       and cy >= card.y and cy <= card.y + card.header_h then
      return card
    end
  end
end


function CodeMapView:on_mouse_moved(x, y, dx, dy, ...)
  if CodeMapView.super.on_mouse_moved(self, x, y, dx, dy, ...) then return true end

  if self.panning then
    self.scroll.x = clamp(self.scroll.x - dx, 0, math.max(0, self.content_w - self.size.x))
    self.scroll.y = clamp(self.scroll.y - dy, 0, math.max(0, self.content_h - self.size.y))
    self.scroll.to.x, self.scroll.to.y = self.scroll.x, self.scroll.y
    return true
  end

  local ox, oy = self:get_content_offset()
  local cx, cy = x - ox, y - oy
  local row = self:row_at(cx, cy)
  local card = (not row) and self:card_header_at(cx, cy) or nil
  self.hovered_row = row
  self.hovered_card = card
  self.cursor = (row or card) and "hand" or "arrow"
end


function CodeMapView:on_mouse_pressed(button, x, y, clicks)
  if CodeMapView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end

  if button == "middle" then
    self.panning = true
    return true
  end
  if button ~= "left" then return false end

  local ox, oy = self:get_content_offset()
  local cx, cy = x - ox, y - oy

  local card = self:card_header_at(cx, cy)
  if card then
    self.codemap.open_location(card.filename, 1, 1)
    return true
  end

  local row = self:row_at(cx, cy)
  if row then
    self.codemap.open_location(row.file, row.line, row.col)
    return true
  end

  return false
end


function CodeMapView:on_mouse_released(button, ...)
  CodeMapView.super.on_mouse_released(self, button, ...)
  if button == "middle" then self.panning = nil end
end


function CodeMapView:on_mouse_wheel(y, x)
  local mk = keymap.modkeys
  if mk["ctrl"] then
    self:set_zoom(self.zoom * (y > 0 and 1.1 or 1 / 1.1))
    return true
  end
  if mk["shift"] and not x then
    -- turn a plain vertical wheel into horizontal scroll while shift is held
    self.scroll.to.x = clamp(self.scroll.to.x - y * 50, 0, math.max(0, self.content_w - self.size.x))
    return true
  end
  return CodeMapView.super.on_mouse_wheel(self, y, x)
end


-- Names shorter than min_link_name_length, or in ignored_names, are never
-- linked -- keeps generic identifiers like "i"/"tmp"/"err" from turning
-- every card into a spiderweb.
local function should_link(name, cfg)
  if #name < (cfg.min_link_name_length or 3) then return false end
  if cfg.ignored_names and cfg.ignored_names[name] then return false end
  return true
end


function CodeMapView:draw_links(ox, oy)
  local cfg = self.codemap.config
  local color = self.colors.link
  for name, occurrences in pairs(self.name_positions) do
    if should_link(name, cfg) then
      local seen, unique = {}, {}
      for _, p in ipairs(occurrences) do
        if not seen[p.file] then
          seen[p.file] = true
          table.insert(unique, p)
        end
      end
      for i = 1, #unique - 1 do
        local a, b = unique[i], unique[i + 1]
        draw_link(ox + a.x, oy + a.y, ox + b.x, oy + b.y, color, 1.8 * self.zoom)
      end
    end
  end
end


function CodeMapView:draw_card(card, sx, sy)
  local font = self:get_font()
  local c = self.colors

  renderer.draw_rect(sx, sy, card.w, card.h, c.card_bg)
  renderer.draw_rect(sx, sy, card.w, 1, c.card_border)
  renderer.draw_rect(sx, sy, 1, card.h, c.card_border)
  renderer.draw_rect(sx + card.w - 1, sy, 1, card.h, c.card_border)
  renderer.draw_rect(sx, sy + card.h - 1, card.w, 1, c.card_border)

  if self.hovered_card == card then
    renderer.draw_rect(sx, sy, card.w, card.header_h, c.row_hover)
  end
  draw_text_bold(font, card.label, sx + 8 * self.zoom, sy + 4 * self.zoom, c.filename)
  renderer.draw_rect(sx, sy + card.header_h, card.w, 1, c.card_border)

  draw_text_bold(font, "Variables", sx + 8 * self.zoom, sy + (card.var_title_y - card.y), c.section_title)
  draw_text_bold(font, "Functions", sx + 8 * self.zoom, sy + (card.func_title_y - card.y), c.section_title)
end


function CodeMapView:draw_row(row, sx, sy)
  local font = self:get_font()
  local c = self.colors
  if self.hovered_row == row then
    renderer.draw_rect(sx, sy, row.w, row.h, c.row_hover)
  end
  local color = row.kind == "function" and c.func_name or c.var_name
  local text = row.name
  while font:get_width(text) > row.w and #text > 1 do
    text = text:sub(1, #text - 1)
  end
  if text ~= row.name then text = text .. "\xE2\x80\xA6" end -- ellipsis
  renderer.draw_text(font, text, sx, sy + 2 * self.zoom, color)
end


function CodeMapView:draw_overlay()
  local font = style.font:copy(12)
  local text = string.format(
    "%d files  |  zoom %d%%  |  ctrl+wheel zoom, middle-drag / shift+wheel pan",
    #self.codemap.data.files, math.floor(self.zoom * 100 + 0.5))
  local tw = font:get_width(text)
  local x = self.position.x + self.size.x - tw - 10
  local y = self.position.y + self.size.y - font:get_height() - 6
  renderer.draw_rect(x - 6, y - 2, tw + 12, font:get_height() + 6, self.colors.overlay_bg)
  renderer.draw_text(font, text, x, y, self.colors.overlay_text)
end


function CodeMapView:draw()
  self:draw_background(self.colors.background)

  if #self.codemap.data.files == 0 then
    local font = self:get_font()
    local msg = "No project scanned yet -- run \"Code Map: Scan Project\" (ctrl+alt+shift+m)"
    renderer.draw_text(font, msg, self.position.x + 16, self.position.y + 16, self.colors.section_title)
    return
  end

  local ox, oy = self:get_content_offset()
  local x0, y0 = self.position.x, self.position.y
  local x1, y1 = x0 + self.size.x, y0 + self.size.y

  -- cards (background/border/header/titles), culled to the visible area
  for _, card in ipairs(self.cards) do
    local sx, sy = ox + card.x, oy + card.y
    if sx + card.w >= x0 and sx <= x1 and sy + card.h >= y0 and sy <= y1 then
      self:draw_card(card, sx, sy)
    end
  end

  -- symbol rows
  for _, row in ipairs(self.rows) do
    local sx, sy = ox + row.x, oy + row.y
    if sy + row.h >= y0 and sy <= y1 and sx + row.w >= x0 and sx <= x1 then
      self:draw_row(row, sx, sy)
    end
  end

  -- cross-file reference lines, drawn on top
  self:draw_links(ox, oy)

  -- built-in scrollbars (both axes, since get_h_scrollable_size is overridden)
  self:draw_scrollbar()

  self:draw_overlay()
end


return CodeMapView
