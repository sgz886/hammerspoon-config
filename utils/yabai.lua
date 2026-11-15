-- ============================================================
-- utils/yabai.lua
-- yabai CLI 的薄封装：只负责「拼命令 + 跑命令 + 解析 JSON + 报错」，不含任何业务逻辑。
-- ⭐ yabai v7 起不再需要 scripting addition，SIP 开着也能跨 space 移动窗口，
--    比 Hammerspoon 模拟鼠标 + 键盘那套快得多。
--
-- 测试:
--   hs -c 'hs.inspect(require("utils.yabai").query("--spaces", "--display", 1))'
--   hs -c 'require("utils.yabai").command("window", "--space", 5)'
-- ============================================================
local M = {}

-- yabai 可执行文件路径。装在别处的话，require 之后覆盖这个字段即可。
M.binary = "/opt/homebrew/bin/yabai"

-- ──────────── 内部工具 ────────────

-- 把单个参数包成 shell 安全的单引号形式
local function shellQuote(arg)
    return "'" .. (tostring(arg):gsub("'", [['\'']])) .. "'"
end

-- 拼出完整命令：/opt/homebrew/bin/yabai -m <args...>
local function buildCommand(args)
    local parts = { shellQuote(M.binary), "-m" }
    for _, arg in ipairs(args) do
        table.insert(parts, shellQuote(arg))
    end
    return table.concat(parts, " ")
end

-- 跑一条 yabai 命令（同步，单次 ~10ms）
-- @param args table  参数数组
-- @return string?  stdout（成功时）
-- @return string?  错误信息（失败时）
local function run(args)
    if not M.isAvailable() then
        return nil, string.format("找不到 yabai 可执行文件: %s", M.binary)
    end

    -- 第二个参数留空 = 不走登录 shell，省掉几十 ms
    local output, ok = hs.execute(buildCommand(args) .. " 2>&1")
    if not ok then
        return nil, string.format("yabai %s 失败: %s",
            table.concat(args, " "), (output or ""):gsub("%s+$", ""))
    end
    return output
end

-- ──────────── 公开 API ────────────

--- yabai 可执行文件是否存在
-- @return boolean
function M.isAvailable()
    return hs.fs.attributes(M.binary, "mode") == "file"
end

--- 执行 yabai 查询并解析 JSON
-- @param ... 查询参数，如 ("--spaces", "--display", 1)
-- @return table?   解析后的 Lua table
-- @return string?  错误信息
function M.query(...)
    local args = { "query", ... }
    local output, err = run(args)
    if not output then return nil, err end

    local decoded = hs.json.decode(output)
    if not decoded then
        return nil, string.format("yabai %s 的输出不是合法 JSON: %s",
            table.concat(args, " "), output)
    end
    return decoded
end

--- 执行会改状态的 yabai 命令
-- @param ... 命令参数，如 ("window", 1822, "--space", 5)
-- @return boolean  是否成功
-- @return string?  错误信息
function M.command(...)
    local output, err = run({ ... })
    if not output then return false, err end
    return true
end

-- ──────────── 重启 yabai ────────────
-- 正在重启时 = 等待中的回调列表；空闲时 = nil
local restartCallbacks = nil
-- ⚠️ timer 必须存成 module 级变量，不然会被 GC，等待静默失效
local restartTimer = nil

local RESTART_TIMEOUT = 15   -- 等 yabai 重新能响应的上限（秒）
local RESTART_GRACE   = 0.5  -- 重启命令发出后先等一下，免得问到还没退出的旧进程
local RESTART_POLL    = 0.25

--- yabai 是不是正在重启
-- @return boolean
function M.isRestarting()
    return restartCallbacks ~= nil
end

--- 重启 yabai 服务（yabai --restart-service），等它重新能响应查询后回调
-- ⭐ 为什么要重启：比 yabai 先启动的 App（开机登录项），yabai 拿不到它窗口的 AX 引用，
--    挪窗口会报 "could not locate the window to act on!"。重启 yabai 会重新抓一遍窗口，实测能修好。
-- ⭐ 重启期间再调用不会重复重启，只是把回调排进去，一起等这次的结果。
-- ⭐ 异步：命令本身很快，但 yabai 起来要 1~2 秒，这段时间靠 timer 轮询，不阻塞 Hammerspoon。
-- @param onDone function?  onDone(ok, err)：ok = yabai 已重新可用
function M.restartService(onDone)
    if restartCallbacks then
        if onDone then table.insert(restartCallbacks, onDone) end
        return
    end
    restartCallbacks = {}
    if onDone then table.insert(restartCallbacks, onDone) end

    local function finish(ok, err)
        local callbacks = restartCallbacks
        restartCallbacks, restartTimer = nil, nil
        print(ok and "[yabai] ✅ 已重启" or ("[yabai] ❌ 重启失败: " .. tostring(err)))
        for _, cb in ipairs(callbacks) do cb(ok, err) end
    end

    if not M.isAvailable() then
        return finish(false, string.format("找不到 yabai 可执行文件: %s", M.binary))
    end

    print("[yabai] 🔄 重启中（yabai --restart-service）")
    local output, ok = hs.execute(shellQuote(M.binary) .. " --restart-service 2>&1")
    if not ok then
        return finish(false, (output or ""):gsub("%s+$", ""))
    end

    local deadline = hs.timer.secondsSinceEpoch() + RESTART_TIMEOUT
    local function alive() return M.query("--displays") ~= nil end
    restartTimer = hs.timer.doAfter(RESTART_GRACE, function()
        restartTimer = hs.timer.waitUntil(
            function() return alive() or hs.timer.secondsSinceEpoch() > deadline end,
            function()
                if alive() then return finish(true) end
                finish(false, string.format("等了 %d 秒 yabai 还是没响应", RESTART_TIMEOUT))
            end,
            RESTART_POLL)
    end)
end

return M
