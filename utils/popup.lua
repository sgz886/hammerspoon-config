-- utils/popup.lua
-- 可复用的小弹窗（hs.webview 自绘）：多个选项按钮 / 只显示信息 + 关闭按钮
--
-- 用法：
--   popup.choose("dvvp", {
--     {label = "Phonetool",   onSelect = function() ... end},
--     {label = "Google 搜索", onSelect = function() ... end},
--   })
--   popup.message("UTC 时间", "2026/09/24 05:16:20 UTC")
--
--   -- 网格布局（方块按钮，自己摆位置；比如方向键那样的倒 T 形）
--   popup.show({
--     title = "Yabai", layout = "grid", columns = 3, width = 300,
--     options = {
--       {label = "↑", hint = "上", row = 1, col = 2, key = "w", onSelect = ...},
--       {label = "←", hint = "左", row = 2, col = 1, key = "a", onSelect = ...},
--       {label = "平衡", row = 3, col = 1, colSpan = 3, key = "Enter", onSelect = ...},
--     },
--   })
--
-- 交互：鼠标点按钮；键盘 1..9 选对应选项，Esc 关闭，没选项时 Enter 也关闭
-- ⭐ 不阻塞主线程（不同于 hs.dialog.blockAlert），开着弹窗时 hotkey / ipc / timer 照常工作
--
-- ⭐ 性能（2026-10-05 实测后重写）：
--   · 全程只有【一个】webview，启动时 warmup() 建好并加载页面骨架，之后一直复用（hide / show），
--     每次弹窗只用 evaluateJavaScript 调 render(...) 换内容 —— 不再每次新建 WKWebView + 重新加载页面
--   · JS 渲染完、量好高度后回消息，Lua 这时才摆好 frame 再 show —— 窗口一出现内容就在，不会先白一下
--   · ⚠️ 别用 wv:hswindow() / hs.window:focus() 聚焦弹窗：它走 Accessibility 查询 Hammerspoon【自己】
--     的窗口，而回答这个查询的正是被占着的主线程，实测 80ms ~ 3.1s 不等，整段时间主线程卡死
--     （页面加载回调也跟着被推迟）。hs.focus() 激活 Hammerspoon 只要 1~5ms，show() 本身会让窗口成为 key window

local M = {}

local HANDLER = "popup"   -- JS 侧 window.webkit.messageHandlers.<HANDLER>
local WIDTH = 460           -- 列表布局的默认宽度；spec.width 可覆盖
local TITLEBAR_H = 32       -- titled 窗口标题栏高度（28 实测会差几像素冒出滚动条）
local RENDER_TIMEOUT = 1.5  -- render 后这么久没回 rendered，就认为 webview 坏了，重建

-- 常驻的 webview
local wv, uc = nil, nil
local pageReady = false     -- 页面骨架是否加载完（render 函数可用）
local pendingPayload = nil  -- 页面还没加载完时先存着，loaded 之后补发

-- 当前弹窗：{ seq, options, prevApp, shown }
-- seq 用来丢掉旧弹窗迟到的消息
local current, seq = nil, 0
local renderGuard = nil     -- 存起来防 GC
local closeTimer = nil      -- 标题栏关闭按钮的延后收起，同样存起来防 GC

