-- modules/yabai_panel.lua
-- Yabai 控制面板：方向键排布的 4 个方块 + 下面左右两个长条按钮
--
--        [ ↑ ]
--   [ ← ][ ↓ ][ → ]
--   [ 浮动 ][ 分割 ]
--
-- 打开：hs -q -c 'yabaiPanel.show()'；不开面板直接执行：M.run("up") 等，热键见 assign_shortcut_to_function.lua
-- 键盘：W A S D（上左下右）/ Z（toggle float）/ X（toggle split）直接触发对应按钮，Esc 或标题栏红色按钮关闭
-- ⭐ 按钮要换成别的 yabai 命令，只改 BUTTONS 里的 args 即可

local popup = require("utils.popup")
local yabai = require("utils.yabai")

local M = {}

-- id 给热键用（M.run(id)），args 就是 `yabai -m` 后面的参数
-- ⭐ 网格切成 6 列（每列 28px）：方向键各占 2 列（2×28 + 8 间距 = 64，跟原来一样大），
--    底下两个长条各占 3 列，正好左右平分
local BUTTONS = {
  {id = "up",    label = "↑", hint = "上交换", row = 1, col = 3, colSpan = 2, wide = false, key = "w", args = {"window", "--swap", "north"}},
  {id = "left",  label = "←", hint = "左交换", row = 2, col = 1, colSpan = 2, wide = false, key = "a", args = {"window", "--swap", "west"}},
  {id = "down",  label = "↓", hint = "下交换", row = 2, col = 3, colSpan = 2, wide = false, key = "s", args = {"window", "--swap", "south"}},
  {id = "right", label = "→", hint = "右交换", row = 2, col = 5, colSpan = 2, wide = false, key = "d", args = {"window", "--swap", "east"}},
  {id = "float", label = "◳ 浮动", row = 3, col = 1, colSpan = 3, key = "z", args = {"window", "--toggle", "float"}},
  {id = "split", icon = "⇋", iconRotate = -45, label = "分割", row = 3, col = 4, colSpan = 3, key = "x", args = {"window", "--toggle", "split"}},
}

local BY_ID = {}
for _, b in ipairs(BUTTONS) do BY_ID[b.id] = b end

local function exec(btn)
  local ok, err = yabai.command(table.unpack(btn.args))
  if not ok then
    print("[yabai_panel] ❌ " .. tostring(err))
    hs.alert.show("yabai 失败: " .. tostring(err))
  end
end

-- 面板里点的：弹窗收起时焦点还没回到原来的 App，yabai 的「当前窗口」会不对，稍等一下再发
local runTimer = nil   -- 存起来防 GC
local function runYabai(btn)
  runTimer = hs.timer.doAfter(0.05, function()
    runTimer = nil
    exec(btn)
  end)
end

--- 不开面板，直接执行某个按钮的动作（给热键用）
-- @param id string  "up" / "down" / "left" / "right" / "float" / "split"
function M.run(id)
  local btn = BY_ID[id]
  if not btn then
    print("[yabai_panel] ❌ 没有这个动作: " .. tostring(id))
    return
  end
  exec(btn)
end

function M.show()
  local prevApp = hs.application.frontmostApplication()
  local options = {}
  for i, b in ipairs(BUTTONS) do
    options[i] = {
      label = b.label, hint = b.hint, row = b.row, col = b.col, colSpan = b.colSpan, wide = b.wide, key = b.key,
      icon = b.icon, iconRotate = b.iconRotate,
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
    columns = 6,
    cellSize = 28,       -- 每列宽度；窗口宽度按内容自动算
    cellHeight = 64,     -- 方向键方块的高度
    hideClose = true,    -- 不要底部的大「关闭」按钮
    atMouse = true,      -- 弹在鼠标位置
    options = options,
  })
end

-- 热键在 modules/assign_shortcut_to_function.lua 里绑（M.run(id)）

return M
