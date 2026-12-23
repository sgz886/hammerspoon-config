-- utils/browser.lua
-- 浏览器相关的薄封装

local M = {}

M.CHROME_APP = "Google Chrome"

-- 正在跑的 open 进程，存起来防 GC（见 design.md「GC 陷阱」）
local tasks, taskSeq = {}, 0

-- 兜底：`open -na "Google Chrome" --args --new-window <url>`
-- ⚠️ 慢：-n 每次都新起一个完整的 Chrome 进程，它再把 URL 转交给已在跑的 Chrome 后退出。
--    空闲后 Chrome 框架被换出内存 + Falcon 等端点安全软件扫描新进程，冷的时候要 5 秒以上
local function openViaOpenCommand(url)
  taskSeq = taskSeq + 1
  local key = taskSeq
  local task = hs.task.new("/usr/bin/open", function(exitCode, _, stdErr)
    tasks[key] = nil
    if exitCode ~= 0 then
      print(string.format("[browser] ❌ open 失败 (%d): %s", exitCode, stdErr or ""))
      hs.alert.show("❌ 打开 Chrome 失败")
    end
  end, {"-na", M.CHROME_APP, "--args", "--new-window", url})
  tasks[key] = task
  task:start()
end

-- 让已在跑的 Chrome 自己新建窗口（Apple Event，不起新进程），返回 false = 需要回退 open -na
-- ⭐ 首次会弹「Hammerspoon 想要控制 Google Chrome」，要允许（系统设置 → 隐私与安全性 → 自动化）
-- ⚠️ hs.osascript 是同步的，timeout 防 Chrome 卡死时把 Hammerspoon 主线程一起卡住
local function openViaAppleScript(url)
  local escaped = url:gsub("\\", "\\\\"):gsub('"', '\\"')
  local ok, _, err = hs.osascript.applescript(string.format([[
    with timeout of 3 seconds
      tell application "%s"
        set w to make new window
        set URL of active tab of w to "%s"
        activate
      end tell
    end timeout
  ]], M.CHROME_APP, escaped))
  if ok then return true end
  -- ⚠️ 超时（-1712）只是不等了，Chrome 多半还会照做；这时再 open -na 会多开一个窗口，
  --    而且 Chrome 真卡死的话 open -na 转交过去也一样卡，所以超时不回退
  if err and err.OSAScriptErrorNumberKey == -1712 then
    print("[browser] ⚠️ AppleScript 超时，不回退 open -na（避免重复开窗口）")
    return true
  end
  print(string.format("[browser] ⚠️ AppleScript 打开失败，改用 open -na: %s", hs.inspect(err)))
  return false
end

-- ============================================
-- openInNewChromeWindow: 新开一个 Chrome 窗口打开 url
-- ⭐ Chrome 在跑就走 AppleScript（快），没在跑或失败再走 open -na（会顺带启动 Chrome）
-- @param url string  完整 URL（调用方负责 encode）
-- ============================================
function M.openInNewChromeWindow(url)
  print(string.format("[browser] 新窗口打开: %s", url))
  if hs.application.get(M.CHROME_APP) and openViaAppleScript(url) then return end
  openViaOpenCommand(url)
end

-- AppleScript 字符串字面量转义
local function asString(s)
  return '"' .. s:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

-- 当前焦点 space 上的一个 Chrome 窗口（不要求在最前面），没有返回 nil
-- ⭐ orderedWindows 只含当前各屏 space 上、未最小化的窗口（前→后），再用 focusedSpace 的
--    窗口 id 集合过滤掉其他屏的 space；有多个就取最靠前的那个
local function chromeWindowOnFocusedSpace()
  local app = hs.application.get(M.CHROME_APP)
  if not app then return nil end
  local onSpace = {}
  for _, id in ipairs(hs.spaces.windowsForSpace(hs.spaces.focusedSpace()) or {}) do
    onSpace[id] = true
  end
  for _, win in ipairs(hs.window.orderedWindows()) do
    local winApp = win:application()
    if winApp and winApp:pid() == app:pid() and win:isStandard() and onSpace[win:id()] then
      return win
    end
  end
