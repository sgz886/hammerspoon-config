-- ============================================================
-- 用 yabai 在 space 之间安排窗口。公开函数：
--   · focus_app(appName, onReady?, timeout?)  ⭐ 聚焦 App 的唯一入口（含连按保护 + 就绪等待）
--   · move_focused_window_with_direction(direction)          把当前聚焦窗口移到同屏左边 / 右边的 space，焦点留在原地
--   · switch_current_space(direction, method?, onDone?) 把焦点切到【鼠标所在那块屏】左边 / 右边那一格 space（自带边缘判断 + 复查补发）
--   · swap_space_and_app(direction)           把当前 space 跟同屏左边 / 右边那一格【整批互换窗口】，焦点跟着自己的窗口走
--   · move_focused_window_to_display(direction) 把当前聚焦窗口移到另一块屏幕（仿 Rectangle 的 Next / Previous Display）
--   · app_is_ready(appName)                   App 是否已在前台且有窗口，供调用方自己判断
-- 其余（focusAppToCurrentSpace 等）都是文件内私有，故意不暴露 —— 绕过 focus_app
-- 就没有连按保护和就绪等待了。
--
-- 共同前提：
--   ⭐ 移动交给 yabai，不模拟鼠标 / 键盘，所以快，也不会被 Mission Control 动画卡住
--      （yabai v7 起不需要 scripting addition，SIP 开着也能用）
--   ⚠️ 窗口永远不跨显示器 —— 只在它自己所在那块屏幕的 space 里挪
--      （唯一例外：move_focused_window_to_display，它本来就是用来跨屏的）
--   · 移动本身全同步；只有 focus_app 的就绪等待会起 timer（轮询 + 沉降各一个），
--     以及 move_focused_window_to_display 等 macOS 归 space 的那一个
--
-- 测试:
--   hs -c 'require("utils.window_control").focus_app("Obsidian")'
--   hs -c 'require("utils.window_control").move_focused_window_with_direction("right")'
-- ============================================================

-- import
local yabai = require("utils.yabai")
local common = require("utils.common")

-- ──────────── local variable ────────────
-- ⭐ 沉降期（秒）：窗口出现 ≠ 里面的组件加载完了。Electron 之类的 App 窗口先画出来，
--    输入框 / 快捷键响应还要再等一会儿，这时候发按键会打空。所以检测到就绪后再缓一下。
local READY_SETTLE = 0.75

-- 方向 → 在 space 列表里前进的步长
local DIRECTIONS = { left = -1, right = 1 }

-- 内置屏幕的 hs.screen:name() 特征。Hammerspoon 没有「是不是内置屏」的标志位
-- （hs.screen:getInfo() 返回 nil），只能认名字；系统语言不同名字也不同，中英文都收着。
local BUILTIN_SCREEN_PATTERNS = { "Built%-in", "内置" }

-- 等 App 到前台的上限（秒）和轮询间隔。冷启动 Electron 应用可能要好几秒
local READY_TIMEOUT = 5
local READY_POLL    = 0.05

-- ⭐ 切 space 的详细诊断日志。默认【开着】，因为「切不过去」是偶发的，光靠常规日志
--    分不出是哪一层断的（事件没发出去 / 发了但没带 ctrl / 系统没响应 / CGS 读数不更新）。
-- ⚠️ 确认不再复现之后改回 false —— 每次切 space 会多打 4~6 行。
-- ⚠️ 这些日志只许用 hs.spaces（~0~3ms）和纯 Lua 值，【不要】为了打日志加 yabai.query
--    （一次 40ms，放进轮询回调会把主线程压满，见 design.md 性能那段）。
local VERBOSE = false

-- ──────────── 通用内部工具 ────────────
-- 通用工具函数集合

-- VERBOSE 开着才打的诊断日志
local function vlog(fmt, ...)
    if not VERBOSE then return end
    print("[window_control][debug] " .. string.format(fmt, ...))
end

-- 失败的统一出口：控制台留日志，屏幕上给一眼能看懂的提示
local function fail(reason)
    print(string.format("[window_control] ❌ %s", reason))
    hs.alert.show("⚠️ " .. reason)
    return false, reason
end

local function invalidAppName(appName)
    return type(appName) ~= "string" or appName == ""
end

-- ============================================
-- getRunningApp: 按 App 名找运行中的应用（忽略大小写的精确匹配）—— 全仓库唯一一份
-- ⚠️ 别用 hs.application.get() / find()：App 名匹配不上时它们会退回按「窗口标题」找，
--    返回的第 1 个值可能是 hs.window 而不是 hs.application，接着调 :mainWindow() 直接报错。
--    实际踩法：Obsidian 没开，但编辑器开着 obsidian_chatbox_management.lua 这种标题的窗口。
-- @param appName string
-- @return hs.application?  找不到返回 nil
-- ============================================
local function getRunningApp(appName)
  local wanted = appName:lower()
  for _, app in ipairs(hs.application.runningApplications()) do
    local name = app:name()
    if name and name:lower() == wanted then return app end
  end
  return nil
end

-- 按 window id 取窗口信息（拿它的 display 和 space）
-- @return table?   窗口信息
-- @return string?  错误信息
local function getWindowInfo(windowId)
    local info, err = yabai.query("--windows", "--window", windowId)
    if not info or not info.id then
        return nil, string.format("yabai 查不到窗口 %s 的信息%s",
            tostring(windowId), err and ("：" .. err) or "")
    end
    return info
end

-- ──────────── yabai 拿不到窗口时：只提示，不自动重启 yabai ────────────
-- ⚠️ 实测：开机时比 yabai 先启动的 App（登录项），yabai 拿不到它窗口的 AX 引用，
--    query 里 can-move / has-ax-reference 都是 false，这时 `yabai -m window <id> --space N`
--    必报 "could not locate the window to act on!"。hs.window 那边一切正常，所以只有 yabai 这一步会挂。
--    修法：手动重启 yabai（重新抓一遍窗口，实测能修好）；还不行就只能重启那个 App。
-- ⭐ 以前这里会自动重启 yabai 再重试一次，用户要求去掉，现在只弹 alert 让用户自己处理。

-- 这次 yabai 挪窗口失败，是不是「yabai 拿不到窗口」这一类（重启 yabai 有可能修好的那种）
-- @param windowId number
-- @param err string?  yabai 命令的报错
-- @return boolean
local function isUnmovableFailure(windowId, err)
    if err and err:find("could not locate the window", 1, true) then return true end
    local info = getWindowInfo(windowId)
    return info ~= nil and (info["can-move"] == false or info["has-ax-reference"] == false)
end

-- yabai 拿不到窗口时的提示
local function unmovableHint(appName)
    return string.format("yabai 控制不了 '%s' 的窗口，请手动重启 yabai（yabai --restart-service），还不行就重启一下 %s",
        appName, appName)
end

-- yabai 正在重启时，挡掉这次操作（重启期间所有 yabai 查询都会失败）
-- @return boolean  true = 被挡掉了
local function blockedByYabaiRestart()
    if not yabai.isRestarting() then return false end
    print("[window_control] yabai 正在重启，忽略这次调用")
    hs.alert.show("⏳ yabai 正在重启，稍后再试")
    return true
end

-- yabai 的 display index → 对应的 hs.screen 对象
-- ⭐ 靠 uuid 对上：yabai 的 display uuid 和 hs.screen:getUUID() 是同一个值，
--    所以不用硬编码屏幕号，插拔显示器都不影响。
-- @return table?   hs.screen 对象
-- @return string?  对不上的原因
local function screenForDisplay(displayIndex)
    local display, err = yabai.query("--displays", "--display", displayIndex)
    if not display or not display.uuid then
        return nil, string.format("查不到屏幕 %s 的信息%s",
            tostring(displayIndex), err and ("：" .. err) or "")
    end

    for _, screen in ipairs(hs.screen.allScreens()) do
        if screen:getUUID() == display.uuid then return screen end
    end
    return nil, string.format("hs.screen 里找不到 uuid %s", display.uuid)
end

-- yabai 的 display index 是不是内置屏？
-- @return boolean?  是 / 不是；判断不了返回 nil
-- @return string?   判断不了的原因
local function isBuiltinDisplay(displayIndex)
    local screen, err = screenForDisplay(displayIndex)
    if not screen then return nil, err end

    local name = screen:name() or ""
    for _, pattern in ipairs(BUILTIN_SCREEN_PATTERNS) do
        if name:find(pattern) then return true end
    end
    return false
end


-- 取指定屏幕上的 space 列表，按 Mission Control 顺序排好
-- @param displayIndex number  屏幕序号（来自 window.display）
-- @return table?   space 数组
-- @return string?  错误信息
local function getSpacesOnDisplay(displayIndex)
    local spaces, err = yabai.query("--spaces", "--display", displayIndex)
    if not spaces then return nil, err end
    table.sort(spaces, function(a, b) return a.index < b.index end)
    return spaces
end

-- 挑出这块屏幕当前正在显示的那一格
local function findVisible(spaces)
    for _, space in ipairs(spaces) do
        if space["is-visible"] then return space end
    end
    return nil
end

-- 在 space 列表里找出 index 等于 spaceIndex 的那一格的位置
local function positionOf(spaces, spaceIndex)
    for pos, space in ipairs(spaces) do
        if space.index == spaceIndex then return pos end
    end
    return nil
end

-- 各 App 正在跑的就绪等待 timer
-- ⚠️ 必须存成 module 级变量，不然会被 GC，等待静默失效（见 unlock_watcher.lua 的同类注释）
local readyWaits = {}

-- 把窗口挪到「它所在屏幕正在显示的 space」，然后聚焦
-- ⭐ 顺序很关键：先挪窗口、后聚焦。反过来的话 macOS 会先切到窗口原来那个 space（带动画），
--    老实现正是被这一点逼着「focus 之前先把目标 space 记下来」的。
-- ⭐ yabai 拿不到这个窗口时：只弹 alert 让用户手动重启 yabai / App，不自动重启、不重试
-- @return true | false, string
local function pullWindowIntoView(win, appName)
    local id = win:id()
    if not id then return fail(string.format("'%s' 的窗口拿不到 id", appName)) end

    local info, infoErr = getWindowInfo(id)
    if not info then return fail(infoErr) end

    local spaces, spacesErr = getSpacesOnDisplay(info.display)
    if not spaces then return fail(spacesErr) end

    local visible = findVisible(spaces)
    if not visible then
        return fail(string.format("屏幕 %d 上找不到正在显示的 space", info.display))
    end

    if visible.index ~= info.space then
        if visible["is-native-fullscreen"] then
            return fail(string.format("屏幕 %d 正在显示的 space %d 是原生全屏，放不进窗口",
                info.display, visible.index))
        end
        local ok, cmdErr = yabai.command("window", id, "--space", visible.index)
        if not ok then
            if isUnmovableFailure(id, cmdErr) then return fail(unmovableHint(appName)) end
            return fail(cmdErr)
        end
        print(string.format("[window_control] '%s' space %d → %d（屏幕 %d）",
            appName, info.space, visible.index, info.display))
    end

    -- 窗口已经落在可见 space 上，这时聚焦不会触发切 space 动画
    local app = win:application()
    if app and app:isHidden() then app:unhide() end
    win:focus()

    print(string.format("[window_control] ✅ 已聚焦 '%s'（space %d，屏幕 %d）",
        appName, visible.index, info.display))
    return true
end

-- 把指定 App 的窗口拉到「它所在屏幕正在显示的 space」并聚焦
-- App 被隐藏了也能唤出来。没运行、或者窗口被 ⌘W 关掉时，交给 launchOrFocus 就行 ——
-- ⭐ 新窗口一定会落在某块屏幕当前显示的 space 上，本来就不需要我们再挪一次。
-- ⚠️ 私有：连按保护和就绪等待都在 focus_app 里，绕过它直接调这条路会丢掉那两层保护，
--    所以只给 focus_app 用，不对外暴露。
-- @param appName string  应用名，如 "Obsidian"
-- @return boolean  是否成功
-- @return string?  失败原因
local function focusAppToCurrentSpace(appName)
    if invalidAppName(appName) then
        return fail(string.format("appName 必须是非空字符串，收到 '%s'", tostring(appName)))
    end

    local app = getRunningApp(appName)
    local win = app and app:mainWindow()
    if win then return pullWindowIntoView(win, appName) end

    print(string.format("[window_control] '%s' 没有窗口，交给 launchOrFocus", appName))
    if not hs.application.launchOrFocus(appName) then
        return fail(string.format("启动不了 '%s'（App 名字对吗？）", appName))
    end

    hs.alert.show(string.format("⏳ 正在启动 %s…", appName))
    return true
end

