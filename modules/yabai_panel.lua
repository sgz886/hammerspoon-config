-- modules/yabai_panel.lua
-- Yabai 控制面板：方向键排布的 4 个方块 + 下面一个长条按钮
--
--        [ ↑ ]
--   [ ← ][ ↓ ][ → ]
--   [   平衡布局   ]
--
-- 打开：hs -q -c 'yabaiPanel.show()'（或者在下面绑个热键）
-- 键盘：W A S D（上左下右）/ Enter 直接触发对应按钮，Esc 或标题栏红色按钮关闭
-- ⭐ 按钮要换成别的 yabai 命令，只改 BUTTONS 里的 args 即可

local popup = require("utils.popup")
local yabai = require("utils.yabai")

local M = {}

-- args 就是 `yabai -m` 后面的参数
local BUTTONS = {
  {label = "↑", hint = "上交换", row = 1, col = 2, key = "w",    args = {"window", "--swap", "north"}},
  {label = "←", hint = "左交换", row = 2, col = 1, key = "a",  args = {"window", "--swap", "west"}},
  {label = "↓", hint = "下交换", row = 2, col = 2, key = "s",  args = {"window", "--swap", "south"}},
  {label = "→", hint = "右交换", row = 2, col = 3, key = "d", args = {"window", "--swap", "east"}},
  {label = "⚖ 平衡布局", row = 3, col = 1, colSpan = 3, key = "Enter", args = {"space", "--balance"}},
}

local function runYabai(btn)
  -- 弹窗收起时焦点还没回到原来的 App，yabai 的「当前窗口」会不对，稍等一下再发
  hs.timer.doAfter(0.05, function()
    local ok, err = yabai.command(table.unpack(btn.args))
    if not ok then
      print("[yabai_panel] ❌ " .. tostring(err))
      hs.alert.show("yabai 失败: " .. tostring(err))
    end
  end)
end

function M.show()
  local prevApp = hs.application.frontmostApplication()
  local options = {}
  for i, b in ipairs(BUTTONS) do
    options[i] = {
      label = b.label, hint = b.hint, row = b.row, col = b.col, colSpan = b.colSpan, key = b.key,
      onSelect = function()
        -- popup 选中选项时不还焦点（交给选项自己），这里要先还给原 App，yabai 才能对它的窗口操作
        if prevApp then prevApp:activate() end
        runYabai(b)
      end,
    }
  end
  popup.show({
    title = "",          -- 不要正文大标题，更紧凑
    windowTitle = "Yabai Panel",   -- 只显示在标题栏
    layout = "grid",
    columns = 3,
    cellSize = 64,       -- 窗口宽度按内容自动算
    hideClose = true,    -- 不要底部的大「关闭」按钮
    atMouse = true,      -- 弹在鼠标位置
    options = options,
  })
end

-- 热键示例（按需打开）
-- hs.hotkey.bind({"cmd", "alt"}, "y", M.show)

return M
