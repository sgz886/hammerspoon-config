-- ~/.hammerspoon/modules/focus.lua
-- 应用聚焦/切换快捷键配置

local common = require("utils.common")
local window_control = require("utils.window_control")   -- ⭐ 引入工具模块
local yabai_panel = require("modules.yabai_panel")
local obsidian_chatbox_management = require("modules.obsidian_chatbox_management")
local kirocli_copy_and_send_to_chatbox_translate = require("modules.kiro-cli_copy_and_send_to_chatbox_translate")

-- 单个绑定示例
-- hs.hotkey.bind({"option"}, "space", function()
--   window_control.toggleApp("Chatbox")
-- end)

-- 批量绑定（推荐做法）
local toggleAppBindings = {
  {mods = {"option"}, key = "space", app = common.CHATBOX_APP},
  {mods = {"control"}, key = "space", app = common.OBSIDIAN_APP},
}

for _, b in ipairs(toggleAppBindings) do
  hs.hotkey.bind(b.mods, b.key, function()
    window_control.toggleApp(b.app)
  end)
end

-- individual bindings
-- todo: 移除下面的实现, 因为在 Obsidian 端实现了
--hs.hotkey.bind({"ctrl", "cmd"}, "z", obsidian_chatbox_management.main)

hs.hotkey.bind({"cmd", "alt"}, "t", kirocli_copy_and_send_to_chatbox_translate.main)

-- Yabai：不开面板，直接执行面板上对应按钮的动作（见 modules/yabai_panel.lua 的 BUTTONS）
local yabaiBindings = {
  {mods = {"control", "option"}, key = "w", action = "up"},      -- 跟上方窗口交换
  {mods = {"control", "option"}, key = "s", action = "down"},    -- 跟下方窗口交换
  {mods = {"control", "option"}, key = "a", action = "left"},    -- 跟左边窗口交换
  {mods = {"control", "option"}, key = "d", action = "right"},   -- 跟右边窗口交换
  {mods = {"control", "option"}, key = "z", action = "float"},   -- toggle float
  {mods = {"control", "option"}, key = "x", action = "split"},   -- toggle split
}

for _, b in ipairs(yabaiBindings) do
  hs.hotkey.bind(b.mods, b.key, function()
    yabai_panel.run(b.action)
  end)
end