-- 等 App 就绪，就绪后执行 onReady（onReady 可以是 nil —— 那这就只是一次「等它起来」的守卫）
-- 两个阶段：
--   ① 轮询等「到前台 + 有窗口」，最多 timeout 秒
--   ② 沉降 settle 秒等组件加载，然后复查一次，才算真就绪。settle 为 0 就跳过这一步
-- readyWaits[appName] 有值 = 这个 App 还在①或②里，focus_app 靠它拦掉连按 ——
-- 所以沉降期结束前锁一直握着，别提前清掉。
-- ⚠️ 超时 / 沉降期里又跑到后台，都【不会】回调 —— keystroke 打到别的 App 身上比什么都不做更糟
-- @param settle number?  沉降秒数，0 或省略表示不沉降
local function whenAppReady(appName, onReady, timeout, settle)
    timeout = timeout or READY_TIMEOUT
    settle  = settle or 0
    local deadline = hs.timer.secondsSinceEpoch() + timeout

    -- 放锁 + 报错的统一出口
    local function abort(reason)
        readyWaits[appName] = nil
        fail(reason .. (onReady and "，后续动作已取消" or ""))
    end

    -- 真就绪：放锁 + 回调
    local function finish()
        readyWaits[appName] = nil
        print(string.format("[window_control] ✅ '%s' 已就绪", appName))
        if onReady then onReady() end
    end

    local waitTimer
    waitTimer = hs.timer.waitUntil(
        function()
            return app_is_ready(appName) or hs.timer.secondsSinceEpoch() > deadline
        end,
        function()
            if waitTimer then waitTimer:stop() end
            if not app_is_ready(appName) then
                abort(string.format("等了 %.0f 秒 '%s' 还是没到前台", timeout, appName))
                return
            end

            -- 窗口本来就在（只是切了个前台）→ 组件早加载好了，不用等
            if settle <= 0 then return finish() end

            -- ② 窗口是刚新建的，里面的组件未必加载完，再缓一下
            print(string.format("[window_control] '%s' 窗口是新建的，再等 %.1fs 让组件加载完",
                appName, settle))
            readyWaits[appName] = hs.timer.doAfter(settle, function()
                if not app_is_ready(appName) then
                    abort(string.format("'%s' 在这 %.1fs 里又离开了前台", appName, settle))
                    return
                end
                finish()
            end)
        end,
        READY_POLL)
    readyWaits[appName] = waitTimer
end

-- 取当前聚焦窗口（纯 Hammerspoon，不起 yabai 子进程）
-- ⭐ display / space 仍然是 yabai 口径的序号，因为调用方（getSpacesOnDisplay /
--    yabai.command）还得拿它们去跟 yabai 对话。换算依据：
--    hs.spaces.data_managedDisplaySpaces() 和 yabai 读的是同一份 CGS 数据
--    （SLSCopyManagedDisplaySpaces），连顺序都一样 —— 于是
--      · yabai display index = 该屏幕在这个数组里的位置
--      · yabai space index   = 该 space 在「所有屏幕拉平后」的位置（全屏 space 也算一格）
-- ⭐ 不按 UUID 找屏幕，而是先定位 space、再取「装着它的那个 display」的下标 ——
--    某些机型上 data 里主屏的 "Display Identifier" 是字符串 "Main" 而不是 UUID，
--    按 UUID 匹配会扑空。
-- @return table?   窗口信息（含 id / app / display / space）
-- @return string?  错误信息
local function getFocusedWindow()
    local win = hs.window.focusedWindow()
    local id = win and win:id()
    -- ⚠️ 点一下桌面（或当前 space 空着）时，focusedWindow() 不返回 nil，而是返回 Finder 的
    --    桌面元素（role = AXScrollArea，:id() == 0）。Lua 里 0 是真值，光判 `not id` 拦不住，
    --    会一路把 `yabai window 0 --space N` 发出去，报 "could not locate the window to act on"。
    --    真窗口的 CGWindowID 一定 > 0，所以这里按数值卡。
    if type(id) ~= "number" or id <= 0 then
        return nil, "当前没有聚焦任何窗口（点到桌面了？还是这个 space 是空的？）"
    end

    local screen = win:screen()
    if not screen then
        return nil, string.format("拿不到窗口 %d 所在的屏幕", id)
    end

    -- 聚焦窗口一定在「它所在屏幕正在显示的那格 space」上
    local spaceId = hs.spaces.activeSpaceOnScreen(screen)
    if not spaceId then
        return nil, string.format("拿不到屏幕 '%s' 正在显示的 space", screen:name() or "?")
    end

    local displays = hs.spaces.data_managedDisplaySpaces()
    if type(displays) ~= "table" then
        return nil, "hs.spaces 取不到 CGS 的 display/space 数据"
    end

    local displayIndex, spaceIndex, counter = nil, nil, 0
    for i, display in ipairs(displays) do
        for _, space in ipairs(display.Spaces or {}) do
            counter = counter + 1
            if space.ManagedSpaceID == spaceId or space.id64 == spaceId then
                displayIndex, spaceIndex = i, counter
                break
            end
        end
        if spaceIndex then break end
    end
    if not spaceIndex then
        return nil, string.format("space %s 不在 hs.spaces 的数据里", tostring(spaceId))
    end

    local app = win:application()
    return {
        id      = id,
        app     = app and app:name(),
        title   = win:title(),
        display = displayIndex,
        space   = spaceIndex,
    }
end

-- 原生全屏 space 不接受外来窗口（yabai 会直接报错），挪窗口时得先排掉
local function filterMovable(spaces)
    local result = {}
    for _, space in ipairs(spaces) do
        if not space["is-native-fullscreen"] then
            table.insert(result, space)
        end
    end
    return result
end

-- 取某一格 space 上「搬得动」的窗口
-- 一律【无视】以下几类，它们留在原地都没有实际影响：
--   · is-sticky —— 本来就在每一格 space 上（实测本机 Typeless 的状态窗就是），搬它反而会把它钉死到一格
--   · is-minimized / is-hidden —— 看不见的窗口，用户也不会在意它归哪一格
--   · is-native-fullscreen —— 自己独占一格 space
-- 上面这几类静默跳过，不打日志（数量多、又是常态，刷屏没意义）。
-- ⚠️ can-move / has-ax-reference 为假的窗口 yabai 是真的动不了：实测
--    `yabai -m window 20062 --space 11` → "could not locate the window to act on!"。
--    这类窗口只打一行日志、不弹 alert —— 实测都是各 App 的无标题隐形辅助窗口
--    （Hammerspoon / 活动监视器都有），提示用户没有意义。
-- @param spaceIndex number
-- @return table?   搬得动的窗口数组
-- @return string?  错误信息
local function movableWindowsOnSpace(spaceIndex)
    local windows, err = yabai.query("--windows", "--space", spaceIndex)
    if not windows then return nil, err end

    local result = {}
    for _, win in ipairs(windows) do
        if win["is-sticky"] or win["is-minimized"] or win["is-hidden"]
            or win["is-native-fullscreen"] then
            -- 静默无视
        elseif win["can-move"] == false or win["has-ax-reference"] == false then
            print(string.format("[window_control] space %d 上的 '%s'(%s) yabai 搬不动，无视",
                spaceIndex, win.app or "?", tostring(win.id)))
        else
            table.insert(result, win)
        end
    end
    return result
end

-- 把一批窗口搬到指定 space，返回搬失败的个数
-- ⭐ 单个窗口失败不中断：交换到一半 return 会留下「一半在这格一半在那格」的烂状态，
--    不如把能搬的都搬完，最后统一报数。
-- @return number  失败个数
local function moveWindowsToSpace(windows, spaceIndex)
    local failed = 0
    for _, win in ipairs(windows) do
        local ok, err = yabai.command("window", win.id, "--space", spaceIndex)
        if not ok then
            failed = failed + 1
            print(string.format("[window_control] ⚠️ '%s'(%s) 搬到 space %d 失败：%s",
                win.app or "?", tostring(win.id), spaceIndex, err or "?"))
        end
    end
    return failed
end

-- 找同一块屏幕上紧邻的那一格 space —— 边缘判断的唯一一份实现
-- ⭐ yabai 的 space index 是【跨屏拉平】的（比如 display 1 = 1..6、display 2 = 7..9），
--    所以「space 6 的右边」必须是 nil 而不是 space 7。只在本屏的 space 列表里找就天然满足，
--    不用去比 display 号。（顺带：yabai 的 space --focus next 是会跨屏的，实测 7 → 8，
--    所以那条路必须靠这个函数先把边缘挡住。）
-- @param displayIndex number  屏幕序号
-- @param spaceIndex number    起点 space 的 index
-- @param step number          -1 / +1，来自 DIRECTIONS
-- @return table?   邻居 space；【到边缘返回 nil 且不带错误】，调用方据此决定「什么都不做」
-- @return string?  错误信息（只有查询失败 / 起点不在列表里才有）
local function adjacentSpaceOnDisplay(displayIndex, spaceIndex, step)
    local spaces, err = getSpacesOnDisplay(displayIndex)
    if not spaces then return nil, err end

    local pos = positionOf(spaces, spaceIndex)
    if not pos then
        return nil, string.format("space %s 不在屏幕 %s 的 space 列表里",
            tostring(spaceIndex), tostring(displayIndex))
    end
    return spaces[pos + step]
end

-- 「要操作的那一格 space」= 鼠标所在那块屏幕正在显示的那一格
-- ⭐ 按【鼠标】而不是【键盘焦点】定位：双显示器下人把鼠标移到另一块屏，想操作的就是那一块，
--    但键盘焦点还留在原来那块屏上。yabai 的 `--space`（不带参数）给的是【焦点】那一格，
--    用它会操作错屏幕；`--space mouse` 给的才是鼠标那块屏正在显示的那一格（实测过，
--    连 hs.mouse 程序化移动的鼠标也跟得上）。
-- ⚠️ 鼠标那块屏查不出来时退回焦点那一格，别直接失败。
-- @return table?   space（含 index / id / display / is-native-fullscreen）
-- @return table?   它所在的 hs.screen 对象（复查「切过去了没有」要用）
-- @return string?  错误信息
local function spaceUnderMouse()
    local space, err = yabai.query("--spaces", "--space", "mouse")
    if not space or not space.index then
        print(string.format("[window_control] 查不到鼠标所在屏幕的 space%s，退回焦点那一格",
            err and ("：" .. err) or ""))
        local fallback, fbErr = yabai.query("--spaces", "--space")
        if not fallback or not fallback.index then
            return nil, nil, string.format("查不到当前 space%s", fbErr and ("：" .. fbErr) or "")
        end
        space = fallback
    end

    -- 找出这一格所在的 hs.screen
    -- ⭐ 直接问 hs.spaces「哪块屏现在显示的就是它」—— 纯 CGS 调用，不起子进程（yabai 的每次
    --    query 都是一个同步 hs.execute，会卡住 Hammerspoon 主线程，能省就省）。
    --    space 一定是它那块屏正在显示的那一格（不管是鼠标那块还是退回的焦点那块），所以必然命中。
    -- ⚠️ 不用 hs.mouse.getCurrentScreen()：万一上面退回了焦点那一格，鼠标那块屏就不是它所在的屏了。
    for _, screen in ipairs(hs.screen.allScreens()) do
        if hs.spaces.activeSpaceOnScreen(screen) == space.id then return space, screen end
    end

    -- 兜底：CGS 那边对不上就走 uuid（多一次 yabai 查询）
    local screen, screenErr = screenForDisplay(space.display)
    if not screen then return nil, nil, screenErr end
    return space, screen
end

-- 定位「鼠标那块屏 + 它正显示的那一格 + 那个方向的邻居」——【全程不起子进程】
-- ⭐ 为什么不复用上面的 spaceUnderMouse / adjacentSpaceOnDisplay：那两个走 yabai.query，
--    而 yabai.query 是同步 hs.execute（fork 一个 shell + yabai 进程），实测一次要 37~43ms；
--    hs.spaces 走 CGS，实测 activeSpaceOnScreen 2.7ms、spacesForScreen 0.8ms、focusedSpace ~0ms。
--    ⚠️ Hammerspoon 是单线程的：切 space 是快捷键触发的高频动作，主线程被卡住的那段时间里
--       hs.ipc 会直接拒掉请求（控制台刷 "hs.ipc: Instance of [...] already recursing,
--       refusing request."），hotkey / eventtap / 其他 timer 也一起停摆。所以这条路径上
--       能用 hs.spaces 就别用 yabai。（换窗口那条路绕不开 yabai，那边照旧。）
-- ⭐ hs.spaces.spacesForScreen 给的顺序就是 Mission Control 顺序，也就是 yabai 的 index 顺序
--    （实测 display 1 逐项对上：{3,4,7,6,1104,5,8} ↔ index 1..7），所以「邻居」就是数组里
--    前一个 / 后一个；只在本屏的数组里取，天然不会串到隔壁显示器。
-- ⚠️ 结果里必须带上 screenUUID，之后所有 hs.spaces 复查都只认它、不再传 hs.screen 对象 ——
--    见 stepsToTarget 上面那段注释（传对象会在屏幕断开的瞬间 error）。
-- @param step number  -1 / +1，来自 DIRECTIONS
-- @return table?   { screen, screenUUID, count, pos, currentId, targetId }；targetId 为 nil = 到边缘了
-- @return string?  错误信息
local function neighborSpaceUnderMouse(step)
    local screen = hs.mouse.getCurrentScreen()
    if not screen then return nil, "拿不到鼠标所在的屏幕" end

    -- ⚠️ 拿不到 UUID 就当定位失败，别让 nil 漏进 hs.spaces（那边会 error 而不是返回 nil）
    local screenUUID = screen:getUUID()
    if type(screenUUID) ~= "string" or #screenUUID ~= 36 then
        return nil, string.format("拿不到屏幕 '%s' 的 UUID（刚插拔过？）", screen:name() or "?")
    end

    local ids = hs.spaces.spacesForScreen(screenUUID)
    if type(ids) ~= "table" or #ids == 0 then
        return nil, string.format("拿不到屏幕 '%s' 上的 space 列表", screen:name() or "?")
    end

    local currentId = hs.spaces.activeSpaceOnScreen(screenUUID)
    if not currentId then
        return nil, string.format("拿不到屏幕 '%s' 正在显示的 space", screen:name() or "?")
    end

    local pos
    for i, id in ipairs(ids) do
        if id == currentId then pos = i break end
    end
    if not pos then
        return nil, string.format("space %s 不在屏幕 '%s' 的列表里",
            tostring(currentId), screen:name() or "?")
    end

    return {
        screen     = screen,
        screenUUID = screenUUID,
        -- 名字现在就取好：用它的地方都在几秒后的 timer 回调里，那时屏幕可能已经拔掉了
        screenName = screen:name() or "?",
        count      = #ids,
        pos        = pos,
        currentId  = currentId,
        targetId   = ids[pos + step],   -- 越界 = 到边缘，nil
        -- targetYabaiIndex：调用方已经知道目标的 yabai index 时会填上，省掉 focusByIndex 里
        -- 那次 ~40ms 的 yabai.query（swap_space_and_app 就是这种情况）
    }