-- ────────────────────────────────────────────
-- 页面骨架：内容全部由 render(spec) 用 textContent 填，不用拼 HTML，也就不用 escape
-- ────────────────────────────────────────────
local SHELL = [[
<!DOCTYPE html>
<html><head><meta charset="utf-8"><style>
  :root { color-scheme: light dark; }
  html, body { margin: 0; overflow: hidden; }
  body { font: 14px -apple-system, "PingFang SC", sans-serif; -webkit-user-select: none; cursor: default; }
  #root { padding: 16px 18px; }
  h1 { font-size: 17px; margin: 0 0 10px; word-break: break-all; -webkit-user-select: text; }
  .body { font: 15px ui-monospace, Menlo, monospace; margin: 0 0 12px; word-break: break-all;
          white-space: pre-wrap; line-height: 1.6; -webkit-user-select: text; }
  .opt { display: block; width: 100%; text-align: left; margin: 0 0 8px; padding: 9px 12px;
         font-size: 14px; border-radius: 8px; border: 1px solid #8884; background: #8881; }
  .opt:hover { background: #3478f633; }
  .key { display: inline-block; width: 18px; margin-right: 8px; color: #888; font-weight: 600; }
  /* 网格布局：方块按钮 */
  /* ⭐ 格子用固定尺寸，不跟视口宽度走：webview 复用时视口还是上一次的宽度，量出来的尺寸会错 */
  #root.fit { display: inline-block; padding-top: 4px; }   /* 网格上方别留太多空 */
  /* 列表布局的「按内容定宽」：整体跟最宽的那项一样宽，选项按钮都撑满这个宽度；太长的标题在 max-width 处换行 */
  #root.fitlist { display: inline-block; min-width: 160px; max-width: 460px; box-sizing: border-box; }
  .grid { display: grid; gap: 8px; margin: 0 0 2px; }
  .cell { position: relative; width: 100%; height: 64px; border-radius: 12px; border: 1px solid #8884;
          background: #8881; display: flex; flex-direction: column; align-items: center;
          justify-content: center; gap: 2px; padding: 4px; font-size: 26px; line-height: 1;
          transition: background .08s, transform .08s; }
  .cell.wide { height: 44px; flex-direction: row; gap: 8px; font-size: 15px; }
  .cell:hover { background: #3478f633; border-color: #3478f6aa; }
  .cell:active, .cell.flash { background: #3478f666; transform: scale(.96); }
  .cell .hint { font-size: 11px; color: #888; }
  .cell .icon { display: inline-block; }   /* inline-block 才能 transform 旋转 */
  .cell .kbd { position: absolute; top: 4px; right: 6px; font-size: 10px; color: #8888; }
  /* 右上角的小关闭按钮（fixed 贴着视口，不受 #root inline-block 宽度影响） */
  .xclose { position: fixed; top: 6px; right: 6px; width: 18px; height: 18px; padding: 0;
            border: none; border-radius: 50%; background: #ff9f0a; color: #fff;
            font-size: 14px; line-height: 18px; text-align: center; }
  .xclose:hover { background: #ff5f5733; color: #e0443e; }
  .footer { text-align: right; margin-top: 6px; }
  .close { padding: 6px 16px; border-radius: 6px; border: 1px solid #8884; font-size: 13px; }
</style></head><body><div id="root"></div>
<script>
  let cur = { seq: 0, optionCount: 0, keyMap: {} };
  // 键名 → 按钮角标上显示的符号
  const KEY_GLYPH = { ArrowUp: '↑', ArrowDown: '↓', ArrowLeft: '←', ArrowRight: '→',
                      Enter: '⏎', ' ': '␣' };
  function send(msg) { window.webkit.messageHandlers.]] .. HANDLER .. [[.postMessage(msg); }

  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined) e.textContent = text;
    return e;
  }

  function render(spec) {
    // Lua 的空表 hs.json.encode 出来可能是 {}，统一成数组
    const options = Array.isArray(spec.options) ? spec.options : [];
    cur = { seq: spec.seq, optionCount: options.length, keyMap: {} };
    const root = document.getElementById('root');
    root.replaceChildren();
    const fit = spec.layout === 'grid' || !!spec.fitWidth;
    root.className = spec.layout === 'grid' ? 'fit' : (fit ? 'fitlist' : '');
    // ⚠️ 按内容定宽时先把 body 撑得很宽再量：webview 是复用的，视口还是上一个弹窗的宽度，
    //    inline-block 的宽度会被它卡住（比如上一个是很窄的 yabai 面板），量出来就偏窄
    document.body.style.width = fit ? '2000px' : '';
    if (spec.title) root.appendChild(el('h1', null, spec.title));
    if (spec.body) root.appendChild(el('div', 'body', spec.body));
    const pick = (i) => send({ action: 'select', seq: cur.seq, index: i + 1 });

    if (spec.layout === 'grid') {
      const grid = el('div', 'grid');
      grid.style.gridTemplateColumns = 'repeat(' + (spec.columns || 3) + ', ' + (spec.cellSize || 64) + 'px)';
      options.forEach((o, i) => {
        const span = o.colSpan || 1;
        // 默认跨列的是长条（矮、横排），不跨列的是方块；o.wide 可以显式指定
        const wide = (o.wide !== undefined && o.wide !== null) ? o.wide : span > 1;
        const b = el('button', 'cell' + (wide ? ' wide' : ''));
        b.style.height = wide ? '' : (spec.cellHeight || spec.cellSize || 64) + 'px';
        b.id = 'opt' + i;
        if (o.row) b.style.gridRow = String(o.row);
        if (o.col) b.style.gridColumn = o.col + ' / span ' + span;
        if (o.icon) {
          // 单独的图标：可以旋转（比如把 ⇋ 转成斜向）
          const ic = el('span', 'icon', o.icon);
          if (o.iconRotate) ic.style.transform = 'rotate(' + o.iconRotate + 'deg)';
          b.appendChild(ic);
        }
        b.appendChild(el('span', 'label', o.label));
        if (o.hint) b.appendChild(el('span', 'hint', o.hint));
        if (o.key) {
          // 单个字母不分大小写（开着大写锁定 / 按着 Shift 也能触发），角标显示大写
          const k = o.key.length === 1 ? o.key.toLowerCase() : o.key;
          cur.keyMap[k] = i;
          b.appendChild(el('span', 'kbd', KEY_GLYPH[o.key] || o.key.toUpperCase()));
        }
        b.onclick = () => pick(i);
        grid.appendChild(b);
      });
      root.appendChild(grid);
    } else {
      options.forEach((o, i) => {
        const b = el('button', 'opt');
        b.appendChild(el('span', 'key', String(i + 1)));
        b.appendChild(document.createTextNode(o.label));
        b.onclick = () => pick(i);
        root.appendChild(b);
      });
    }
    if (spec.cornerClose) {
      const x = el('button', 'xclose', '✕');
      x.title = '关闭 (Esc)';
      x.onclick = () => send({ action: 'close', seq: cur.seq });
      root.appendChild(x);
    }
    if (!spec.hideClose) {
      const footer = el('div', 'footer');
      const close = el('button', 'close', spec.closeLabel);
      close.onclick = () => send({ action: 'close', seq: cur.seq });
      footer.appendChild(close);
      root.appendChild(footer);
    }
    // ⚠️ 别用 requestAnimationFrame 等排版：窗口隐藏时它不触发（实测要等 show 之后才跑），
    //    而我们正是要先量好高度再 show。读 offsetHeight 会同步强制排版，隐藏时也准
    // 按内容定宽时 root 是 inline-block，offsetWidth 就是内容宽度，Lua 按它定窗口宽
    send({ action: 'rendered', seq: cur.seq, height: root.offsetHeight,
           width: fit ? root.offsetWidth : null });
  }

  document.addEventListener('keydown', (e) => {
    const pressed = e.key.length === 1 ? e.key.toLowerCase() : e.key;
    if (pressed in cur.keyMap) {
      e.preventDefault();
      const i = cur.keyMap[pressed];
      const b = document.getElementById('opt' + i);
      if (b) b.classList.add('flash');   // 键盘触发时也给个按下的反馈
      send({ action: 'select', seq: cur.seq, index: i + 1 }); return;
    }
    // ⚠️ 处理过的键一定要 preventDefault：否则 WKWebView 认为页面没处理，按键沿 responder chain
    //    往上传，没人接就调 NSBeep「嘟」一声（页面里没有输入框，数字键 / Esc 都会这样）
    if (e.key === 'Escape' || (e.key === 'Enter' && cur.optionCount === 0)) {
      e.preventDefault();
      send({ action: 'close', seq: cur.seq }); return;
    }
    const n = parseInt(e.key, 10);
    if (n >= 1 && n <= cur.optionCount) {
      e.preventDefault();
      send({ action: 'select', seq: cur.seq, index: n });
    }
  });

  send({ action: 'loaded' });
</script>
</body></html>]]

-- 弹窗居中在鼠标所在屏
-- @param atMouse boolean  true = 窗口中心对准鼠标（贴边时挤回屏幕内）；false = 鼠标所在屏的中间偏上
local function frameOnMouseScreen(contentHeight, width, atMouse)
  width = width or WIDTH
  local screen = hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  local f = screen:frame()
  local h = contentHeight + TITLEBAR_H
  if not atMouse then
    return {x = f.x + (f.w - width) / 2, y = f.y + (f.h - h) / 2.5, w = width, h = h}
  end
  local m = hs.mouse.absolutePosition()
  -- 以内容区（不含标题栏）的中心对准鼠标
  local x = m.x - width / 2
  local y = m.y - TITLEBAR_H - contentHeight / 2
  x = math.max(f.x, math.min(x, f.x + f.w - width))
  y = math.max(f.y, math.min(y, f.y + f.h - h))
  return {x = x, y = y, w = width, h = h}
end

local function stopRenderGuard()
  if renderGuard then renderGuard:stop(); renderGuard = nil end
end

-- 收起当前弹窗（webview 不销毁，留着下次复用）
-- @param restoreFocus boolean  true = 把焦点还给弹窗前的 App（选了选项时不还，交给选项自己的动作）
local function hideCurrent(restoreFocus)
  local c = current
  if not c then return end
  current = nil
  stopRenderGuard()
  if wv then wv:hide() end
  if restoreFocus and c.shown and c.prevApp then c.prevApp:activate() end
end

local function sendRender(payload)
  if not pageReady then
    pendingPayload = payload
    return
  end
  wv:evaluateJavaScript("render(" .. hs.json.encode(payload) .. ")")
end

local createWebview   -- 前向声明：onMessage 里出错时要重建

local function onMessage(msg)
  local body = msg.body or {}
  local action = body.action

  if action == "loaded" then
    pageReady = true
    if pendingPayload then
      local p = pendingPayload
      pendingPayload = nil
      sendRender(p)
    end
    return
  end

  -- 下面都是针对某一次弹窗的消息，seq 对不上就是旧弹窗迟到的，丢掉
  local c = current
  if not c or body.seq ~= c.seq then return end

  if action == "rendered" then
    stopRenderGuard()
    c.shown = true
    wv:frame(frameOnMouseScreen(body.height or 120, c.width or body.width, c.atMouse))
    wv:show():bringToFront(true)
    -- 把 Hammerspoon 拉到前台，键盘 1/2/Esc 才有效（别用 hswindow():focus()，见文件头）
    hs.focus()
  elseif action == "select" then
    local opt = c.options[body.index]
    hideCurrent(false)
    if opt and opt.onSelect then
      local ok, err = pcall(opt.onSelect)
      if not ok then
        print(string.format("[popup] ❌ 选项「%s」出错: %s", opt.label, err))
        hs.alert.show("❌ 执行失败: " .. tostring(opt.label))
      end
    end
  elseif action == "close" then
    hideCurrent(true)
  end
end

createWebview = function()
  if wv then wv:delete() end
  pageReady = false
  uc = hs.webview.usercontent.new(HANDLER)
  uc:setCallback(onMessage)
  wv = hs.webview.new(frameOnMouseScreen(120), {developerExtrasEnabled = false}, uc)
  -- ⭐ closable：标题栏左上角有红色关闭按钮。deleteOnClose 默认 false，点它只是把窗口收起来，
  --    webview 还在，之后 show() 照样能复用（2026-12-14 实测）。点关闭时走 windowCallback 的 closing，
  --    跟 Esc 一样当成「关闭弹窗」处理
  local masks = hs.webview.windowMasks
  wv:windowCallback(function(action, w)
      -- ⚠️ 挪到下一拍再收：别在 windowShouldClose 的调用栈里切 App 焦点。
      --    实测用 hs.window:close()（AX 关自己的窗口）触发时，回调里 activate 会引出
      --    focusedWindow 的 AX 查询，跟外层还没返回的 AX 调用抢同一把锁，主线程死锁
      if action == "closing" and w == wv then
        closeTimer = hs.timer.doAfter(0, function() closeTimer = nil; hideCurrent(true) end)
      end
    end)
  wv:windowStyle(masks.titled | masks.closable)
    :level(hs.drawing.windowLevels.floating)
    -- ⭐ 跟着当前 Space 走，别被钉在创建时的 Space 上（见 design.md hs.alert 那条坑）
    :behavior(hs.drawing.windowBehaviors.canJoinAllSpaces)
    :allowTextEntry(true)   -- 能成为 key window，才收得到键盘
    :html(SHELL)
end

-- ============================================
-- warmup: 提前建好 webview 并加载骨架（init.lua 启动时调一次）
-- 不调也能用，只是第一次弹窗会慢一点
-- ============================================
function M.warmup()
  if not wv then createWebview() end
end

-- ============================================
-- show: 弹窗核心
-- @param spec table
--   title      string   标题（窗口标题栏 + 正文大字）
--   windowTitle string? 只显示在窗口标题栏的文字（不出现在正文里）；不给就用 title
--   body       string?  正文（等宽字体，可选中复制，支持 \n）
--   options    table?   {{label = string, onSelect = function}, ...}
--                       列表布局：最多 9 个（键盘 1..9）
--                       网格布局额外字段：row / col（从 1 开始）、colSpan、hint（小字说明）、
--                       key（JS 的 KeyboardEvent.key，如 "w" / "ArrowUp" / "Enter"；单个字母不分大小写）
--   layout     string?  "list"（默认，竖排长条）/ "grid"（方块网格）
--   columns    number?  网格列数，默认 3
--   cellSize   number?  网格每一列的宽度（px），默认 64
--   cellHeight number?  方块的高度，默认等于 cellSize（列切得更细、方块跨多列时要单独给）
--   （选项上的 wide = true/false 可覆盖「跨列 = 长条」的默认判断）
--   （选项上的 icon = 图标字符、iconRotate = 旋转角度（度，负数逆时针）：图标放在 label 前面，可单独旋转）
--   width      number?  窗口宽度；列表默认 460，网格默认按内容自动算
--   hideClose  boolean? 不显示底部「关闭」按钮（Esc 照样能关）
--   cornerClose boolean? 在右上角放一个小 ✕ 关闭按钮
--   fitWidth   boolean? 列表布局也按内容定宽（跟最宽的一项一样宽，最宽 460）；网格布局本来就是
--   atMouse    boolean? true = 弹在鼠标位置（窗口中心对准鼠标）；默认弹在鼠标所在屏的中间
--   closeLabel string?  关闭按钮文字，默认 "关闭"
-- ============================================
function M.show(spec)
  -- 换内容前先收起旧的，免得看到旧内容闪一下
  local prevApp = current and current.prevApp or hs.application.frontmostApplication()
  hideCurrent(false)
  M.warmup()

  local options = spec.options or {}
  -- 只把展示用的字段发给 JS（onSelect 留在 Lua 侧）
  local items = {}
  for i, opt in ipairs(options) do
    items[i] = {
      label = tostring(opt.label), hint = opt.hint, key = opt.key,
      row = opt.row, col = opt.col, colSpan = opt.colSpan, wide = opt.wide,
      icon = opt.icon, iconRotate = opt.iconRotate,
    }
  end

  seq = seq + 1
  current = {seq = seq, options = options, prevApp = prevApp, shown = false, width = spec.width,
             atMouse = spec.atMouse}
  local payload = {
    seq = seq,
    title = tostring(spec.title or ""),
    body = spec.body and tostring(spec.body) or nil,
    options = items,
    layout = spec.layout or "list",
    columns = spec.columns,
    cellSize = spec.cellSize,
    cellHeight = spec.cellHeight,
    hideClose = spec.hideClose or false,
    cornerClose = spec.cornerClose or false,
    fitWidth = spec.fitWidth or false,
    closeLabel = spec.closeLabel or "关闭",
  }

  wv:windowTitle(spec.windowTitle or payload.title)
  sendRender(payload)

  -- 兜底：webview 的网页进程可能被系统回收 / 卡死，没回 rendered 就重建一次再发
  local mySeq = seq
  renderGuard = hs.timer.doAfter(RENDER_TIMEOUT, function()
    renderGuard = nil
    if not current or current.seq ~= mySeq or current.shown then return end
    print("[popup] ⚠️ render 超时，重建 webview")
    createWebview()
    sendRender(payload)
  end)
end

-- 语法糖：多选项
function M.choose(title, options)
  M.show({title = title, options = options})
end

-- 语法糖：只显示信息 + 关闭按钮
function M.message(title, body)
  M.show({title = title, body = body})
end

-- 手动关闭（比如外部想撤掉弹窗）
function M.close()
  hideCurrent(true)
end

return M
