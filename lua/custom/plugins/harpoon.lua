local function harpoon_list()
  return require("harpoon"):list()
end

local function warn(message)
  vim.notify("Harpoon: " .. message, vim.log.levels.WARN)
end

local function addable_buffer()
  local name = vim.api.nvim_buf_get_name(0)
  if name == "" then
    warn("current buffer has no file, nothing to mark")
    return false
  end
  if vim.fn.isdirectory(name) == 1 then
    warn("current buffer is a directory, nothing to mark")
    return false
  end
  return true
end

local function is_abs(p)
  return p:sub(1, 1) == "/" or p:match("^%a:") ~= nil
end

local function abspath(p)
  return vim.fn.fnamemodify(p, ":p")
end

-- Harpoon stores paths relative to the list root; resolve to absolute.
local function harpoon_abspath(list, value)
  if not value or value == "" then
    return nil
  end
  if is_abs(value) then
    return abspath(value)
  end
  local root = vim.fn.getcwd()
  if list and list.config and list.config.get_root_dir then
    local ok, r = pcall(list.config.get_root_dir)
    if ok and r and r ~= "" then
      root = r
    end
  end
  return abspath(root .. "/" .. value)
end

local function buf_abspath(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return abspath(name)
end

local function list_item_at(list, i)
  if list.get then
    local ok, item = pcall(function()
      return list:get(i)
    end)
    if ok and item then
      return item
    end
  end
  return list.items and list.items[i] or nil
end

local function snapshot_paths(list)
  local out = {}
  local len = 0
  if list.length then
    local ok, n = pcall(function()
      return list:length()
    end)
    if ok and type(n) == "number" then
      len = n
    end
  end
  for i = 1, len do
    local item = list_item_at(list, i)
    if item and item.value and item.value ~= "" then
      local path = harpoon_abspath(list, item.value)
      if path then
        out[#out + 1] = { value = item.value, path = path }
      end
    end
  end
  return out
end

local function find_tab_with(path)
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if vim.api.nvim_tabpage_is_valid(tab) then
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_is_valid(win) then
          local buf = vim.api.nvim_win_get_buf(win)
          if buf_abspath(buf) == path then
            return tab, win
          end
        end
      end
    end
  end
  return nil
end

local function path_open_in_tabs(path)
  return find_tab_with(path) ~= nil
end

-- Jump to a harpoon index, reusing a tab already showing the file,
-- otherwise opening it in a new tab.
local function select_in_tab(idx)
  local list = harpoon_list()
  local item = list_item_at(list, idx)
  if not item or not item.value or item.value == "" then
    warn("no harpoon item at #" .. idx)
    return
  end
  local path = harpoon_abspath(list, item.value)
  if path then
    local tab, win = find_tab_with(path)
    if tab then
      vim.api.nvim_set_current_tabpage(tab)
      vim.api.nvim_set_current_win(win)
      pcall(function()
        list._index = idx
      end)
      return
    end
  end
  pcall(function()
    list._index = idx
  end)
  list:select(idx, { tabedit = true })
end

-- Wrap-around next/prev that stays in tabs.
local function nav_in_tab(dir)
  local list = harpoon_list()
  local len = list:length()
  if len == 0 then
    warn("harpoon list is empty")
    return
  end
  local cur = buf_abspath(0)
  local cur_idx = nil
  if cur then
    for i = 1, len do
      local item = list_item_at(list, i)
      if item and item.value and harpoon_abspath(list, item.value) == cur then
        cur_idx = i
        break
      end
    end
  end
  cur_idx = cur_idx or list._index or 1
  local idx = ((cur_idx - 1 + dir) % len) + 1
  select_in_tab(idx)
end

local syncing = false

local function tab_sync_enabled()
  return vim.g.harpoon_tab_sync ~= false
end

-- Close every tab showing the given absolute path (keeps last tab,
-- never touches modified buffers).
local function close_tabs_for_path(path)
  if not tab_sync_enabled() or not path then
    return 0
  end
  if syncing then
    return 0
  end
  syncing = true
  local closed = 0
  while true do
    local tabs = vim.api.nvim_list_tabpages()
    if #tabs <= 1 then
      break
    end
    local target = nil
    for _, tab in ipairs(tabs) do
      if vim.api.nvim_tabpage_is_valid(tab) then
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
          if vim.api.nvim_win_is_valid(win) then
            local buf = vim.api.nvim_win_get_buf(win)
            if buf_abspath(buf) == path then
              if vim.bo[buf].modified then
                vim.notify("Harpoon: kept modified tab for " .. vim.fn.fnamemodify(path, ":~:."))
                target = nil
              else
                target = tab
              end
              break
            end
          end
        end
      end
      if target then
        break
      end
    end
    if not target then
      break
    end
    vim.api.nvim_set_current_tabpage(target)
    vim.cmd("tabclose")
    closed = closed + 1
  end
  syncing = false
  return closed
end

local function close_tabs_for_removed(before, after)
  local alive = {}
  for _, e in ipairs(after) do
    alive[e.path] = true
  end
  for _, e in ipairs(before) do
    if not alive[e.path] and not path_open_in_tabs(e.path) then
      -- already gone from every tab, nothing to do
    elseif not alive[e.path] then
      close_tabs_for_path(e.path)
    end
  end
end

local pending_snapshot = nil
local last_tab_snapshot = {}

local sync_setup_done = false

local function setup_tab_sync()
  if sync_setup_done then
    return
  end
  sync_setup_done = true

  local harpoon_ok, harpoon = pcall(require, "harpoon")
  if harpoon_ok and harpoon.extend then
    -- API removals (remove/remove_at/clear) also close matching tabs.
    harpoon:extend({
      REMOVE = function(data)
        if not tab_sync_enabled() or syncing then
          return
        end
        local item = data and (data.item or data[1])
        local value = item and item.value
        if not value then
          return
        end
        local ok, list = pcall(harpoon_list)
        if not ok then
          return
        end
        local path = harpoon_abspath(list, value)
        if path then
          close_tabs_for_path(path)
        end
      end,
    })
  end

  -- Remember which files the abandoned tab showed, so TabClosed can
  -- drop exactly those marks (never unrelated unopened marks).
  vim.api.nvim_create_autocmd("TabLeave", {
    group = vim.api.nvim_create_augroup("HarpoonTabSync", { clear = true }),
    callback = function()
      last_tab_snapshot = {}
      local ok, tab = pcall(vim.api.nvim_get_current_tabpage)
      if not ok then
        return
      end
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_is_valid(win) then
          local buf = vim.api.nvim_win_get_buf(win)
          local name = vim.api.nvim_buf_get_name(buf)
          if name ~= "" and vim.bo[buf].buftype == "" then
            last_tab_snapshot[#last_tab_snapshot + 1] = abspath(name)
          end
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("TabClosed", {
    group = "HarpoonTabSync",
    callback = function()
      if not tab_sync_enabled() or syncing then
        return
      end
      if #last_tab_snapshot == 0 then
        return
      end
      local ok, list = pcall(harpoon_list)
      if not ok or not list.get_by_value then
        last_tab_snapshot = {}
        return
      end
      syncing = true
      for _, path in ipairs(last_tab_snapshot) do
        if not path_open_in_tabs(path) then
          local before = list:length()
          -- find the stored (possibly relative) value by comparing paths
          for i = 1, before do
            local item = list_item_at(list, i)
            if item and item.value and harpoon_abspath(list, item.value) == path then
              if list.remove_at then
                list:remove_at(i)
              elseif list.remove then
                list:remove(item)
              end
              vim.notify("Harpoon: unmarked " .. vim.fn.fnamemodify(path, ":~:.") .. " (tab closed)")
              break
            end
          end
        end
      end
      last_tab_snapshot = {}
      syncing = false
    end,
  })
end

return {
  {
    "ThePrimeagen/harpoon",
    version = "harpoon2",
    deps = { "plenary.nvim" },
    keys = {
      {
        "<leader>ha",
        function()
          if not addable_buffer() then
            return
          end
          -- No item cap: harpoon appends (and dedupes) without a limit.
          local list = harpoon_list()
          local before = list:length()
          list:add()
          local after = list:length()
          if after > before then
            vim.notify(string.format("Harpoon: marked #%d (%d total)", after, after))
          else
            vim.notify("Harpoon: already marked")
          end
        end,
        desc = "Harpoon add (no limit)",
      },
      {
        "<leader>hx",
        function()
          local list = harpoon_list()
          local cur = buf_abspath(0)
          if not cur then
            warn("current buffer has no file, nothing to unmark")
            return
          end
          local len = list:length()
          for i = 1, len do
            local item = list_item_at(list, i)
            if item and item.value and harpoon_abspath(list, item.value) == cur then
              if list.remove_at then
                list:remove_at(i)
              else
                list:remove(item)
              end
              vim.notify("Harpoon: unmarked " .. vim.fn.fnamemodify(cur, ":~:."))
              close_tabs_for_path(cur)
              return
            end
          end
          warn("current file is not marked")
        end,
        desc = "Harpoon unmark + close tab",
      },
      {
        "<leader>hO",
        function()
          local list = harpoon_list()
          local len = list:length()
          if len == 0 then
            warn("harpoon list is empty")
            return
          end
          local cur_tab = vim.api.nvim_get_current_tabpage()
          local opened = 0
          for i = 1, len do
            local item = list_item_at(list, i)
            if item and item.value then
              local path = harpoon_abspath(list, item.value)
              if path and not path_open_in_tabs(path) then
                select_in_tab(i)
                opened = opened + 1
              end
            end
          end
          if vim.api.nvim_tabpage_is_valid(cur_tab) then
            vim.api.nvim_set_current_tabpage(cur_tab)
          end
          vim.notify(string.format("Harpoon: %d mark(s) open in tabs", len))
          _ = opened
        end,
        desc = "Harpoon open all marks in tabs",
      },
      {
        "<leader>hS",
        function()
          vim.g.harpoon_tab_sync = not tab_sync_enabled()
          vim.notify("Harpoon tab sync " .. (tab_sync_enabled() and "ON" or "OFF"))
        end,
        desc = "Harpoon toggle tab sync",
      },
      {
        "<leader>hn",
        function()
          nav_in_tab(1)
        end,
        desc = "Harpoon next (wraps, in tab)",
      },
      {
        "<leader>hp",
        function()
          nav_in_tab(-1)
        end,
        desc = "Harpoon prev (wraps, in tab)",
      },
      {
        "<leader>hm",
        function()
          local list = harpoon_list()
          -- harpoon leaves a stale length when its menu closes on a blank line
          if list:length() > 0 and next(list.items) == nil then
            list:clear()
          end
          local ui = require("harpoon").ui
          local will_close = ui.win_id ~= nil
          if not will_close then
            pending_snapshot = snapshot_paths(list)
          end
          ui:toggle_quick_menu(list)
          if will_close then
            -- menu lines deleted by the user arrive here: close their tabs.
            local before = pending_snapshot or {}
            pending_snapshot = nil
            local after = snapshot_paths(list)
            close_tabs_for_removed(before, after)
          end
        end,
        desc = "Harpoon menu",
      },
      {
        "<leader>1",
        function()
          select_in_tab(1)
        end,
        desc = "Harpoon item 1 (tab)",
      },
      {
        "<leader>2",
        function()
          select_in_tab(2)
        end,
        desc = "Harpoon item 2 (tab)",
      },
      {
        "<leader>3",
        function()
          select_in_tab(3)
        end,
        desc = "Harpoon item 3 (tab)",
      },
      {
        "<leader>4",
        function()
          select_in_tab(4)
        end,
        desc = "Harpoon item 4 (tab)",
      },
      {
        "<leader>5",
        function()
          select_in_tab(5)
        end,
        desc = "Harpoon item 5 (tab)",
      },
      {
        "<leader>6",
        function()
          select_in_tab(6)
        end,
        desc = "Harpoon item 6 (tab)",
      },
      {
        "<leader>7",
        function()
          select_in_tab(7)
        end,
        desc = "Harpoon item 7 (tab)",
      },
      {
        "<leader>8",
        function()
          select_in_tab(8)
        end,
        desc = "Harpoon item 8 (tab)",
      },
      {
        "<leader>9",
        function()
          select_in_tab(9)
        end,
        desc = "Harpoon item 9 (tab)",
      },
    },
    config = function()
      require("harpoon"):setup({
        settings = { save_on_toggle = true },
      })
      setup_tab_sync()
    end,
  },
}