end

-- space id → yabai 的 space index
-- ⚠️ 要起一个 yabai 子进程（~40ms），所以只在真的要用 yabai 命令的时候才调 —— 别放进
--    公共路径，更别放进轮询回调里
-- @return number?   index
-- @return string?   错误信息
local function yabaiIndexForSpace(spaceId)
    local spaces, err = yabai.query("--spaces")
    if not spaces then return nil, err end
    for _, space in ipairs(spaces) do
        if space.id == spaceId then return space.index end
    end
    return nil, string.format("yabai 里找不到 space id %s", tostring(spaceId))
end

-- 方向 → yabai 的 space 选择子
local SPACE_SEL = { left = "prev", right = "next" }

-- 发系统按键时，相邻两个事件之间隔多久（秒）
-- ⚠️ 这个间隔不能省：四个事件一口气 post 出去的话，ctrl 的 flagsChanged 还没生效方向键就到了，
--    结果是「space 没切」+「系统嘟一声」（方向键漏到前台 App 身上，它不认就 NSBeep）。
local KEY_EVENT_GAP = 0.02

-- space 交换 / 切换的状态：连按保护标志 + timer 引用
-- ⚠️ 必须是 module 级变量：① timer 存这儿防 GC，不然回调静默不执行（见 unlock_watcher.lua
--    的同类注释、commit aaeccf0）；② busy 拦住按住快捷键连发 —— 切 space 的系统动画没走完时，
--    yabai 读到的「聚焦 space」和窗口归属都还是旧的，这时候再来一次就会拿着过期状态乱搬。
--    实测过：两次交换隔 2 秒，第二次仍然读到旧状态，搬出来的结果是错的。
-- ⚠️ switchStartedAt 是 timers.switch 这把锁的时间戳，连按保护靠它判断「锁是不是已经过期」
--    （见 SWITCH_LOCK_TTL）。nil = 现在没人握锁。
local spaceSwap = { busy = false, timers = {}, switchStartedAt = nil }

-- pressArrow 每条按键链自己的 timer 槽位编号
-- ⚠️ 不能让两条链共用一个槽位：后一条覆盖前一条时，前一条的 doAfter 会被 GC，链子断在半路。
--    断在「ctrl 已按下、还没抬起」那一步的话，系统会一直认为 ctrl 是按住的 —— 之后所有 ⌃←/⌃→
--    都失效，正常打字也乱掉。实测过：连着两次手势就能撞上。
local keyChainSeq = 0

-- 把「切一格 space」这个动作发出去 —— 只管发，不判断边缘、也不复查结果。
-- ⚠️ 私有：边缘判断和「切没切成」的复查都在 M.switch_current_space 里，
--    绕过它直接发就会串到隔壁显示器（"yabai" 模式）或者静默失败。
-- @param direction string  "left" 或 "right"（"shortcut" 模式下正好就是方向键的键名）
-- @param method string    "shortcut" 或 "yabai"（调用方已经校验过）
-- @param nb table         neighborSpaceUnderMouse 的结果（要 currentId / targetId / screen）
-- @param nth number       第几次发（1 = 首发，>=2 = 补发）。见下面「补发换 yabai」那段
--
-- ⭐⭐ 两种方式「作用在哪块屏」的规则完全不同，都是实测出来的，这也是这个函数唯一的复杂点：
--   · yabai `space --focus <index>` —— 认的是【明确的 space index】，跟哪块屏有焦点无关，
--     所以永远打在对的那块屏上。⚠️ 但 Mission Control 活动时直接报
--     "cannot focus space because mission-control is active."（rc=1）。
--     ⚠️ 这里【不能】用 prev / next：它们是相对【键盘焦点那一格】算的，鼠标在另一块屏时会切错屏；
--        而且它们还会跨显示器（实测 display 1 最后一格 --focus next 直接跳到 display 2 第一格）。
--   · ⌃← / ⌃→ 系统快捷键 —— 打在哪块屏取决于当时的状态：
--       · Mission Control 活动时 → 跟【鼠标】所在那块屏走（实测：鼠标在 disp2、焦点在 disp1，
--         disp2 的 space 动了，disp1 没动）
--       · Mission Control 没开时 → 跟【键盘焦点】所在那块屏走（实测同样的摆位，动的是 disp1）
--     ⚠️ 不能用 hs.eventtap.keyStroke 发：它走的是「把修饰键 flag 合并进方向键事件」那条捷径
--        （见 hs.eventtap.event.newKeyEvent 的 Notes），实测这种合并事件在 MC 活动时被直接丢掉
--        （发给 Dock 进程也一样无效）。必须按 Apple 文档的正规写法，把 ctrl 的 flagsChanged
--        单独发出来，事件之间还要留 KEY_EVENT_GAP。
--     ⚠️ 前提：系统设置 → 键盘 → 键盘快捷键 → 调度中心里「移到左边/右边一个空间」要开着，
--        关掉的话按键被静默丢弃。
--
-- ⭐ 于是 "shortcut" 模式下按目标屏是不是焦点屏分两条路：
--     · 是焦点屏 → 直接发按键，MC 开着关着都对
--     · 不是焦点屏 → 先试 yabai（MC 没开时它能成，正好补上「按键会打到焦点屏」这个坑）；
--       它报 mission-control is active 就说明 MC 开着，这时再发按键 —— 按键跟鼠标走，也是对的
--
-- ⭐ 补发（nth >= 2）一律【先试 yabai】，不管焦点在哪块屏：
--    「焦点在不在本屏」这个判据读的是 hs.spaces.focusedSpace()，而它的读数滞后约 1.0s；
--    swap_space_and_app 刚把聚焦窗口从可见 space 搬走，正是这个读数最不准的时刻 ——
--    于是会误判成「焦点就在本屏」、盲发 ⌃←，按键跟着真实焦点打到【另一块屏】上，
--    目标屏的 activeSpaceOnScreen 永远不变，两次 attempt 全部失败（实测日志：
--    2026-09-19 21:37 space 9 ⇄ 8，发了 2 次都没切到）。首发保持原样（常态一次就成、零额外子进程），
--    只在「第一次已经确认没成」这个分支上换成认绝对 index 的确定性路径。
-- @return boolean  命令有没有发出去（≠ space 真的切了，切没切由调用方复查）
local function postSpaceSwitch(direction, method, nb, nth)
    nth = nth or 1

    -- ⚠️ 只有这条分支才需要 yabai 的 index，所以 id → index 的换算放在这里【按需】做，
    --    别提到外面去 —— 那是一个 ~40ms 的子进程，走按键那条路根本用不上。
    --    调用方已经知道 index 时（swap_space_and_app）会填 nb.targetYabaiIndex，直接用，连查都省了。
    local function focusByIndex()
        local index, idxErr = nb.targetYabaiIndex, nil
        if not index then
            index, idxErr = yabaiIndexForSpace(nb.targetId)
        end
        if not index then
            print(string.format("[window_control] 换不出 space %s 的 yabai index：%s",
                tostring(nb.targetId), tostring(idxErr)))
            return false
        end

        local ok, err = yabai.command("space", "--focus", index)
        if not ok then
            -- ⭐ "cannot focus an already focused space" = 目标其实【已经是当前格】了，
            --    只是 hs.spaces 的读数还滞后着（见 SPACE_SWITCH_TIMEOUT 那段注释）。
            --    这是「已经到位」，绝不能当失败 —— 当失败的话调用方会接着 pressArrow()，
            --    那一下就把 space 多切一格（实测日志：2026-09-18 16:10 space 10）。
            if tostring(err):find("already focused") then
                print(string.format("[window_control] space %d 本来就是当前格，不用切", index))
                return true
            end
            print(string.format("[window_control] yabai 切到 space %d 没成：%s",
                index, tostring(err)))
        end
        return ok
    end

    -- 四个按键事件用 timer 串起来发
    -- ⚠️ 千万【别】用 hs.timer.usleep 卡着等：Hammerspoon 是单线程的，卡住的这几十毫秒里
    --    hs.ipc 收到的请求会被直接拒掉（控制台刷
    --    "hs.ipc: Instance of [...] already recursing, refusing request."），
    --    hotkey / eventtap / 其他 timer 也一起停摆。doAfter 串发是等效的，而且不占主线程。
    --
    -- ⚠️⚠️⚠️ 这是「偶尔切不过去」的根因之一，已复现，别改回去。
    --
    --    两参形式的 ev.newKeyEvent(key, isDown) 【不给事件写 flags】（见 hs/eventtap.lua:75-85：
    --    两参时 mods 被移成 nil，C 侧收不到 flags 表），事件拿到的是【当时的环境修饰键状态】。
    --    而系统设置里「移到左边/右边一个空间」（symbolichotkeys 79/81）注册的掩码是
    --    0x840000 = ctrl 0x040000 | fn 0x800000，多一位少一位都匹配不上。
    --    于是手上（或别的合成事件）只要多按着任何一个修饰键，这一串就静默打空。
    --
    --    实测对照（2026-09-19，hs 1.1.1，内置屏 space id 8 → 1567）：
    --      | 环境修饰键 | 旧写法（不 setFlags） | setFlags{ctrl,fn} |
    --      | 无         | ✅ 8 → 1567           | ✅ 8 → 1567       |
    --      | 按住 ⇧     | ❌ 8 → 8（静默没反应）| ✅ 8 → 1567       |
    --    按住 ⇧ 时 newKeyEvent("right", true):rawFlags() = 0x20A20002（带 shift），
    --    加上 ctrl 之后是 ⌃⇧→ —— 系统没注册这个组合，所以什么都不发生、也没有任何错误。
    --    手势是用鼠标做的，手上顺带按着 ⌘/⇧/⌥ 再正常不过，这就是「偶尔」的来源。
    --
    --    第二条路径：别处带 mods 表的 hs.eventtap.keyStroke 会【强制释放】我们 post 的 ctrl
    --    （官方 Notes，hs/eventtap.lua:257；本文件 pasteClipboardToChatbox / copyToChatbox
    --    和 modules/kiro-cli_… 都在用，都挂在 timer 上，随时可能落进这 60ms 窗口）。
    --
    --    两层加固：
    --      ① 发链之前把悬空的 ctrl 抬一下（链首插一步，见下面）
    --      ② 方向键事件用 :setFlags 把掩码钉成【正好 ctrl + fn】—— 既补上 ctrl，也把环境里
    --         多余的修饰键甩掉
    -- ⚠️⚠️ setFlags 里的 fn 不能省！实测 setFlags({ctrl=true}) → 0x040000，比注册掩码少了 fn，
    --    匹配不上。setFlags({ctrl=true, fn=true}) → 0x840000，和注册掩码完全一致。
    -- ⚠️ 也别改成 ev.newKeyEvent({"ctrl"}, direction, true)：那是「合并事件」捷径，实测同样只给
    --    0x040000（少 fn），而且带 mods 表会把我们刚 post 的 ctrl 强制释放。
    local function pressArrow()
        local ev = hs.eventtap.event

        -- ⌃← / ⌃→ 要的掩码：ctrl + fn（方向键天生带 fn），多一位少一位都匹配不上
        local ARROW_FLAGS = { ctrl = true, fn = true }
        local steps = {
            function() ev.newKeyEvent(hs.keycodes.map.ctrl, true):post() end,
            -- ② 把掩码钉死成 ctrl+fn，不靠继承、也不受环境修饰键干扰
            function() ev.newKeyEvent(direction, true):setFlags(ARROW_FLAGS):post() end,
            function() ev.newKeyEvent(direction, false):setFlags(ARROW_FLAGS):post() end,
            function() ev.newKeyEvent(hs.keycodes.map.ctrl, false):post() end,
        }

        -- ① 悬空 ctrl 自愈：ctrl 看起来已经按着 → 在链子最前面插一步把它抬起来。
        -- ⚠️ 必须作为独立的一步插进链子里（而不是在这儿直接 post）—— 抬起和紧接着的按下之间
        --    要留 KEY_EVENT_GAP，贴在一起发等于没发（flagsChanged 会被合掉）。
        local mods = hs.eventtap.checkKeyboardModifiers()
        vlog("发链前修饰键状态=%s", hs.inspect(mods or {}, { newline = "", indent = "" }))
        if mods and mods.ctrl then
            vlog("ctrl 还是按下状态（上一条链断在半路？/ 手上按着？），链首先补一个 ctrl keyup")
            table.insert(steps, 1, function() ev.newKeyEvent(hs.keycodes.map.ctrl, false):post() end)
        end
        -- ⚠️ 每条链一个独立槽位（见 keyChainSeq 的注释），发完就回收
        keyChainSeq = keyChainSeq + 1
        local slot = "keys" .. keyChainSeq

        local function send(i)
            -- ⚠️ 单步抛错也必须把 ctrl 抬起来，否则链子断在「ctrl 已按下」那一步，
            --    之后所有 ⌃←/⌃→ 都失效、正常打字也乱掉
            local ok, err = pcall(steps[i])
            if not ok then
                print(string.format("[window_control] ⚠️ 按键链第 %d 步失败：%s，强制抬起 ctrl",
                    i, tostring(err)))
                pcall(function() ev.newKeyEvent(hs.keycodes.map.ctrl, false):post() end)
                spaceSwap.timers[slot] = nil
                return
            end
            if i >= #steps then
                spaceSwap.timers[slot] = nil
                -- ⚠️ 别在这儿【当场】读修饰键：刚 post 的 ctrl keyup 这一 tick 还没被 CG 处理完，
                --    读出来一定还是 "ctrl 按着"，看日志的人会以为 ctrl 漏了（实测就被这条误导过）。
                --    隔一拍再读才是真实状态（实测 +0.08s 已经是 ctrl=false）。
                if VERBOSE then
                    spaceSwap.timers[slot .. "chk"] = hs.timer.doAfter(0.08, function()
                        spaceSwap.timers[slot .. "chk"] = nil
                        vlog("按键链发完 80ms 后的修饰键状态=%s",
                            hs.inspect(hs.eventtap.checkKeyboardModifiers(),
                                { newline = "", indent = "" }))
                    end)
                end
                return
            end
            -- ⚠️ timer 存进 spaceSwap.timers 防 GC
            spaceSwap.timers[slot] = hs.timer.doAfter(KEY_EVENT_GAP, function() send(i + 1) end)
        end
        send(1)
        return true
    end

    if method == "yabai" then
        vlog("nth=%d method=yabai → focusByIndex", nth)
        return focusByIndex()
    end

    -- 键盘焦点是不是就在目标那块屏上？
    -- ⭐ currentId 就是那块屏正在显示的那一格，所以「焦点那一格 == currentId」⇔「焦点就在这块屏」。
    --    用 hs.spaces.focusedSpace() 判断而不是查 yabai —— 它读 CGS，实测 ~0ms，不阻塞主线程。
    local focused = hs.spaces.focusedSpace()
    local activeOk, activeId = pcall(hs.spaces.activeSpaceOnScreen, nb.screenUUID)
    vlog("nth=%d 屏幕='%s' focusedSpace=%s currentId=%s targetId=%s activeOnScreen=%s",
        nth, nb.screenName, tostring(focused), tostring(nb.currentId),
        tostring(nb.targetId), activeOk and tostring(activeId) or "取不到")

    -- ⭐ 补发一律先试 yabai（认绝对 index，永远打在对的那块屏上）
    if nth >= 2 then
        print(string.format(
            "[window_control] 第 %d 次改先试 yabai —— 按键那条路认的是键盘焦点那块屏，"
            .. "而 focusedSpace() 的读数滞后约 1.0s，首发没成很可能就是打错屏了", nth))
        if focusByIndex() then return true end
        print("[window_control] yabai 没成（Mission Control 开着？），改发按键 —— MC 下按键跟鼠标走")
        return pressArrow()
    end

    if focused ~= nb.currentId then
        print(string.format(
            "[window_control] 目标在屏幕 '%s'，但键盘焦点不在这块屏 —— ⌃%s 会打到焦点那块屏，先试 yabai",
            nb.screenName, direction == "right" and "→" or "←"))
        if focusByIndex() then return true end
        print("[window_control] yabai 没成（Mission Control 开着？），改发按键 —— MC 下按键跟鼠标走")
    end

    vlog("nth=%d → pressArrow(%s)", nth, direction)
    return pressArrow()