end

-- 在 Chrome「最前面的窗口」里新开 tab，返回 false = 失败（调用方回退新窗口）
-- ⭐ 调用前要先把目标窗口切到最前（见 openInChromeOnSpace），这样 window 1 就是它，不用再按标题 / 位置去认
local function openInFrontWindowTab(url)
  local ok, _, err = hs.osascript.applescript(string.format([[
    with timeout of 3 seconds
      tell application %s
        tell window 1 to make new tab with properties {URL:%s}
      end tell
    end timeout
  ]], asString(M.CHROME_APP), asString(url)))
  if ok then return true end
  -- 超时同 openViaAppleScript：Chrome 多半还会照做，不回退（避免多开）
  if err and err.OSAScriptErrorNumberKey == -1712 then
    print("[browser] ⚠️ AppleScript 超时，不回退新窗口（避免重复打开）")
    return true
  end
  print(string.format("[browser] ⚠️ 在现有窗口开 tab 失败，改用新窗口: %s", hs.inspect(err)))
  return false
end

local FOCUS_TIMEOUT = 1.0   -- 等目标窗口真正变成焦点窗口的最长时间（秒）；实测从别的 app 切过来要 ~200ms

-- 等焦点的两个 timer，存起来防 GC（见 design.md「GC 陷阱」）
local focusTimers = {}

local function stopFocusTimers()
  for k, t in pairs(focusTimers) do
    t:stop()
    focusTimers[k] = nil
  end
end

-- ============================================
-- openInChromeOnSpace: 当前 space 有 Chrome 窗口就在它里面新开 tab，没有就新开窗口
-- ⭐ 流程：选当前 space 最靠前的 Chrome 窗口 → focus 到最前 → 等它真成了焦点窗口 → 在 window 1 开 tab
-- ⭐ 异步：focus 之后 Chrome 要过一会儿才把它排到 window 1，所以用 waitUntil 等，不固定延时
-- ⚠️ 超时还没成焦点就回退新窗口 —— 宁可多开一个窗口，也不往别的 space 的窗口里塞 tab
-- ⭐ 外部入口：wgestures.openInChromeOnSpace(url)（init.lua）
-- @param url string?  完整 URL（调用方负责 encode）；不传 = 开一个空白新 tab
-- ============================================
function M.openInChromeOnSpace(url)
  url = url or "chrome://newtab/"
  local win = chromeWindowOnFocusedSpace()
  if not win then
    M.openInNewChromeWindow(url)
    return
  end

  print(string.format("[browser] 复用当前 space 的 Chrome 窗口，新 tab 打开: %s", url))
  stopFocusTimers()   -- 上一次还在等的话直接作废，以这次为准
  local targetId = win:id()
  win:focus()

  -- ⚠️ waitUntil 的谓词抛错 = 整个等待静默死掉，所以谓词 pcall + 另配兜底 timer
  focusTimers.waitUntil = hs.timer.waitUntil(function()
    local ok, focused = pcall(function()
      local fw = hs.window.focusedWindow()
      return fw ~= nil and fw:id() == targetId
    end)
    return ok and focused
  end, function()
    stopFocusTimers()
    if not openInFrontWindowTab(url) then M.openInNewChromeWindow(url) end
  end, 0.02)

  focusTimers.guard = hs.timer.doAfter(FOCUS_TIMEOUT, function()
    stopFocusTimers()
    print("[browser] ⚠️ 等不到目标 Chrome 窗口成为焦点，改用新窗口")
    M.openInNewChromeWindow(url)
  end)
end

-- ============================================
-- encode: URL query 编码（空格 → %20 等）
-- ============================================
function M.encode(s)
  return hs.http.encodeForQuery(s)
end

return M