end

-- 切 space 的默认方式（见 postSpaceSwitch）。
-- ⭐ 默认 "shortcut"：Mission Control 活动时只有它管用。不需要在 MC 里用的话
--    改成 "yabai" 更快更准，也可以在调用时单次指定。
local SPACE_SWITCH_METHOD = "shortcut"

-- 等「space 真的切过去了」的上限和轮询间隔（秒）
-- ⚠️ 别改成固定延时后一次性判断 —— 实测 hs.spaces.focusedSpace() 要【约 1.0s】才反映出新的 space
--    （比动画本身慢不少）。之前写死 0.5s 就判定「没切成功」，于是补发 ⌃→，一次交换连跳 3 格
--    （4 → 7），跳到屏幕边缘那下 ⌃→ 没人接，就是那声「嘟」。所以这里改成轮询到真的切过去为止。
local SPACE_SWITCH_TIMEOUT = 2.5
local SPACE_SWITCH_POLL    = 0.05

-- 切 space 最多发几次按键。轮询到超时才算真的丢了，这时补发一次；再不成就放弃，
-- 别一直发 —— 系统快捷键被关掉的话，每发一次就嘟一声
local SPACE_SWITCH_MAX_TRY = 2

-- switch_current_space 那把锁（spaceSwap.timers.switch）的有效期（秒）
-- ⚠️ 这是和 busyGuard 对称的救命阀：轮询的谓词一旦抛错，waitUntil 会静默 stop 且不调 actionFn
--    （见 stepsToTarget 上面那段），settle() 不跑、锁永久占着，之后所有切 space / 交换都被拦死，
--    只能 hs.reload()。所以锁必须会过期，而且另外配一个 switchGuard 兜底 timer。
-- ⚠️ 必须 > 一次完整复查的最坏耗时（SPACE_SWITCH_TIMEOUT × SPACE_SWITCH_MAX_TRY），
--    否则会在还在正常复查时就把锁抢掉
local SWITCH_LOCK_TTL = SPACE_SWITCH_TIMEOUT * SPACE_SWITCH_MAX_TRY + 1

-- swap_space_and_app 的 busy 兜底超时（秒）：比「切 space 最坏情况」再多留点余量
-- ⚠️ 必须 > SWITCH_LOCK_TTL，否则会在切 space 还在正常复查 / 刚被 switchGuard 收尾时就误放锁
local BUSY_GUARD_TIMEOUT = SWITCH_LOCK_TTL + 2

-- 目标那块屏【现在显示的那一格】距离 targetId 还差几格
-- ⭐ 补发按键之前必须重新算一次：⌃← / ⌃→ 是【相对当前格】的，拿发起时算好的方向盲目补发，
--    在「其实已经切到了 / 已经切过头了」的情况下会把 space 越推越远，推到边缘那下还会嘟一声
--    （实测日志：2026-09-18 11:45，⌃← 发了两次都没匹配上目标）。
-- ⚠️⚠️ 这里（以及 arrived()）传给 hs.spaces 的必须是 nb.screenUUID 这个 36 位字符串，
--    【不能】传 hs.screen 对象：hs.spaces 收到对象时会先自己调 screen:getUUID()，而屏幕
--    休眠 / 刚拔掉的那一小段时间 getUUID() 返回 nil，接着 `#screenID` 直接 error()
--    （见 /Applications/Hammerspoon.app/.../extensions/hs/spaces.lua:357-359 与 :495 的注释）。
--    这个 error 会顺着 hs.timer.waitUntil 的谓词抛出去 —— waitUntil 没传 continueOnError，
--    默认 false，于是 timer 当场 stop、actionFn 永远不执行、settle() 不跑、
--    spaceSwap.timers.switch 永久占着 → 之后每次切 space / 交换都被连按保护拦死，只能 reload。
--    这就是「偶尔切不过去，而且必须 reload 才恢复」的根因，别改回去。
-- @param nb table  neighborSpaceUnderMouse 的结果
-- @return number?  0 = 已经到位；>0 = 还要往右几格；<0 = 还要往左几格；nil = 算不出来
local function stepsToTarget(nb)
    local idsOk, ids = pcall(hs.spaces.spacesForScreen, nb.screenUUID)
    if not idsOk or type(ids) ~= "table" then return nil end

    local activeOk, activeId = pcall(hs.spaces.activeSpaceOnScreen, nb.screenUUID)
    if not activeOk then return nil end
    local from, to
    for i, id in ipairs(ids) do
        if id == activeId    then from = i end
        if id == nb.targetId then to   = i end
    end
    -- 目标格没了（space 被销毁 / 显示器插拔），或者当前格不在这块屏的列表里
    if not from or not to then return nil end
    return to - from
end


local M = {}


-- ============================================
-- toggleApp: 切换应用显示状态
-- 如果目标应用已在最前 → 隐藏
-- 否则 → 启动/切换到它
-- 
-- @param appName string  应用名（如 "Chatbox", "Obsidian"）
-- ============================================
function M.toggleApp(appName)
  local frontApp = hs.application.frontmostApplication()
  if frontApp and frontApp:name() == appName then
    frontApp:hide()
    print(string.format("%s hide",appName))
  else
    M.focus_app(appName)
  end
end

-- ============================================
-- toggleAppByBundleID: 用 Bundle ID 切换（更可靠）
-- ============================================
function M.toggleAppByBundleID(bundleID)
  local frontApp = hs.application.frontmostApplication()
  if frontApp and frontApp:bundleID() == bundleID then
    frontApp:hide()
  else
    hs.application.launchOrFocusByBundleID(bundleID)
  end
end

-- ============================================
-- setAppLayout: 把指定应用的主窗口移动到指定位置
-- @param appName string    应用名
-- @param unitRect table    比例矩形 {x, y, w, h}（0~1）
-- @return boolean          是否成功
-- ============================================
function M.setAppLayout(appName, unitRect)
  local app = getRunningApp(appName)
  if not app then
    print(string.format("[setAppLayout] 应用未运行: %s", appName))
    return false
  end
  
  local win = app:mainWindow()
  if not win then
    print(string.format("[setAppLayout] 应用无窗口: %s", appName))
    return false
  end
  
  win:moveToUnit(unitRect)
  print(string.format("[setAppLayout] %s → %s", appName, hs.inspect(unitRect)))
  return true
end

-- ============================================
-- setAppLayoutPartialUnit: 按屏幕比例调整窗口，只改传了的那几项
-- ⭐ 传 nil 的那一项保持窗口原状 —— 比如「只把宽度改成屏幕中间 1/3，高度不动」
--    是 moveToUnit 表达不了的（它四项全设）。
-- @param appName string  应用名
-- @param unit table      { x = 0~1, y = 0~1, w = 0~1, h = 0~1 }，可以只给其中几项
-- @return boolean        是否成功
-- ============================================
function M.setAppLayoutPartialUnit(appName, unit)
  local app = getRunningApp(appName)
  local win = app and app:mainWindow()
  if not win then
    print(string.format("[setAppLayoutPartialUnit] 拿不到 %s 的窗口", appName))
    return false
  end

  -- screen:frame() 是不含菜单栏 / Dock 的可用区域，和 moveToUnit 用的是同一个基准
  local sf = win:screen():frame()
  local f  = win:frame()

  -- 注意：Lua 里 0 是真值，所以 x = 0 / y = 0 也能正常走 unit 分支
  win:setFrame({
    x = unit.x and (sf.x + sf.w * unit.x) or f.x,
    y = unit.y and (sf.y + sf.h * unit.y) or f.y,
    w = unit.w and (sf.w * unit.w)        or f.w,
    h = unit.h and (sf.h * unit.h)        or f.h,
  })
  print(string.format("[setAppLayoutPartialUnit] %s → %s", appName, hs.inspect(unit)))
  return true
end

--- App 是不是已经就绪：在前台 + 有窗口
-- ⭐ 「在前台」才是关键 —— hs.eventtap.keyStroke 是发给前台 App 的，
--    只判断「窗口出现了」的话，键盘事件可能还打在旧的前台 App 身上。
-- ⚠️ 这是个同步谓词，会被轮询每 READY_POLL 秒调一次，所以里面不能有任何等待。
--    「窗口出现后再缓 READY_SETTLE 秒」那层在 whenAppReady 里做。
-- @param appName string
-- @return boolean
function app_is_ready(appName)
    if invalidAppName(appName) then return false end
    local front = hs.application.frontmostApplication()
    if not front then return false end
    local name = front:name()
    if not name or name ~= appName then return false end
    return front:mainWindow() ~= nil
end

--- 聚焦指定 App —— 对外首选入口
--   · App 有窗口且窗口在【内置屏】上 → 直接 launchOrFocus，让 macOS 自己切过去，窗口不动
--   · 其余情况（窗口在外接屏 / App 没运行 / 窗口被关了）→ 走 focus_app_to_current_space
-- 每次调用都会盯着这个 App 直到它真的在前台且有窗口（最多等 timeout 秒），期间：
--   · ⭐ 只有【窗口是新建的】那次（进来时 App 没窗口）才额外沉降 READY_SETTLE 秒等组件加载；
--     App 本来就开着、只是切前台 / 挪 space 的话，组件早好了，不多等一毫秒
--   · ⭐ 同一个 App 的重复调用一律忽略 —— 冷启动要好几秒，用户看不到窗口就会连按快捷键
--   · 传了 onReady 的话，就绪后才执行它；冷启动时后续的 keyStroke 得挂在这里，别用固定延时去赌
-- @param appName string    应用名，如 "Obsidian"
-- @param onReady function? App 就绪后执行；超时则不执行，只报错
-- @param timeout number?   等待上限，默认 READY_TIMEOUT 秒
-- @param settle number?    新窗口的沉降秒数，默认 READY_SETTLE。
--                          ⭐ 调用方自己有「真就绪」判断时传 0（比如 Chatbox 用 AX 等输入框出现），不用再白等
-- @return boolean  聚焦动作本身是否成功（不代表 App 已经就绪）
-- @return string?  失败原因
function M.focus_app(appName, onReady, timeout, settle)
    if invalidAppName(appName) then
        return fail(string.format("appName 必须是非空字符串，收到 '%s'", tostring(appName)))
    end

    if blockedByYabaiRestart() then return true end

    -- 上一次调用还在等这个 App 就绪 → 这次是连按，直接丢掉
    if readyWaits[appName] then
        print(string.format("[window_control] 还在等 '%s' 就绪，忽略这次调用", appName))
        hs.alert.show("还在等" .. appName.. "就绪，忽略这次调用")
        return true
    end

    local ok, err
    local app = getRunningApp(appName)
    local win = app and app:mainWindow()
    local info = win and win:id() and getWindowInfo(win:id())

    -- ⭐ 现在没窗口 = 待会儿那个窗口是新建的，需要沉降等组件加载；
    --    已经有窗口就只是切前台 / 挪 space，不用等。
    settle = win and 0 or (settle or READY_SETTLE)

    -- 判断不了内置屏的时候不报错，直接落到通用路径
    if info and isBuiltinDisplay(info.display) then
        print(string.format("[window_control] '%s' 在内置屏（space %s），直接 launchOrFocus",
            appName, tostring(info.space)))
        if hs.application.launchOrFocus(appName) then
            ok = true
        else
            ok, err = fail(string.format("聚焦不了 '%s'", appName))
        end
    else
        ok, err = focusAppToCurrentSpace(appName)
    end

    -- 聚焦成功就盯着它到就绪：既是 onReady 的触发条件，也是下一次连按的拦截依据
    if ok then whenAppReady(appName, onReady, timeout, settle) end
    return ok, err
end

--- 把当前聚焦窗口移到同屏左边 / 右边的 space（焦点留在原地）
-- 到边缘时在本屏内循环：第 1 格往左 → 最后 1 格，最后 1 格往右 → 第 1 格。
-- 绕圈的那一下会弹 alert —— 焦点留在原地，窗口"凭空"跑到另一头很容易让人懵。
-- ⚠️ yabai 挪失败就直接报错，【不】重启 yabai：有的窗口天生挪不动（比如 Hammerspoon 自己的 console），
--    重启也没用，白白卡 1~2 秒。
-- @param direction string  "left" 或 "right"
-- @return boolean  是否成功
-- @return string?  失败原因
function M.move_focused_window_with_direction(direction)
    local step = DIRECTIONS[direction]
    if not step then
        return fail(string.format("方向只能是 left 或 right，收到 '%s'", tostring(direction)))
    end
    if blockedByYabaiRestart() then return true end

    local win, winErr = getFocusedWindow()
    if not win then return fail(winErr) end

    local allSpaces, spacesErr = getSpacesOnDisplay(win.display)
    if not allSpaces then return fail(spacesErr) end

    local spaces = filterMovable(allSpaces)
    if #spaces < 2 then
        return fail(string.format("屏幕 %d 上只有 %d 个可用 space，无处可去", win.display, #spaces))
    end

    local currentPos = positionOf(spaces, win.space)
    if not currentPos then
        return fail(string.format("窗口所在 space %s 不在可移动列表里（全屏 space？）", tostring(win.space)))
    end

    -- 本屏内循环：先转成 0-based 再取模，回到 1-based
    local targetPos = (currentPos - 1 + step) % #spaces + 1
    local target    = spaces[targetPos]

    local ok, cmdErr = yabai.command("window", win.id, "--space", target.index)
    if not ok then
        -- 标题可能是空串（无标题窗口），那就只报 App 名
        local name = (win.title and win.title ~= "") and string.format("「%s」", win.title) or ""
        return fail(string.format("'%s' 的窗口%s挪不动：%s", win.app or "?", name, cmdErr or "?"))
    end

    print(string.format("[window_control] ✅ '%s' 已从 space %d 移到 space %d（屏幕 %d，方向 %s）",
        win.app or "?", win.space, target.index, win.display, direction))

    -- 取模后的位置 ≠ 直接加步长 = 从一头绕到了另一头
    if targetPos ~= currentPos + step then
        local msg = string.format("🔄 已到%s（space %d → %d）",
            step > 0 and "最右一格，绕回第 1 格" or "最左一格，绕到最后 1 格",
            win.space, target.index)
        hs.alert.show(msg)
        print("[window_control] " .. msg)
    end
    return true
end

--- 把焦点切到【鼠标所在那块屏幕】上左边 / 右边那一格 space
-- ⭐ 认【鼠标】不认键盘焦点：双显示器下把鼠标移到另一块屏，操作的就是那一块（见 neighborSpaceUnderMouse）。
-- ⭐ 自带边缘判断：本屏那个方向已经没有 space 了就什么都不做（提示一句）。所以外部可以直接调，
--    不用自己先算边界 —— 尤其是 yabai 那条路，它的 prev/next 会跨显示器，全靠这里挡住。
-- ⭐ 发出去之后会【轮询复查】到真的切过去为止，超时才补发（最多 SPACE_SWITCH_MAX_TRY 次）——
--    实测 hs.spaces.focusedSpace() 要约 1.0s 才反映出新 space，用固定延时判断会误判成失败、
--    然后补发按键连跳好几格，跳到边缘那下按键没人接还会「嘟」一声。
-- ⚠️ 因此这个函数是【异步】的：返回值只代表「有没有发起」，切没切成看 onDone。
-- @param direction string    "left" 或 "right"
-- @param method string?      "shortcut"（默认 SPACE_SWITCH_METHOD）或 "yabai"，见 postSpaceSwitch
-- @param onDone function?    收尾回调，签名 onDone(landed:boolean)：
--                            landed = true 真的切过去了；false = 到边缘没切 / 发了几次都没切成
-- @param knownTarget table?  调用方已经算好的目标格，形如 { id = <space id>, index = <yabai index> }。
--                            对得上的话 focusByIndex 就不用再花 ~40ms 查一次 id → index
--                            （swap_space_and_app 本来就查过 yabai，顺手传进来）。
--                            ⚠️ 必须带 id：本函数会拿它和自己算出来的 targetId 核对，
--                            对不上就丢掉只用自己的（两次定位之间鼠标可能已经移到另一块屏了，
--                            那时候照用外面给的 index 会切错格）。
-- @return boolean  是否发起成功（到边缘也算成功，此时 onDone(false) 会被调用）
-- @return string?  失败原因
function M.switch_current_space(direction, method, onDone, knownTarget)
    -- ⭐ 连按保护：上一次切 space 的复查还挂着就直接忽略这次。
    -- ⚠️ 这一段必须是函数的【第一件事】，而且丢弃时【不许 print / alert】：
    --    BTT 连发 `hs -c` 时，每个 print 都会被 hs.ipc 同步 sendMessage 给所有活着的 CLI 实例，
    --    sendMessage 等回复时会转 runloop，下一条 ipc 请求就在里面重入执行 ——
    --    重入期间某个 CLI 的端口被 delete 掉、外层还在用它，Hammerspoon 整个崩溃
    --    （崩溃报告 2026-09-23 / 09-26 共 5 份，栈全是 ipc_sendMessage → CFMessagePortIsValid）。
    -- ⚠️ 以前这里是「把上一次的 waitUntil 停掉」，那是个能把整个功能卡死的坑：
    --    swap_space_and_app 把 spaceSwap.busy 的释放挂在这个 waitUntil 的 onDone 上，
    --    这时候只要有人（wgestures.changeCurrentSpace / 再来一次手势）调进来，
    --    上一次的 timer 被停掉 → onDone 永远不来 → busy 永远放不掉 →
    --    之后所有 swap 都被拦死，只能 hs.reload()（实测日志：2026-09-18 21:57 连着三次「还没走完」）。
    -- ⚠️ 忽略的时候必须把 onDone(false) 叫一声，否则换成【本次】调用方的锁放不掉。
    -- ⚠️⚠️ 这把锁【必须会过期】：轮询的谓词一旦抛错，waitUntil 会静默 stop 且永远不调 actionFn
    --    （见 stepsToTarget 上面那段 + SWITCH_LOCK_TTL），settle() 不跑、槽位永远占着 ——
    --    于是之后每一次切 space 都在这里被拦，每一次 swap 都变成「窗口照搬、space 不切」且
    --    因为有 onDone(false) 连告警都没有，只能 hs.reload()。这就是用户报的
    --    「偶尔切不过去，之后必须 reload」。所以超过 TTL 就把旧锁抢掉。
    -- ⭐ 锁的标志是 switchStartedAt（不是 timers.switch）：timers.switch 要等 attempt() 里
    --    postSpaceSwitch 之后才赋值，中间那几行 vlog / print 一转 runloop，重入的调用就会从这个空档钻过去。
    if spaceSwap.switchStartedAt then
        local heldFor = hs.timer.secondsSinceEpoch() - spaceSwap.switchStartedAt
        if heldFor < SWITCH_LOCK_TTL then
            if onDone then onDone(false) end
            return true
        end
        -- 锁过期是罕见路径（复查 timer 死了），这里打日志没关系
        print(string.format(
            "[window_control] ⚠️ 上一次切 space 的锁已经占了 %.1fs（> %.1fs），"
            .. "说明那次的复查 timer 死了（谓词抛错？），强制抢过来",
            heldFor, SWITCH_LOCK_TTL))
        pcall(function() spaceSwap.timers.switch:stop() end)
        spaceSwap.timers.switch = nil
        if spaceSwap.timers.switchGuard then
            pcall(function() spaceSwap.timers.switchGuard:stop() end)
            spaceSwap.timers.switchGuard = nil
        end
    end

    -- ⭐ 检查通过就【立刻】上锁，后面任何 print 引发的重入都会被上面拦掉
    local startedAt = hs.timer.secondsSinceEpoch()
    spaceSwap.switchStartedAt = startedAt

    -- 还没发起就结束（参数错 / 定位失败 / 到边缘）时放锁。
    -- ⚠️ 只放自己那把：锁要是已经被别人（过期抢锁）换掉了，别误放别人的
    local function releaseLock()
        if spaceSwap.switchStartedAt == startedAt then spaceSwap.switchStartedAt = nil end
    end

    method = method or SPACE_SWITCH_METHOD

    local step = DIRECTIONS[direction]
    if not step then
        releaseLock()
        return fail(string.format("方向只能是 left 或 right，收到 '%s'", tostring(direction)))
    end
    if method ~= "shortcut" and method ~= "yabai" then
        releaseLock()
        return fail(string.format("切 space 的方式只能是 shortcut 或 yabai，收到 '%s'",
            tostring(method)))
    end

    local nb, nbErr = neighborSpaceUnderMouse(step)
    if not nb then
        releaseLock()
        return fail(nbErr)
    end

    -- ⚠️ 只有外面给的 id 和自己算出来的 targetId 是同一格，才敢用外面给的 index
    if knownTarget and knownTarget.id == nb.targetId then
        nb.targetYabaiIndex = knownTarget.index
    elseif knownTarget then
        vlog("调用方给的目标 space id=%s 和自己算出来的 %s 不一致，丢掉外面那份 index",
            tostring(knownTarget.id), tostring(nb.targetId))
    end

    if not nb.targetId then
        -- ⭐ 这条路不切 space，所以 alert 当场弹是安全的
        --    （切完再弹会被钉死在旧的那格上，见 CLAUDE.md「别动这些」）
        local msg = string.format("已经是屏幕 '%s' 的%s一格（第 %d/%d 格），不切",
            nb.screenName, step > 0 and "最右" or "最左", nb.pos, nb.count)
        print("[window_control] " .. msg)
        hs.alert.show("🔚 " .. msg)
        -- 先放锁再叫 onDone：onDone 里可能又要发起一次切 space
        releaseLock()
        if onDone then onDone(false) end
        return true
    end

    -- ⭐ 复查的是「目标那块屏现在显示的是不是 target」，用 hs.spaces.activeSpaceOnScreen(screen)：
    --    · 不用 hs.spaces.focusedSpace() —— 那是【键盘焦点】那一格。鼠标在另一块屏时它根本不是
    --      我们要看的那一格，会永远判定失败、然后一直补发，把另一块屏一格一格推着走。
    --    · 不用 yabai 查 —— 它在刚切完的一瞬间会返回旧值（实测滞后），MC 活动时更是查不了。
    --      hs.spaces 直接读 CGS，MC 开着也读得到（实测）。
    -- ⚠️ timer 必须存进 spaceSwap.timers，不然会被 GC（见文件里其他同类注释）
    -- ⚠️ 轮询回调里只许放 hs.spaces 这种 ~0ms 的调用，别放 yabai.query（一次 40ms，
    --    50ms 一跳的话主线程基本被占满，hs.ipc 会一直拒请求）
    -- 收尾：先把 timer 槽位腾出来【再】叫 onDone —— onDone 里可能又要发起一次切 space
    -- （swap_space_and_app 的 refocusAndFinish 就是），槽位还占着的话会被上面的连按保护拦掉
    -- ⚠️ 屏幕名字【现在】就取好：下面几处日志是在 2.5~6s 后的 timer 回调里打的，那时候屏幕可能
    --    已经拔掉了。而 actionFn 里一抛错，waitUntil 早就 stop 了，settle 就轮不到跑
    --    （只能靠 switchGuard 捞回来）。能提前算的就别留到回调里。
    local screenName = nb.screenName

    -- ⚠️ 必须幂等：switchGuard 兜底和正常回调都可能走到这里（同 swap_space_and_app 的 finish）
    local settled = false
    local function settle(landed)
        if settled then return end
        settled = true

        -- ⚠️ 锁已经被过期抢锁换成别人的了，就别去动别人的 timer 槽位
        if spaceSwap.switchStartedAt == startedAt then
            spaceSwap.timers.switch = nil
            spaceSwap.switchStartedAt = nil
            if spaceSwap.timers.switchGuard then
                pcall(function() spaceSwap.timers.switchGuard:stop() end)
                spaceSwap.timers.switchGuard = nil
            end
        end
        vlog("settle(landed=%s)，从发起算起 %.2fs", tostring(landed),
            hs.timer.secondsSinceEpoch() - startedAt)
        if onDone then onDone(landed) end
    end

    -- ⭐ 复查用的「到位了没有」。
    -- ⚠️⚠️ 传 nb.screenUUID（36 位字符串），【不要】传 nb.screen 对象，而且必须 pcall ——
    --    理由见 stepsToTarget 上面那段：屏幕断开瞬间 hs.spaces 会 error()，而 waitUntil
    --    的谓词抛错会让整个复查静默死掉、锁永久占着。出错就当「还没到」，让 deadline 正常收口。
    local function arrived()
        local ok, id = pcall(hs.spaces.activeSpaceOnScreen, nb.screenUUID)
        return ok and id == nb.targetId
    end

    local function attempt(nth)
        -- ⭐ 每次（包括补发）都按【当前】位置重新算方向和距离，别用发起时那个方向盲目重发。
        --    delta == 0 说明已经到位了（常见于 hs.spaces 读数滞后 / 上一次其实成功了）。
        local delta = stepsToTarget(nb)
        vlog("attempt(%d) delta=%s active=%s target=%s", nth, tostring(delta),
            tostring(select(2, pcall(hs.spaces.activeSpaceOnScreen, nb.screenUUID))),
            tostring(nb.targetId))
        if delta == 0 then
            settle(true)
            return
        end
        -- 算不出来（space 被销毁 / 显示器插拔）就沿用发起时的方向，至少还是原来的行为
        local dir = direction
        if delta then dir = delta > 0 and "right" or "left" end
        if dir ~= direction then
            print(string.format("[window_control] 当前格比预期偏了 %d 格，这次改发 %s",
                delta, dir))
        end

        postSpaceSwitch(dir, method, nb, nth)

        local deadline = hs.timer.secondsSinceEpoch() + SPACE_SWITCH_TIMEOUT

        spaceSwap.timers.switch = hs.timer.waitUntil(
            function() return arrived() or hs.timer.secondsSinceEpoch() > deadline end,
            function()
                -- waitUntil 在调 actionFn 之前已经自己 stop 了（见 hs/timer.lua 的实现），
                -- 这里不用再停；槽位由 settle / 下一次 attempt 接手
                if arrived() then
                    settle(true)
                    return
                end

                if nth >= SPACE_SWITCH_MAX_TRY then
                    print(string.format(
                        "[window_control] ⚠️ 发了 %d 次也没切到屏幕 '%s' 的第 %d 格，放弃"
                        .. "（系统设置 → 键盘 → 键盘快捷键 → 调度中心里"
                        .. "「移到左边/右边一个空间」是不是被关掉了？）",
                        nth, screenName, nb.pos + step))
                    settle(false)
                    return
                end

                print(string.format("[window_control] ⚠️ %.1fs 内没切过去，补发第 %d 次",
                    SPACE_SWITCH_TIMEOUT, nth + 1))
                attempt(nth + 1)
            end,
            SPACE_SWITCH_POLL)
    end

    -- ⚠️⚠️ 兜底 timer：和 swap_space_and_app 的 busyGuard 对称，少了它这把锁就是个没有出口的死锁。
    --    只要 SWITCH_LOCK_TTL 到了还没 settle（复查 timer 被谁停掉、谓词抛错、postSpaceSwitch
    --    抛错导致槽位没被重新赋值……任何原因），就强制收尾 —— 宁可报一次「没切成」，
    --    也绝不能把槽位永久占着（那会让之后所有切 space / 交换静默失效，只能 reload）。
    -- ⚠️ timer 存进 spaceSwap.timers 防 GC（锁本身在函数开头就已经上了）
    spaceSwap.timers.switchGuard = hs.timer.doAfter(SWITCH_LOCK_TTL, function()
        if settled then return end
        print(string.format(
            "[window_control] ⚠️ %.1fs 内切 space 没收尾（复查 timer 死了？），强制放掉锁",
            SWITCH_LOCK_TTL))
        settle(arrived())
    end)

    attempt(1)
    return true
end

--- 把 focused screen 的当前 space 跟同屏左边 / 右边那一格【整批互换窗口】，焦点跟着自己的窗口走
-- ⭐ 为什么是「互换窗口」而不是真的重排 space：本机 SIP 是开着的，而 yabai 的
--    `space --move` / `space --swap` 属于 scripting addition 功能，SIP 开着时会被直接忽略
--    （yabai 原话：requires System Integrity Protection to be partially disabled）。
-- ⚠️ 到边界【不绕圈】，直接什么都不做。整格内容绕圈之后没人能看懂 Mission Control 变成了什么样
--    （move_focused_window_with_direction 会绕圈，那是因为它只挪一个窗口，别照抄）
-- ⚠️ 只在窗口自己那块屏幕的 space 里换，跟本文件其他函数一样不跨显示器
-- ⚠️ 前提：系统设置里「根据最近使用情况自动重新排列空间」必须关掉（mru-spaces = 0），
--    否则 space index 会自己漂移，本函数和 move_focused_window_with_direction 都会变得不可预测
-- @param direction string  "left" 或 "right"
-- @return boolean  是否成功（到边界的空操作也算成功）
-- @return string?  失败原因
-- swap_space_and_app 的本体。调用前 spaceSwap.busy 已经由外层置上。
-- @return boolean  是否成功
-- @return string?  失败原因
-- @return boolean? true = 已经交给 switch_current_space 异步收尾（busy 由 finish() 放）；
--                  否则（提前 return）由外层当场放掉 busy
local function doSwap(direction)
    local step = DIRECTIONS[direction]
    if not step then
        return fail(string.format("方向只能是 left 或 right，收到 '%s'", tostring(direction)))
    end

    -- ⭐ 这里【不用】getFocusedWindow()：它要求当前有聚焦窗口，而空 space、点到桌面都拿不到。
    --    「把两格 space 换一下」跟当前有没有窗口无关。
    -- ⭐ 必须和 switch_current_space 用【同一个】定位方式（都按鼠标那块屏）——
    --    一个按鼠标、一个按键盘焦点的话，双屏下会出现「在 A 屏搬窗口、切的却是 B 屏」的错乱。
    local current, _, curErr = spaceUnderMouse()
    if not current then return fail(curErr) end

    -- ⭐ 边缘判断全交给 adjacentSpaceOnDisplay：它只在本屏的 space 列表里找邻居，
    --    所以 display 1 的最后一格往右、display 2 的第一格往左都是 nil（不会串到隔壁屏幕去）
    local target, targetErr = adjacentSpaceOnDisplay(current.display, current.index, step)
    if targetErr then return fail(targetErr) end
    if not target then
        local msg = string.format("已经是屏幕 %d 的%s一格，没得换",
            current.display, step > 0 and "最右" or "最左")
        print("[window_control] " .. msg)
        hs.alert.show("🔚 " .. msg)
        return true
    end

    -- ⚠️ 别用 filterMovable 把全屏格滤掉再取邻居 —— 那样「右边」的含义会跳过全屏格，
    --    跟 Mission Control 里看到的顺序不一致，比直接报错更让人困惑
    if current["is-native-fullscreen"] or target["is-native-fullscreen"] then
        return fail(string.format("space %d / %d 里有原生全屏，收不了外来窗口，换不了",
            current.index, target.index))
    end

    -- ⭐ 两边都先查完再动手：边查边搬会把刚搬过去的窗口又搬回来
    local curWins, curWinsErr = movableWindowsOnSpace(current.index)
    if not curWins then return fail(curWinsErr) end
    local targetWins, targetWinsErr = movableWindowsOnSpace(target.index)
    if not targetWins then return fail(targetWinsErr) end

    -- ⭐ 原聚焦窗口直接从快照里挑 has-focus 的那个，不用 hs.window.focusedWindow()——
    --    点到桌面时后者返回的是 Finder 的桌面元素（id == 0），拿它去 focus 会聚焦到 Finder。
    --    空 space / 点了桌面时这里就是 nil，跳过重新聚焦即可。
    local focusedId
    for _, win in ipairs(curWins) do
        if win["has-focus"] then focusedId = win.id break end
    end

    -- ⚠️ alert 必须在切 space【之前】发：hs.alert 底层是 hs.canvas，默认 behavior 为 0，
    --    会被钉死在「创建那一瞬间活动的那格 space」上，切过去就看不见了（见 CLAUDE.md）
    local msg = string.format("🔄 space %d ⇄ %d（%d ⇄ %d 个窗口）",
        current.index, target.index, #curWins, #targetWins)
    hs.alert.show(msg)
    print("[window_control] " .. msg)

    -- 先把眼前这格搬空、再把邻居搬进来 —— 视觉上是「一批换一批」；
    -- 反过来会出现两批窗口短暂叠在同一格上
    local failed = moveWindowsToSpace(curWins, target.index)
        + moveWindowsToSpace(targetWins, current.index)

    print(string.format(
        "[window_control] ✅ 已交换 space %d ⇄ %d（屏幕 %d，方向 %s，搬失败 %d）",
        current.index, target.index, current.display, direction, failed))

    -- 收尾：真正搬失败的（不是上面那些「无视」的）如实报一声，并放掉连按保护
    -- ⚠️ 必须幂等：兜底 timer 和正常回调都可能走到这里
    local finished = false
    local function finish()
        if finished then return end
        finished = true

        if spaceSwap.timers.busyGuard then
            spaceSwap.timers.busyGuard:stop()
            spaceSwap.timers.busyGuard = nil
        end
        spaceSwap.busy = false

        if failed > 0 then
            hs.alert.show(string.format("⚠️ 有 %d 个窗口没搬动，详见控制台", failed))
        end
    end

    -- ⚠️ 兜底：busy 的释放挂在 switch_current_space 的异步回调上，那个回调只要因为任何原因没来
    --    （timer 被别人停掉、回调里抛错、显示器插拔让复查一直算不出来……），
    --    busy 就永远放不掉，之后每一次交换都被连按保护拦死，只能 hs.reload()。
    --    实测踩过（2026-09-18 21:57 连着三次「还没走完」），所以这里必须有个救命 timer。
    -- ⚠️ timer 存进 spaceSwap.timers 防 GC
    spaceSwap.timers.busyGuard = hs.timer.doAfter(BUSY_GUARD_TIMEOUT, function()
        if spaceSwap.busy and not finished then
            print(string.format(
                "[window_control] ⚠️ %.1fs 内没收到切 space 的收尾回调，强制放掉连按保护",
                BUSY_GUARD_TIMEOUT))
            finish()
        end
    end)

    -- 切完 space、动画走完之后要做的收尾：抢回焦点 + 放锁
    local function refocusAndFinish()
        -- focusedId 为 nil = 交换前那一格没有聚焦窗口（空 space / 点了桌面），只切格子就够了
        if focusedId then
            local fok, fErr = yabai.command("window", "--focus", focusedId)
            if not fok then
                print(string.format("[window_control] ⚠️ 重新聚焦窗口 %s 失败：%s",
                    tostring(focusedId), tostring(fErr)))
            end
        end
        finish()
    end

    -- 焦点跟着自己的窗口走 —— 它们现在在 target 那一格。
    -- ⭐ 当前格没有窗口（或没有搬得动的窗口）时【照样切过去】：跟有窗口时保持一致，
    --    「按右就是去右边那一格」这条规则不留例外。
    -- ⭐ 边缘判断 + 复查补发都在 switch_current_space 里，这里只管收尾。
    --    它会再查一次当前 space（多一个 ~10ms 子进程）—— 换来的是那个函数可以独立对外用，值。
    -- ⚠️ 它没发起成功的话 onDone 不会被调用，所以这里得自己兜一下，
    --    否则 spaceSwap.busy 永远放不掉，后面所有交换都会被连按保护拦死。
    -- ⭐ target.index 是本函数刚用 yabai 算好的，顺手传下去 —— 走 yabai 那条路（补发 / MC 之外的
    --    分支）就不用再花 ~40ms 查一次 id → index 了
    if not M.switch_current_space(direction, SPACE_SWITCH_METHOD, refocusAndFinish,
                                  { id = target.id, index = target.index }) then
        refocusAndFinish()
    end

    return true, nil, true
end

function M.swap_space_and_app(direction)
    -- ⭐ 连按保护：上一次的切 space 动画没走完就再来一次，会读到过期状态把窗口搬乱（实测过）
    -- ⭐⭐ switch_current_space 的锁也要在【搬窗口之前】就检查掉。
    -- ⚠️ 以前只在最后调 switch_current_space 时才撞上那把锁，结果是：窗口已经全搬完了，
    --    切 space 那一步被静默拦掉（还带着 onDone(false)，连告警都没有）——
    --    留下「窗口换了、space 没换」的半成品，正是用户看到的「切换 current space 失败」之一。
    --    宁可整件事都不做。（锁过期的情况交给 switch_current_space 里那段去抢，这里只看没过期的。）
    -- ⚠️⚠️ 这两道检查必须是函数的【第一件事】，丢弃时【不许 print / alert】，
    --    通过后【立刻】置 busy —— 理由见 switch_current_space 开头：BTT 连发 `hs -c` 时，
    --    任何 print 都会让 hs.ipc 转 runloop、下一条请求重入执行，这是 Hammerspoon 整个崩溃的根因。
    --    以前 busy 是在 spaceUnderMouse / 几次 yabai 查询 / print 之后才置上的，
    --    重入的那一次看到 busy 还是 false，就会同时跑两次交换。
    if spaceSwap.busy then return true end
    if spaceSwap.switchStartedAt
        and (hs.timer.secondsSinceEpoch() - spaceSwap.switchStartedAt) < SWITCH_LOCK_TTL then
        return true
    end
    spaceSwap.busy = true

    -- ⚠️ 本体抛错或提前 return（没交给异步收尾）时必须当场放掉 busy，否则要等 busyGuard
    --    （那时它甚至可能还没创建），之后的交换全被拦死
    local okCall, ok, err, handedOff = pcall(doSwap, direction)
    if not okCall then
        spaceSwap.busy = false
        return fail("交换 space 时出错：" .. tostring(ok))
    end
    if not handedOff then spaceSwap.busy = false end
    return ok, err
end

-- ============================================
-- Chatbox：全程走 AX（Accessibility），不发按键、不用固定延时
-- ⭐ 每一步都读 Chatbox 的 AX 树确认「真的到了」再走下一步：
--    界面加载完（输入框 + 发送按钮都在）→ 切到目标 session → 输入框换成剪贴板内容 → 按「发送」
-- ⭐ AX 读写都不需要 Chatbox 在前台（2026-12-26 实测）；切到前台只是为了让用户看回复
-- ⚠️ 下面这些标识都是从 Chatbox 1.25.2 的 AX 树里实测出来的，Chatbox 升级改了 UI 就可能失效 ——
--    失效时表现为某一步超时报错、什么都不发，不会发错地方。到时候重新探一遍 AX 树改这几个常量。
-- ============================================
local CHATBOX_AX = {
  INPUT_DOM_ID        = "message-input",                        -- 输入框 AXTextArea 的 AXDOMIdentifier
  -- 发送按钮 AXButton 的 AXDescription，随 UI 语言变：中文「发送」、英文「Send」。
  -- ⚠️ 这里一律写小写，比较时先把 AXDescription 转小写（不区分大小写）
  SEND_DESCS          = { ["发送"] = true, ["send"] = true },
  SESSION_LIST_CLASS  = "sidebar-session-list",                 -- 左侧 session 列表容器
  SESSION_ITEM_CLASS  = "group/session-item",                   -- 每个 session 条目（从上往下，置顶 + 对话连着数）
  -- ⚠️ 活跃条目只能靠这个样式 class 认：AXSelected 全是 false、AXARIACurrent 全是 nil
  SESSION_ACTIVE_CLASS = "bg-chatbox-background-secondary-hover",
  -- 侧边栏展开 / 折叠按钮：按里面图标的 class 认（AXDescription 是「展开」/「折叠」，随 UI 语言变，图标不变）
  -- ⚠️ 侧边栏折叠时 session 列表整个不在 AX 树里，要切 session 只能先展开
  SIDEBAR_EXPAND_ICON   = "tabler-icon-layout-sidebar-left-expand",
  SIDEBAR_COLLAPSE_ICON = "tabler-icon-layout-sidebar-left-collapse",
}

-- 各步骤的等待上限（秒）。这是【超时】不是延时：条件一满足就立刻往下走
local CHATBOX_UI_TIMEOUT      = 10   -- 冷启动 / 重开窗口后等界面挂载
local CHATBOX_SWITCH_TIMEOUT  = 2    -- 等切 session 生效
local CHATBOX_FILL_TIMEOUT    = 1    -- 等输入框换成新内容（写完立刻读是旧值，~20ms 后才更新）
local CHATBOX_COPY_TIMEOUT    = 1    -- ⌘C 后等剪贴板变化
-- 轮询间隔。⚠️ 一次整树遍历 ~70ms（同步、占主线程），别轮询得太密
local CHATBOX_POLL            = 0.15

-- ⚠️ 正在跑的等待 timer 必须存 module 级，不然会被 GC，等待静默失效
-- busy = 一次发送还没走完；连按时直接丢掉，别让两串流程同时改输入框
local chatboxSend = { busy = false, timer = nil }

-- ============================================
-- resolveSessionIndex: session 名 → 侧边栏序号（从 1 开始）
-- ⚠️ sessionName 是外部输入（wgestures / hs -c 手敲），认不出来就当场报错，
--    别让 nil 一路漏下去 —— 那会切完 App 才炸，现场只剩「什么也没发生」。
-- @param sessionName string
-- @return integer?  认不出来返回 nil（已提示用户）
-- ============================================
local function resolveSessionIndex(sessionName)
  local index = common.CHATBOX_SESSION_INDEX[sessionName]
  if not index then
    local valid = {}
    for name in pairs(common.CHATBOX_SESSION_INDEX) do table.insert(valid, name) end
    table.sort(valid)
    fail(string.format("未知的 Chatbox session: %s（可用：%s）",
                       tostring(sessionName), table.concat(valid, ", ")))
    return nil
  end
  return index
end

-- AX 元素的 class 列表里有没有 name
local function axHasClass(el, name)
  for _, c in ipairs(el:attributeValue("AXDOMClassList") or {}) do
    if c == name then return true end
  end
  return false
end

-- Chatbox 主窗口的 AX 元素；没运行 / 没窗口返回 nil
-- ⭐ 顺手打开 AXManualAccessibility：Electron 默认不建 AX 树，要外部打开这个开关（已经是 true 就是无操作）
local function chatboxWindowAX()
  local app = getRunningApp(common.CHATBOX_APP)
  if not app then return nil end
  local appEl = hs.axuielement.applicationElement(app)
  if not appEl then return nil end
  appEl:setAttributeValue("AXManualAccessibility", true)
  return appEl:attributeValue("AXMainWindow")
end

-- 一次遍历同时找输入框和发送按钮，两个都找到就提前收手
-- @return input?, sendButton?
local function findChatboxControls(win)
  local input, send
  local function walk(el, depth)
    if (input and send) or depth > 40 then return end
    if not input and el:attributeValue("AXDOMIdentifier") == CHATBOX_AX.INPUT_DOM_ID then
      input = el
    elseif not send and el:attributeValue("AXRole") == "AXButton" then
      local desc = el:attributeValue("AXDescription")
      if type(desc) == "string" and CHATBOX_AX.SEND_DESCS[desc:lower()] then send = el end
    end
    for _, child in ipairs(el:attributeValue("AXChildren") or {}) do
      walk(child, depth + 1)
      if input and send then return end
    end
  end
  walk(win, 0)
  return input, send
end

-- 左侧 session 条目，按从上往下的顺序
local function chatboxSessionItems(win)
  local list
  local function findList(el, depth)
    if list or depth > 15 then return end
    if axHasClass(el, CHATBOX_AX.SESSION_LIST_CLASS) then list = el return end
    for _, child in ipairs(el:attributeValue("AXChildren") or {}) do
      findList(child, depth + 1)
      if list then return end
    end
  end
  findList(win, 0)

  local items = {}
  local function collect(el, depth)
    if depth > 6 then return end
    if axHasClass(el, CHATBOX_AX.SESSION_ITEM_CLASS) then table.insert(items, el) return end
    for _, child in ipairs(el:attributeValue("AXChildren") or {}) do collect(child, depth + 1) end
  end
  if list then collect(list, 0) end
  return items
end

-- 找「直接子元素里有 class 为 iconClass 的图标」的 AXButton（侧边栏展开 / 折叠按钮在窗口顶部，深度很浅）
local function findButtonByIcon(win, iconClass)
  local found
  local function walk(el, depth)
    if found or depth > 14 then return end
    if el:attributeValue("AXRole") == "AXButton" then
      for _, child in ipairs(el:attributeValue("AXChildren") or {}) do
        if axHasClass(child, iconClass) then found = el return end
      end
    end
    for _, child in ipairs(el:attributeValue("AXChildren") or {}) do
      walk(child, depth + 1)
      if found then return end
    end
  end
  walk(win, 0)
  return found
end

-- 当前活跃 session 的序号；认不出来返回 nil
local function activeSessionIndex(items)
  for i, item in ipairs(items) do
    if axHasClass(item, CHATBOX_AX.SESSION_ACTIVE_CLASS) then return i end
  end
  return nil
end

-- textarea 会把 \r\n 规整成 \n，比较前两边统一一下
local function normalizeNewlines(s)
  return (s:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

-- ============================================
-- chatboxWaitFor: 轮询直到 probe() 返回非 nil，把那个值交给 onOk
-- ⭐ probe 的结果直接传下去，不用在回调里再遍历一次 AX 树
-- ⚠️ 超时 / probe 抛错都【不会】回调 onOk，只报错并放掉 busy —— 发错地方比什么都不做更糟
-- @param desc string     这一步在等什么，用于报错
-- @param probe function  返回非 nil 表示条件满足
-- @param timeout number
-- @param onOk function   onOk(probe 的返回值)
-- ============================================
local function chatboxWaitFor(desc, probe, timeout, onOk)
  local deadline = hs.timer.secondsSinceEpoch() + timeout
  local result, probeErr
  chatboxSend.timer = hs.timer.waitUntil(
    function()
      local ok, v = pcall(probe)
      if ok then result = v else probeErr = v end
      return result ~= nil or probeErr ~= nil or hs.timer.secondsSinceEpoch() > deadline
    end,
    function()
      chatboxSend.timer = nil
      if result == nil then
        chatboxSend.busy = false
        fail(string.format("Chatbox：%s%s，后续动作已取消", desc,
          probeErr and ("时出错：" .. tostring(probeErr)) or string.format("，%.0f 秒内没等到", timeout)))
        return
      end
      local ok, err = pcall(onOk, result)
      if not ok then
        chatboxSend.busy = false
        fail("Chatbox：" .. desc .. " 之后出错：" .. tostring(err))
      end
    end,
    CHATBOX_POLL)
end

-- ============================================
-- pasteClipboardToChatbox: 把剪贴板内容发到 Chatbox 的指定 session
--   1. 等界面加载完：输入框、发送按钮、第 index 个 session 条目都在（冷启动的真正就绪信号）
--      侧边栏折叠着的话 session 列表不在 AX 树里 → 先 AXPress「展开」，切完 session 再折回去
--   2. 目标 session 已经是当前 session 就跳过；否则对它 AXPress，等它变成活跃
--   3. 输入框 AXValue 直接换成剪贴板内容（原有草稿直接覆盖），等读回一致
--   4. 对「发送」按钮 AXPress，完成（不等输入框变空）
-- ⭐ 不需要 Chatbox 在前台，也不用先把光标放进输入框
-- ⭐ 实测直接写 AXValue 再按发送，发出去的就是新内容（React 状态跟得上）
-- @param sessionName string  见 common.CHATBOX_SESSION
-- ============================================
function M.pasteClipboardToChatbox(sessionName)
  local index = resolveSessionIndex(sessionName)
  if not index then return end

  if chatboxSend.busy then
    print("[window_control] Chatbox 上一次发送还没走完，忽略这次调用")
    return
  end

  local text = hs.pasteboard.getContents()
  if not text or text == "" then
    fail("剪贴板是空的，没有内容可以发到 Chatbox")
    return
  end
  local wanted = normalizeNewlines(text)

  chatboxSend.busy = true
  local t0 = hs.timer.secondsSinceEpoch()
  local function elapsed() return (hs.timer.secondsSinceEpoch() - t0) * 1000 end

  -- 4. 发送
  local function send(sendButton)
    sendButton:performAction("AXPress")
    chatboxSend.busy = false
    print(string.format("[window_control] ✅ Chatbox 已发送到 session #%d（%d 字，%.0fms）",
      index, utf8.len(text) or #text, elapsed()))
  end

  -- 3. 换内容：切 session 后元素可能重建了，重新找一次再写
  local function fill(win)
    local input = findChatboxControls(win)
    if not input then error("切完 session 找不到输入框") end
    input:setAttributeValue("AXValue", text)
    -- ⚠️ 写完立刻读回的还是旧值，要轮询到新值出现；发送按钮在这时候一起重新拿
    chatboxWaitFor("等输入框换成剪贴板内容", function()
      local inp, btn = findChatboxControls(win)
      local v = inp and inp:attributeValue("AXValue")
      if v and btn and normalizeNewlines(v) == wanted then return btn end
    end, CHATBOX_FILL_TIMEOUT, function(btn)
      vlog("Chatbox 输入框已替换（%.0fms）", elapsed())
      send(btn)
    end)
  end

  -- 2b. 切 session：已经是目标就跳过；切完（或跳过）后，侧边栏是我们临时展开的就折回去，再换内容
  -- @param collapseAfter boolean  侧边栏原本是折叠的
  local function switchSession(win, items, collapseAfter)
    local function done()
      if collapseAfter then
        -- 还原用户的布局。折叠失败不影响发送，只记一笔
        local collapse = findButtonByIcon(win, CHATBOX_AX.SIDEBAR_COLLAPSE_ICON)
        if collapse then collapse:performAction("AXPress")
        else print("[window_control] ⚠️ Chatbox 找不到侧边栏折叠按钮，侧边栏保持展开") end
      end
      fill(win)
    end

    if activeSessionIndex(items) == index then
      vlog("Chatbox 已经在 session #%d，跳过切换", index)
      return done()
    end
    items[index]:performAction("AXPress")
    chatboxWaitFor(string.format("等切到 session #%d", index), function()
      if activeSessionIndex(chatboxSessionItems(win)) == index then return true end
    end, CHATBOX_SWITCH_TIMEOUT, function()
      vlog("Chatbox 已切到 session #%d（%.0fms）", index, elapsed())
      done()
    end)
  end

  -- 1. 等界面加载完：输入框 + 发送按钮都在，且 侧边栏列出了第 index 个条目 或者 侧边栏是折叠的（有展开按钮）
  chatboxWaitFor("等界面加载", function()
    local win = chatboxWindowAX()
    if not win then return nil end
    local input, btn = findChatboxControls(win)
    if not (input and btn) then return nil end
    local items = chatboxSessionItems(win)
    if #items >= index then return { win = win, items = items } end
    local expand = findButtonByIcon(win, CHATBOX_AX.SIDEBAR_EXPAND_ICON)
    if expand then return { win = win, expand = expand } end
    return nil   -- 侧边栏开着但还没渲染完（冷启动），继续等
  end, CHATBOX_UI_TIMEOUT, function(ui)
    vlog("Chatbox 界面就绪（%.0fms）", elapsed())
    if ui.items then return switchSession(ui.win, ui.items, false) end

    -- 2a. 侧边栏折叠着：session 列表不在 AX 树里，先展开（实测 ~150ms 列表出现）
    ui.expand:performAction("AXPress")
    chatboxWaitFor("等侧边栏展开", function()
      local items = chatboxSessionItems(ui.win)
      if #items >= index then return items end
    end, CHATBOX_SWITCH_TIMEOUT, function(items)
      vlog("Chatbox 侧边栏已展开（%.0fms）", elapsed())
      switchSession(ui.win, items, true)
    end)
  end)
end

-- ============================================
-- focusChatboxThenExecute: 聚焦 Chatbox，等它到前台 + 有窗口后执行 execute(sessionName)
-- ⭐ 新窗口不再额外沉降（settle = 0）：真正的「界面能用了」由 pasteClipboardToChatbox 用 AX 去等，
--    只做布局的调用方（obsidian_chatbox_management 的 layoutChatbox）也不需要等组件加载
-- @param sessionName string   转发给 execute，见 common.CHATBOX_SESSION
-- @param execute function?    Chatbox 就绪后执行，签名 execute(sessionName)；不传就只聚焦
-- ============================================
function M.focusChatboxThenExecute(sessionName, execute)
  -- ⭐ 校验放在切 App 之前：名字错了就什么都别做，省得切过去再失败
  if not resolveSessionIndex(sessionName) then return end

  M.focus_app(common.CHATBOX_APP, function()
    if execute then execute(sessionName) end
  end, nil, 0)
end

-- ============================================
-- copyToChatbox: 复制选中 → 切到 Chatbox → 发到指定 session
-- ⭐ 外部入口（wgestures.sendToChatbox）就打在这里，sessionName 是字符串
-- ⭐ ⌘C 后不固定等，而是等剪贴板 changeCount 变化；没变 = 没选中东西，直接报错不发
-- @param sessionName string  见 common.CHATBOX_SESSION
-- ============================================
function M.copyToChatbox(sessionName)
  if not resolveSessionIndex(sessionName) then return end

  local before = hs.pasteboard.changeCount()
  hs.eventtap.keyStroke({"cmd"}, "c")

  local deadline = hs.timer.secondsSinceEpoch() + CHATBOX_COPY_TIMEOUT
  chatboxSend.copyTimer = hs.timer.waitUntil(
    function()
      return hs.pasteboard.changeCount() ~= before or hs.timer.secondsSinceEpoch() > deadline
    end,
    function()
      chatboxSend.copyTimer = nil
      if hs.pasteboard.changeCount() == before then
        fail("⌘C 之后剪贴板没变化（没选中内容？），不发送")
        return
      end
      M.focusChatboxThenExecute(sessionName, M.pasteClipboardToChatbox)
    end,
    0.02)
end

-- ============================================
-- move_focused_window_to_display: 把当前聚焦窗口移到另一块屏幕（仿 Rectangle 的 Next / Previous Display）
--
-- 三步：
--   1. 临时浮动 —— 不然 yabai 会把「被外部改了坐标」的受管窗口拉回原位（yabai v7 #2117）
--   2. 只改坐标（hs.window:setTopLeft，走 AX，和 Rectangle 一样），放到目标屏幕中央，【不改大小】
--      ⚠ 不用 yabai --move：yabai 的 AX 引用可能是坏的（Zoom 会议窗口实测 title/frame 全空），
--        --move 静默无效还返回成功
--      → 落到哪个 space 交给 macOS 决定：App 在 Dock 里 Assign To 过某个 Desktop 的，
--        会回到那个 Desktop（实测 iTerm2 → Desktop 5）；没绑定的进目标屏幕当前可见的 space
--   3. 等 DISPLAY_MOVE_SETTLE 秒让 macOS 把窗口归进新 space，再解除临时浮动
--      → 目标 space 是 bsp 的话，yabai 会把它放进那里的平铺
--
-- ⭐ 为什么不用 `yabai -m window --display`：它直接指定「目标屏幕当前可见的 space」，
--    不理会 macOS 的 Desktop 绑定（见 yabai src/message.c COMMAND_WINDOW_DISPLAY）
-- ⭐ 原本就是浮动的窗口（toggle float / manage=off）不碰浮动状态，只挪坐标
-- ⭐ 窗口比目标屏幕大时（BenQ → 内建屏），宽高各自缩到不超过屏幕；放得下就不动大小
-- ⭐ 不聚焦被移走的窗口：它落在目标屏幕不可见的 Desktop 时，聚焦会把那块屏幕切过去
-- ⚠ 异步：返回值只代表「有没有发起」；解除浮动在 timer 里做
--
-- @param direction string  "left" = 上一块屏幕，"right" = 下一块；到头绕回（两块屏时两者等价）
-- @return boolean  是否发起成功
-- @return string?  失败原因
-- 测试:
--   hs -c 'require("utils.window_control").move_focused_window_to_display("right")'
-- ============================================
-- 等 macOS 把窗口归进新 space 的时间（秒）。太短的话解除浮动时 yabai 还以为窗口在原 space，
-- 会把它塞回原来的 bsp
local DISPLAY_MOVE_SETTLE = 0.3
-- ⚠ timer 存在 module 级表里防 GC；busy 防连按（上一次的解除浮动还没做完就再来一次）
local displayMove = { busy = false, timer = nil }

local function moveToDisplay(direction)
    local step = DIRECTIONS[direction]
    if not step then
        return fail(string.format("方向只能是 left 或 right，收到 '%s'", tostring(direction)))
    end

    local focused, focusErr = getFocusedWindow()
    if not focused then return fail(focusErr) end
    local info, infoErr = getWindowInfo(focused.id)
    if not info then return fail(infoErr) end

    local displays, displaysErr = yabai.query("--displays")
    if not displays then return fail("查不到屏幕列表：" .. tostring(displaysErr)) end
    if #displays < 2 then return fail("只有 1 块屏幕，无处可去") end
    table.sort(displays, function(a, b) return a.index < b.index end)

    local curPos
    for i, d in ipairs(displays) do
        if d.index == info.display then curPos = i end
    end
    if not curPos then
        return fail(string.format("窗口所在的屏幕 %s 不在屏幕列表里", tostring(info.display)))
    end
    local target = displays[(curPos - 1 + step) % #displays + 1]

    -- ⭐ 挪坐标 / 读尺寸都走 hs.window（Hammerspoon 自己的 AX），不用 yabai 的 frame / --move：
    --    实测 Zoom 会议窗口在 yabai 里 title=""、frame=0x0（yabai 手里的 AX 引用是坏的），
    --    `--move` 打上去什么都不做却返回成功；hs.window 那边读写都正常
    local win = hs.window.get(info.id)
    if not win then return fail(string.format("Hammerspoon 拿不到窗口 %d", info.id)) end

    -- 目标坐标：不改大小，居中；窗口比屏幕大的那一维贴左 / 贴上，并在下面缩到屏幕大小
    local tf, wf = target.frame, win:frame()
    local tw, th = math.floor(tf.w), math.floor(tf.h)
    local ww, wh = math.floor(wf.w), math.floor(wf.h)
    local w, h = math.min(ww, tw), math.min(wh, th)
    local x = math.floor(tf.x) + math.floor((tw - w) / 2)
    local y = math.floor(tf.y) + math.floor((th - h) / 2)

    local id, appName = info.id, info.app or focused.app or "?"
    local wasFloating = info["is-floating"] == true
    local function restoreFloat()
        if wasFloating then return end
        local ok, err = yabai.command("window", id, "--toggle", "float")
        if not ok then fail(string.format("'%s' 解除临时浮动失败：%s", appName, tostring(err))) end
    end

    -- 1. 临时浮动
    if not wasFloating then
        local ok, err = yabai.command("window", id, "--toggle", "float")
        if not ok then return fail(string.format("'%s' 设为临时浮动失败：%s", appName, tostring(err))) end
    end

    -- 2. 只改坐标；放不下才缩小（先挪过去再缩，缩的时候 macOS 不会按旧屏幕去夹尺寸）
    -- ⚠ App 开着 AXEnhancedUserInterface 时，macOS 会给 AX 改坐标加动画（实测 Zoom / iTerm2 / Chrome 等全开着）。
    --    Rectangle / yabai 都是挪之前临时关掉、挪完再恢复，这里照做
    local appAx = win:application() and hs.axuielement.applicationElement(win:application())
    local enhancedUI = appAx and appAx:attributeValue("AXEnhancedUserInterface") == true
    if enhancedUI then appAx:setAttributeValue("AXEnhancedUserInterface", false) end
    win:setTopLeft({ x = x, y = y })
    if w < ww or h < wh then
        win:setSize({ w = w, h = h })
    end
    if enhancedUI then appAx:setAttributeValue("AXEnhancedUserInterface", true) end
    -- 挪完核对左上角是否真落进目标屏幕：App 不接受坐标时 AX 也不报错，不核对就会假报成功
    local nf = win:frame()
    if not (nf.x >= tf.x and nf.x < tf.x + tf.w and nf.y >= tf.y and nf.y < tf.y + tf.h) then
        restoreFloat()
        return fail(string.format("'%s' 挪不到屏幕 %d（窗口仍在 %d,%d）", appName, target.index, nf.x, nf.y))
    end

    -- 3. 等 macOS 归 space，再解除临时浮动
    displayMove.timer = hs.timer.doAfter(DISPLAY_MOVE_SETTLE, function()
        displayMove.timer = nil
        displayMove.busy = false   -- 先放锁：下面哪步意外抛错也不会把之后的调用全挡死
        restoreFloat()
        -- ⭐ 故意不 --focus 窗口：它可能落在目标屏幕不可见的 Desktop（App 绑定），
        --    聚焦会把那块屏幕切到那个 Desktop，用户不想要
        local after = getWindowInfo(id)
        if after and after.display == info.display then
            fail(string.format("'%s' 没挪走，还在屏幕 %d / space %s", appName, info.display, tostring(after.space)))
            return
        end
        print(string.format("[window_control] ✅ '%s' 已从屏幕 %d / space %d 移到屏幕 %s / space %s",
            appName, info.display, info.space,
            after and tostring(after.display) or "?", after and tostring(after.space) or "?"))
    end)
    return true, nil, true   -- 第 3 个返回值 = 已交给 timer 收尾，busy 由 timer 放
end

function M.move_focused_window_to_display(direction)
    -- ⭐ 连按保护放第一件事，丢弃时不 print / alert（理由同 swap_space_and_app）
    if displayMove.busy then return true end
    if blockedByYabaiRestart() then return true end
    displayMove.busy = true
    local okCall, ok, err, handedOff = pcall(moveToDisplay, direction)
    if not okCall then
        displayMove.busy = false
        return fail("移动窗口到另一块屏幕时出错：" .. tostring(ok))
    end
    if not handedOff then displayMove.busy = false end
    return ok, err
end

return M
