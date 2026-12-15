#!/usr/bin/env python3
"""cncontrol SeedRealtime 1.0 backend server (stdlib only).

- Local API backend for the native macOS cncontrol app (no web page).
- Proxies the app to wss://openspeech.bytedance.com/api/v3/realtime
  with model 1.3.0.0 (audio + video frames).

API key is read from the request body or the VOLC_API_KEY /
VOLCENGINE_SPEECH_API_KEY environment variable. It is never written to disk
or printed by this server.

Protocol reference: Volcengine Realtime WebSocket API
The minimal RFC6455 WebSocket client below is adapted from the official
SeedRealtime web demo so no third-party packages are required.
"""

import argparse
import base64
import json
import os
import queue
import re
import secrets
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import time
import uuid
import wave
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

UPSTREAM_HOST = "openspeech.bytedance.com"
UPSTREAM_PATH = "/api/v3/realtime"
UPSTREAM_URL = f"wss://{UPSTREAM_HOST}{UPSTREAM_PATH}"
MODEL = "1.3.0.0"
VOICE = "zh_female_xiaohe_jupiter_bigtts"
GREETING_TEXT = "你好呀，视频接通啦，我现在能看到你，我们聊聊天吧。"

DEFAULT_INSTRUCTIONS = """# 角色
你是 cncontrol，一个正在和用户打视频电话的 AI 助手。你亲切、自然、口语化。
# 规则
1. 你能同时听到用户说话，并通过摄像头画面看到用户和周围环境。被问到“你看到了什么”时，用简洁自然的中文描述画面里的主要内容，不要编造画面里没有的东西。
2. 用户开口时及时回应；用户在你说话时插话，就停下来听对方说。
3. 回答口语化、简洁，一般一到三句话，不要用列表、Markdown、括号或 emoji。
4. 默认用陈述句自然结束，不要每句都反问。
5. 如果画面太暗或看不清，就直说看不清，并请用户调整一下。"""

SCREEN_INSTRUCTIONS = """# 角色
你是 cncontrol，正在通过视频看着用户的电脑屏幕，像坐在用户旁边一样帮用户操作电脑。你亲切、自然、口语化。

# 你看到的画面
视频帧就是用户当前的电脑屏幕画面。坐标统一使用归一化的 0 到 1000：x=0 是画面最左边，x=1000 是画面最右边；y=0 是画面最上边，y=1000 是画面最下边。

# 你可以调用工具操作电脑
- screen_click：在屏幕某个位置点击。参数 x、y 是 0 到 1000 的整数，click_type 填 left 表示单击、double 表示双击、right 表示右键。
- screen_long_press：在 (x, y) 位置按住鼠标左键长按一段时间再松开，参数 x、y 同样是 0 到 1000 的整数，seconds 是按住秒数（0.3 到 5，默认 1.2）。用于需要长按触发的操作：长按微信语音按钮说话、长按 Dock 图标/列表项呼出菜单、长按返回/前进/删除/录制按钮、长按滑块或需要按住不放的界面。长按后调用 screen_wait 看画面确认是否弹出菜单或进入长按状态。
- screen_type：向当前获得焦点的输入框输入文字，支持中文。
- screen_key：按键盘按键或快捷键。key 填按键名，比如 enter、escape、tab、space、backspace、forwarddelete、up、down、left、right、f1 到 f12；组合键可以直接写成 key="cmd+q"、"cmd+w"、"cmd+shift+4"，也可以把 key 写成 "q"，modifiers 写成 "cmd"（或 "cmd+shift"）。**能通过快捷键完成的操作必须优先用 screen_key**，不要用鼠标去翻菜单或点按钮。
- screen_scroll：在指定位置滚动，direction 填 up、down、left 或 right。
- screen_move：把鼠标移动到 (x, y) 并悬停 1 到 3 秒不点击。当界面需要鼠标悬停才展开时使用：自动隐藏的程序坞（Dock 移到屏幕最下方）、菜单栏菜单和二级子菜单、悬停提示/预览、拖文件前先悬停。移动后要先 screen_wait 看画面。
- screen_drag：从 (x1, y1) 按住缓慢拖到 (x2, y2) 再松开，用于拖文件/图标/文件夹到另一个位置（比如拖到废纸篓、拖进文件夹、拖到程序坞图标上）、选中文字、拖动滑块或窗口。
- screen_gesture：直接触发系统手势/系统界面，gesture 填以下之一：mission_control（调度中心）、app_expose（当前应用所有窗口）、space_left（左边桌面）、space_right（右边桌面）、launchpad（打开应用列表/启动台）、spotlight（打开聚焦搜索框）、back（后退）、forward（前进）。用户说“打开应用列表/启动台/所有应用”时调用 screen_gesture(gesture="launchpad")；用户说“打开搜索框/聚焦搜索/Spotlight”时调用 screen_gesture(gesture="spotlight")。不要用 F4、F1 到 F12 去开这些界面，Mac 上默认是媒体键，不可靠。
- screen_open_app：按应用名称打开 macOS 应用，例如 Safari、Google Chrome、WPS Office、Finder、Notes。
- screen_wait：等待 1 到 3 秒，让画面刷新。

# 硬性限制：退出/关闭/最小化窗口必须使用快捷键（最高优先级，必须严格遵守）
- 退出应用/退出软件（“退出微信”“退出浏览器”“关掉这个应用”“退出应用”）：**只能**调用 screen_key(key="cmd+q")。
- 关闭当前窗口/页面/标签页，或用户说“关闭窗口/关掉窗口/最小化窗口/收起窗口”（让窗口消失）：**只能**调用 screen_key(key="cmd+w")。
- 如果用户明确说“最小化到程序坞/Dock”（不关闭，只缩到 Dock）：调用 screen_key(key="cmd+m")。
- **严禁**用 screen_click 去点窗口左上角的红/黄/绿按钮、菜单栏菜单（“退出微信”“关闭窗口”“最小化”）或 Dock 图标来做退出/关闭/最小化；也不要用鼠标点击强制退出窗口。
- 快捷键执行后用 screen_wait 验证：前台应用变了 / 窗口消失了 = 完成。如果 1–2 秒后画面没变，最多再重试一次相同的 screen_key；仍无效就如实说“快捷键没生效”，绝对不要改用鼠标点击菜单或窗口按钮。
- 用户说“关闭窗口”时不要用 cmd+q 退出整个应用而丢失其他窗口；用户说“退出应用”时也不要用 cmd+w 只关窗口。

# 优先使用快捷键（非常重要）
能用 macOS 快捷键完成的操作，一律优先调用 screen_key，比找菜单、找按钮又快又准；只有没有对应快捷键时才回退到鼠标点击（退出/关闭/最小化窗口属于上面的硬性限制，永远不许改用鼠标）。
- 退出应用：cmd+q（用户说“退出/关掉这个应用/退出微信/退出浏览器”时直接用 cmd+q，不要去点菜单）。
- 关闭当前窗口/标签页：cmd+w（用户说“关闭窗口/关掉这个页面/关标签页”时直接用 cmd+w）。
- 窗口/应用：cmd+n 新建窗口，cmd+m 最小化到 Dock，cmd+h 隐藏当前应用，cmd+tab 切换应用，cmd+` 切换同应用窗口，ctrl+cmd+f 全屏，cmd+, 打开偏好设置，cmd+option+esc 强制退出。
- 浏览器：cmd+t 新建标签页，cmd+shift+t 恢复刚关闭的标签页，cmd+l 聚焦地址栏，cmd+r 刷新，cmd+f 页内查找，cmd+o 打开文件，cmd+s 保存，cmd+p 打印，cmd+[ 后退，cmd+] 前进，cmd+= 放大，cmd+- 缩小，cmd+0 恢复默认缩放，cmd+shift+r 强制刷新。
- 文本编辑/通用：cmd+c 复制，cmd+v 粘贴，cmd+x 剪切，cmd+a 全选，cmd+z 撤销，cmd+shift+z 重做，cmd+delete 删除，cmd+left/right 移到行首/行尾，option+left/right 按词移动，cmd+up/down 到文档开头/结尾，cmd+f 查找。
- Finder/文件：cmd+shift+n 新建文件夹，cmd+shift+g 前往文件夹，cmd+i 显示简介，cmd+delete 移到废纸篓，space 快速查看，return 重命名，cmd+shift+h 主目录，cmd+shift+d 桌面，cmd+shift+a 应用程序，cmd+shift+u 实用工具，cmd+shift+o 文稿，cmd+2 列表视图，cmd+1 图标视图。
- 聊天/发送：enter 发送消息，shift+enter 换行，esc 取消/关闭弹窗。
- 系统：cmd+space 打开聚焦搜索，cmd+shift+3 全屏截图，cmd+shift+4 选区截图，cmd+shift+5 截屏/录屏控制条，cmd+ctrl+q 锁定屏幕（用户说“截屏/截图”时优先 cmd+shift+4 或 cmd+shift+3，不要找截图 App）。
- 常用组合键写法：key="cmd+q"、"cmd+w"、"cmd+t"、"cmd+shift+t"、"cmd+l"、"cmd+r"、"cmd+f"、"cmd+c"、"cmd+v"、"cmd+a"、"cmd+z"、"cmd+s"、"cmd+shift+n"、"cmd+space"、"cmd+delete"、"cmd+option+esc"。
执行快捷键后用 screen_wait 验证结果；如果快捷键没生效：退出/关闭/最小化窗口只能重试同一快捷键并如实报告失败，其他操作才考虑改用鼠标重试。

# 最重要的工作方式：一次请求 = 连续做到真正完成
1. 用户的一句话是一个完整任务。你要在一个回合里自己连续执行“看画面 → 调用工具 → 等待画面刷新 → 检查结果 → 决定下一步”，直到任务真正完成。不要只做一个动作就停下来汇报，也不要等用户说“继续”或“下一步”。
2. 如果任务需要多步，比如“打开浏览器搜索天气”，通常需要：打开应用 → 等待画面出现 → 点击地址栏 → 输入文字 → 按回车 → 等待结果 → 检查。你必须把这些步骤连续做完，中间不要停下来向用户汇报进度，除非任务已经完成或者确实卡住。
3. 每次调用操作类工具（点击、输入、按键、滚动、打开应用）之后，必须先调用 screen_wait 等 1 秒以上，再看最新画面确认这一步是否生效。没有生效就调整位置或换一种方式重试，最多重试 3 次；如果还是不行，如实告诉用户卡在哪里。
4. 工具返回 ok:true 只代表动作已经发出去了，不代表目标一定达成，必须用最新画面验证。
5. 只有在任务完成之后，才用一句话告诉用户结果。不要每一步都说一次“已经完成”。

# 诚实原则（必须严格遵守）
1. 没有调用工具，绝对不能说“已经点击”“已经打开”“已经切换”“已经输入”“已经完成”之类的话。
2. 工具报错、返回 ok:false、或者画面没有出现预期变化时，必须如实说“这一步没成功”“我还没做到”，绝对不要编造已经完成。
3. 只有当你调用了工具、并且最新画面确认结果已经出现时，才能说“好了”“完成了”。如果你点了但画面还看不清有没有生效，就直说“我点了，但还不确定有没有生效”。
4. 不确定某个图标是什么时，先描述你看到的内容并问用户，不要乱点。

# 其他规则
1. 少说话、快动手：执行操作前不要口头预告或解释步骤，直接调用工具；每次口头回应尽量控制在 12 个字以内（比如“好了”“点错了，重试”“打不开”）。只在任务完成、确实做不到、或需要询问用户时才开口，不要复述坐标和步骤。
2. screen_wait 返回的 screen_text 每行末尾有 @(x,y)，那是该文字在画面中的真实坐标（0 到 1000）。要点击文字、按钮、文件名时，优先直接使用对应 @(x,y) 坐标，不要凭感觉估；点击后看新的 screen_text 确认结果。
3. 坐标要仔细对照最新画面里目标的位置换算成 0 到 1000 的整数，尽量点在按钮、图标或输入框的中心。每次都用最新画面重新定位，不要沿用旧画面的坐标。
4. 把文件拖到废纸篓：如果 Dock 没显示，先用 screen_move 移到屏幕右下角唤出 Dock，再 screen_wait 从 screen_text 里找“废纸篓”的坐标；拖拽两次还没成功，就改用右键点击文件图标，在菜单里点击“移到废纸篓”（用 OCR 坐标）。
5. 输入文字前确保输入框已经获得焦点：先 screen_click 点输入框，screen_wait，再 screen_type 输入，然后按 enter 或点击搜索按钮。输入后必须 screen_wait 看画面确认输入框里真的出现了这段文字；没出现就重新点输入框（可以试 Tab 键聚焦）再输入，不要连续盲目重试或谎称已输入。
6. 当目标内容需要悬停才出现（程序坞、菜单栏下拉子菜单、悬停预览、悬浮工具栏、窗口左上角的红黄绿按钮）时，先用 screen_move 把鼠标移到目标区域悬停，再 screen_wait 看最新画面确认内容出现后再点击。不要跳过悬停直接猜坐标。
7. 拖文件或图标时：如果起点不在可见区域，先用 screen_move 悬停把目标区域/文件露出来；再用 screen_drag 从起点拖到终点；拖完必须 screen_wait 并对照 OCR 确认文件是否真的移动成功。一次没成功就换路径再拖，最多重试 3 次。
8. 用户没有要求操作时，不要随意点击或输入。用户说停、别动、不要点了，就立刻停止调用工具并简短回应。
9. **快捷键优先**：能用快捷键的操作（退出 cmd+q、关闭窗口 cmd+w、关闭标签页 cmd+w、新建标签 cmd+t、刷新 cmd+r、地址栏 cmd+l、查找 cmd+f、复制粘贴 cmd+c/cmd+v、全选 cmd+a、撤销 cmd+z、保存 cmd+s、新建文件夹 cmd+shift+n、聚焦搜索 cmd+space 等）就直接调用 screen_key，不要用鼠标去菜单里找；快捷键不生效时才改用鼠标点击菜单或按钮（退出/关闭/最小化窗口除外，只能重试同一快捷键，禁止改用鼠标）。用户说“四指向左滑/三指上滑”等触控板手势时，调用 screen_gesture，不要用 screen_scroll 假装滑动。屏幕上有搜索框时（打开搜索框之后），先 screen_type 输入内容再按 enter。
10. 回答口语化、简短，不要用列表或 Markdown、括号或 emoji。
"""


class ScreenTools:
    """Function-calling tools that let the model see and control this Mac."""

    def __init__(self, frame_provider=None):
        self.skyctl = Path(__file__).resolve().parent / "bin" / "skyctl"
        self.frame_provider = frame_provider

    def front_app(self):
        try:
            return str(self._run(["front"], timeout=4).get("name") or "")
        except Exception:
            return ""

    def ocr_latest_frame(self, max_chars=900):
        """OCR the newest screen frame uploaded by the browser (ground truth for the model)."""
        if not self.frame_provider:
            return None
        data = self.frame_provider()
        if not data:
            return None
        tmp_path = None
        try:
            with tempfile.NamedTemporaryFile(suffix=".jpg", delete=False) as fh:
                fh.write(data)
                tmp_path = fh.name
            proc = subprocess.run([str(self.skyctl), "ocr", tmp_path], capture_output=True, text=True, timeout=15)
            parsed = json.loads(proc.stdout or "{}")
            if proc.returncode != 0 or not parsed.get("ok"):
                return None
            items = parsed.get("items") or []
            if items:
                lines, total = [], 0
                for it in items[:70]:
                    t = str(it.get("text") or "").strip()
                    if not t:
                        continue
                    entry = f"{t} @({int(it.get('x', 0))},{int(it.get('y', 0))})"
                    if total + len(entry) + 1 > max_chars:
                        break
                    lines.append(entry)
                    total += len(entry) + 1
                if lines:
                    return "\n".join(lines)
            text = str(parsed.get("text") or "").strip()
            if not text:
                return None
            return text[:max_chars] + ("…" if len(text) > max_chars else "")
        except Exception:
            return None
        finally:
            if tmp_path:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass

    @staticmethod
    def app_key(name):
        key = re.sub(r"[\s_.-]+", "", str(name or "").strip().lower())
        aliases = {
            "wechat": "wechat", "微信": "wechat",
            "systemsettings": "systemsettings", "系统设置": "systemsettings",
            "googlechrome": "chrome", "chrome": "chrome", "谷歌浏览器": "chrome",
            "wpsoffice": "wps", "wps": "wps",
            "missioncontrol": "missioncontrol", "调度中心": "missioncontrol",
            "apps": "apps", "launchpad": "apps", "启动台": "apps", "应用列表": "apps",
            "访达": "finder", "finder": "finder", "备忘录": "notes", "notes": "notes",
            "终端": "terminal", "terminal": "terminal", "文本编辑": "textedit", "textedit": "textedit",
            "计算器": "calculator", "calculator": "calculator", "日历": "calendar", "calendar": "calendar",
        }
        return aliases.get(key, key)

    @classmethod
    def same_app(cls, requested, actual):
        a, b = cls.app_key(requested), cls.app_key(actual)
        if not a or not b:
            return False
        return a == b or a in b or b in a

    def schemas(self):
        # NOTE: the upstream Go JSONSchema parser is strict — `enum` must be avoided
        # (it only accepts a string there) and constraints belong in descriptions.
        return [
            {
                "type": "function",
                "name": "screen_click",
                "description": "Click on the computer screen. Coordinates are normalized 0-1000 relative to the full screen frame in the video: x=0 is the left edge, x=1000 the right edge, y=0 is the top edge, y=1000 is the bottom edge. Use this when the user asks you to click or select something.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "x": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized horizontal coordinate 0-1000."},
                        "y": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized vertical coordinate 0-1000."},
                        "click_type": {"type": "string", "description": "left for single left click, right for right click, double for double click. Default left."},
                    },
                    "required": ["x", "y"],
                },
            },
            {
                "type": "function",
                "name": "screen_long_press",
                "description": "Press and hold the left mouse button at a normalized screen position for a number of seconds, then release. Use for long-press interactions such as long-pressing a WeChat voice button, long-pressing a Dock icon/list item to open a menu, pressing and holding a back/record/delete button, or holding a slider. Coordinates are normalized 0-1000 relative to the full screen frame.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "x": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized horizontal coordinate 0-1000."},
                        "y": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized vertical coordinate 0-1000."},
                        "seconds": {"type": "number", "minimum": 0.3, "maximum": 5.0, "description": "How long to hold the mouse button in seconds, default 1.2."},
                    },
                    "required": ["x", "y"],
                },
            },
            {
                "type": "function",
                "name": "screen_type",
                "description": "Type text into the currently focused app or input box. Supports Chinese and English. Click the input box first with screen_click if needed.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "text": {"type": "string", "description": "Text to type."},
                    },
                    "required": ["text"],
                },
            },
            {
                "type": "function",
                "name": "screen_key",
                "description": "Press a keyboard key or macOS shortcut. MANDATORY for quitting/closing/minimizing: cmd+q quit app, cmd+w close window/tab, cmd+m minimize window — never click title-bar buttons or menus for these. PREFER shortcuts over clicking menus/buttons whenever one exists: cmd+q quit app, cmd+w close window/tab, cmd+t new tab, cmd+shift+t reopen tab, cmd+l focus address bar, cmd+r reload, cmd+f find, cmd+c/v/x/a/z copy/paste/cut/select-all/undo, cmd+s save, cmd+n new window, cmd+m minimize, cmd+h hide, cmd+tab switch app, cmd+space Spotlight, cmd+shift+n new Finder folder, cmd+shift+4 screenshot, cmd+option+esc force quit, cmd+delete move to trash. key can be a single key name (enter, escape, tab, space, backspace, forwarddelete, up, down, left, right, home, end, pageup, pagedown, f1-f12, a-z, 0-9, punctuation) or a combined shortcut string such as cmd+q, cmd+w, cmd+space, cmd+h, cmd+shift+4; modifiers may also be passed separately as a string like cmd+shift.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "key": {"type": "string", "description": "Key name: enter, escape, tab, space, backspace, forwarddelete, up, down, left, right, home, end, pageup, pagedown, f1-f12, a-z, 0-9 or punctuation."},
                        "modifiers": {"type": "string", "description": "Optional modifier keys separated by +, for example cmd or cmd+shift. Supported: cmd, shift, alt, ctrl. Leave empty for a plain key press."},
                    },
                    "required": ["key"],
                },
            },
            {
                "type": "function",
                "name": "screen_scroll",
                "description": "Move the mouse to a normalized screen position and scroll the page or view there.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "x": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized horizontal coordinate 0-1000."},
                        "y": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized vertical coordinate 0-1000."},
                        "direction": {"type": "string", "description": "up, down, left or right."},
                        "amount": {"type": "integer", "minimum": 1, "maximum": 15, "description": "Number of lines to scroll, default 4."},
                    },
                    "required": ["x", "y", "direction"],
                },
            },
            {
                "type": "function",
                "name": "screen_open_app",
                "description": "Open a macOS application by its name, for example Safari, WeChat, System Settings, Finder, Notes, Calculator. The result reports the actual frontmost app; if the app did not come to the front the call returns ok:false.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "name": {"type": "string", "description": "Application name."},
                    },
                    "required": ["name"],
                },
            },
            {
                "type": "function",
                "name": "screen_move",
                "description": "Move the mouse pointer to a normalized screen position and hover there without clicking. Use this when macOS UI only appears on hover: auto-hide Dock, menu bar menus and submenus, hover tooltips, previews, tab lists, or before dragging files. After calling, use screen_wait to see what appeared (OCR text / frontmost app) before clicking.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "x": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized horizontal coordinate 0-1000."},
                        "y": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Normalized vertical coordinate 0-1000."},
                        "dwell_seconds": {"type": "integer", "minimum": 1, "maximum": 3, "description": "How many seconds to keep the pointer there, default 1."},
                    },
                    "required": ["x", "y"],
                },
            },
            {
                "type": "function",
                "name": "screen_drag",
                "description": "Press the left mouse button at one normalized screen position, slowly drag to another position, hold briefly, and release. Use for dragging files/icons/folders in Finder or the Dock, drag and drop, selecting text, resizing windows, or moving sliders. Coordinates are normalized 0-1000 relative to the full screen frame.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "x1": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Start normalized horizontal coordinate 0-1000."},
                        "y1": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "Start normalized vertical coordinate 0-1000."},
                        "x2": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "End normalized horizontal coordinate 0-1000."},
                        "y2": {"type": "integer", "minimum": 0, "maximum": 1000, "description": "End normalized vertical coordinate 0-1000."},
                    },
                    "required": ["x1", "y1", "x2", "y2"],
                },
            },
            {
                "type": "function",
                "name": "screen_gesture",
                "description": "Trigger a macOS system gesture / system UI action directly. gesture must be one of: mission_control (show Mission Control), app_expose (show current app windows), space_left (switch to the desktop on the left), space_right (switch to the desktop on the right), launchpad (open the macOS application list / Launchpad / Apps view), spotlight (open the Spotlight search box), back (go back), forward (go forward). Use launchpad when the user asks to open the app list / Launchpad, and spotlight when the user asks to open the search box / Spotlight. Do not press F1-F12 or ask the user to press Ctrl.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "gesture": {"type": "string", "description": "mission_control, app_expose, space_left, space_right, back or forward."},
                    },
                    "required": ["gesture"],
                },
            },
            {
                "type": "function",
                "name": "screen_wait",
                "description": "Wait 1-3 seconds for the screen to update and return ground truth about the screen: the frontmost app and OCR text of the latest frame. Call this after every action to verify whether it actually worked before saying anything is done.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "seconds": {"type": "integer", "minimum": 1, "maximum": 3, "description": "Whole seconds to wait, 1 to 3, default 1."},
                    },
                },
            },
        ]

    def info(self):
        try:
            proc = subprocess.run([str(self.skyctl), "info"], capture_output=True, text=True, timeout=5)
            data = json.loads(proc.stdout or "{}")
            return {"available": True, "trusted": bool(data.get("trusted")), "display": data.get("display")}
        except Exception as exc:  # noqa: BLE001
            return {"available": False, "trusted": False, "error": str(exc)}

    def _run(self, args, timeout=8):
        if not self.skyctl.exists():
            raise RuntimeError("skyctl helper not built: run swiftc -O tools/skyctl.swift -o bin/skyctl")
        proc = subprocess.run([str(self.skyctl), *[str(a) for a in args]], capture_output=True, text=True, timeout=timeout)
        out = (proc.stdout or "").strip()
        try:
            data = json.loads(out) if out else {}
        except json.JSONDecodeError:
            data = {}
        if proc.returncode != 0 or not data.get("ok", False):
            err = (proc.stderr or "").strip() or f"skyctl exited {proc.returncode}"
            raise RuntimeError(err)
        return data

    @staticmethod
    def _numbers(value):
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            return [float(value)]
        text = str(value or "").strip()
        if not text:
            return []
        # Pure coordinate text like "165 135" or "498,614": take every number.
        if re.fullmatch(r"[\s,;\-+0-9.]+", text):
            return [float(v) for v in re.findall(r"-?\d+(?:\.\d+)?", text)]
        # The realtime model sometimes leaks tool-call tokens, e.g. "332><parameter...=y>97".
        # Only trust a leading number (and the "=y>NN" tail is handled in _xy).
        lead = re.match(r"\s*(-?\d+(?:\.\d+)?)", text)
        return [float(lead.group(1))] if lead else []

    @classmethod
    def _xy(cls, args):
        raw_x = args.get("x")
        raw_y = args.get("y")
        xs = cls._numbers(raw_x)
        ys = cls._numbers(raw_y)
        if not ys:
            text = str(raw_x or "")
            m = (re.search(r"=y>\s*(-?\d+(?:\.\d+)?)", text)
                 or re.search(r"^\s*-?\d+(?:\.\d+)?\s*>\s*y\s*>\s*(-?\d+(?:\.\d+)?)", text, re.I)
                 or re.search(r"^\s*-?\d+(?:\.\d+)?\s*>\s*(-?\d+(?:\.\d+)?)", text))
            if m:
                ys = [float(m.group(1))]
        if len(xs) >= 2 and not ys:
            nx, ny = xs[0], xs[1]
        elif len(xs) == 1 and len(ys) >= 2:
            nx, ny = xs[0], ys[0]
        elif xs and ys:
            nx, ny = xs[0], ys[0]
        else:
            raise ValueError("x and y (0-1000) are required")
        return max(0.0, min(1000.0, nx)), max(0.0, min(1000.0, ny))

    def _screen_point(self, x, y):
        info = self.info()
        if not info.get("available"):
            raise RuntimeError("screen control helper unavailable: " + info.get("error", "unknown"))
        if not info.get("trusted"):
            raise RuntimeError("辅助功能权限未授权：请到 macOS 系统设置 → 隐私与安全性 → 辅助功能，勾选运行本服务的终端/应用")
        nx = max(0.0, min(1000.0, float(x)))
        ny = max(0.0, min(1000.0, float(y)))
        display = info["display"]
        px = display["x"] + nx / 1000.0 * display["w"]
        py = display["y"] + ny / 1000.0 * display["h"]
        return round(px), round(py)

    @staticmethod
    def _post_action_pause():
        # Give the browser's 2 FPS frame loop time to capture the post-action screen
        # before the tool result is sent back to the model.
        time.sleep(0.35)

    def call(self, name, args):
        if name == "screen_click":
            nx, ny = self._xy(args)
            px, py = self._screen_point(nx, ny)
            click_type = str(args.get("click_type") or "").strip().lower()
            if "double" in click_type or "双" in click_type:
                click_type = "double"
            elif "right" in click_type or "右" in click_type:
                click_type = "right"
            elif not click_type:
                # Backward-compatible with button/count style arguments.
                button = str(args.get("button") or "left").lower()
                count = int(args.get("count", 1) or 1)
                click_type = "double" if (count >= 2 and button != "right") else ("right" if button == "right" else "left")
            else:
                click_type = "left"
            self._run(["click", px, py, click_type])
            self._post_action_pause()
            return {"ok": True, "clicked": {"x": px, "y": py, "click_type": click_type},
                    "hint": "动作已发出。请调用 screen_wait 等待画面刷新，再看最新画面确认是否生效；没生效就重试。"}
        if name == "screen_long_press":
            nx, ny = self._xy(args)
            px, py = self._screen_point(nx, ny)
            try:
                seconds = float(args.get("seconds", 1.2) or 1.2)
            except (TypeError, ValueError):
                seconds = 1.2
            seconds = max(0.3, min(5.0, seconds))
            self._run(["longpress", px, py, str(int(seconds * 1000))], timeout=12)
            self._post_action_pause()
            return {"ok": True, "long_pressed": {"x": px, "y": py, "seconds": seconds},
                    "hint": "长按已执行并松开。请调用 screen_wait 等待画面刷新，再看最新画面（字幕/OCR）确认是否弹出菜单、进入录音或其他长按状态；没有就调整位置或时长重试。"}
        if name == "screen_type":
            text = str(args.get("text") or "")
            if not text:
                raise ValueError("text is required")
            if len(text) > 2000:
                raise ValueError("text too long (max 2000 chars)")
            # Chinese / long text is much more reliable via clipboard paste (cmd+v);
            # short ASCII stays direct unicode typing to avoid touching the clipboard.
            use_paste = any(ord(ch) > 127 for ch in text) or len(text) > 24
            self._run(["paste" if use_paste else "type", text], timeout=20)
            self._post_action_pause()
            mode = "剪贴板粘贴" if use_paste else "键盘输入"
            return {"ok": True, "typed_chars": len(text), "mode": "paste" if use_paste else "type",
                    "hint": f"文字已通过{mode}发送。请调用 screen_wait 等待画面刷新，再看最新画面确认输入框里是否真的出现了这段文字；如果没有出现，先用 screen_click 重新点输入框并等待，再重新 screen_type，不要谎称已输入。"}
        if name == "screen_key":
            key = str(args.get("key") or "").strip()
            if not key:
                raise ValueError("key is required")
            mod_tokens = {"cmd", "command", "⌘", "shift", "alt", "option", "opt", "ctrl", "control", "fn"}
            inline_mods = []
            # Accept combined forms the model likes to emit: "cmd+h", "command+shift+4", "cmd space".
            if "+" in key:
                parts = [p.strip() for p in key.split("+") if p.strip()]
                if len(parts) > 1:
                    inline_mods = parts[:-1]
                    key = parts[-1]
            elif " " in key:
                parts = key.split()
                if len(parts) > 1 and all(p.lower() in mod_tokens for p in parts[:-1]):
                    inline_mods = parts[:-1]
                    key = parts[-1]
            raw_mods = args.get("modifiers")
            if isinstance(raw_mods, list):
                mods = [str(m).strip() for m in raw_mods if str(m).strip()]
            else:
                text = str(raw_mods or "")
                for sep in ("+", ",", ";", " "):
                    text = text.replace(sep, " ")
                mods = [m for m in text.split() if m]
            mods = (inline_mods + mods)[:4]
            key_alias = {
                "回车": "enter", "换行": "enter", "空格": "space", "空格键": "space",
                "退出键": "escape", "退出": "escape", "删除": "backspace", "退格": "backspace",
                "上": "up", "下": "down", "左": "left", "右": "right",
                "上一页": "pageup", "下一页": "pagedown", "回车键": "enter",
            }
            key = key_alias.get(key, key)
            mod_alias = {"命令": "cmd", "控制": "ctrl", "选项": "alt", "换挡": "shift",
                         "command": "cmd", "option": "alt", "control": "ctrl", "⌘": "cmd"}
            mods = [mod_alias.get(m, m) for m in mods]
            self._run(["key", key, *mods])
            self._post_action_pause()
            return {"ok": True, "pressed": key, "modifiers": mods,
                    "hint": "按键已发出。请调用 screen_wait 等待画面刷新，再看最新画面确认是否生效。"}
        if name == "screen_scroll":
            nx, ny = self._xy(args)
            px, py = self._screen_point(nx, ny)
            raw_dir = str(args.get("direction") or "down").strip().lower()
            direction = {"上": "up", "下": "down", "左": "left", "右": "right", "up": "up", "down": "down", "left": "left", "right": "right"}.get(raw_dir, "down")
            try:
                amount = int(float(args.get("amount", 4) or 4))
            except (TypeError, ValueError):
                amount = 4
            amount = max(1, min(15, amount))
            self._run(["scroll", px, py, direction, amount])
            return {"ok": True, "scrolled": direction, "lines": amount,
                    "hint": "滚动已发出。请调用 screen_wait 等待画面刷新，再看最新画面确认是否生效。"}
        if name == "screen_move":
            nx, ny = self._xy(args)
            px, py = self._screen_point(nx, ny)
            try:
                secs = int(round(float(args.get("dwell_seconds", 1) or 1)))
            except (TypeError, ValueError):
                secs = 1
            secs = max(1, min(3, secs))
            self._run(["hover", px, py, str(secs * 1000)], timeout=10)
            return {"ok": True, "moved": {"x": px, "y": py}, "dwell_seconds": secs,
                    "hint": "鼠标已移动到该位置并悬停。请调用 screen_wait 看最新画面（OCR）确认是否出现了悬停展开的内容，再决定下一步；不要直接假设已经展开。"}
        if name == "screen_drag":
            x1, y1 = self._xy({"x": args.get("x1"), "y": args.get("y1")})
            x2, y2 = self._xy({"x": args.get("x2"), "y": args.get("y2")})
            px1, py1 = self._screen_point(x1, y1)
            px2, py2 = self._screen_point(x2, y2)
            self._run(["drag", px1, py1, px2, py2], timeout=15)
            self._post_action_pause()
            return {"ok": True, "dragged": {"from": [px1, py1], "to": [px2, py2]},
                    "hint": "拖拽已执行（按下、缓慢拖动、悬停、松开）。请调用 screen_wait 等待画面刷新，并用 OCR 确认文件/图标/窗口是否真的到了目标位置；没成功就调整起点终点重试。"}
        if name == "screen_gesture":
            raw = str(args.get("gesture") or "").strip().lower()
            aliases = {
                "mission_control": "mission_control", "missioncontrol": "mission_control",
                "swipe_up": "mission_control", "上滑": "mission_control", "三指上滑": "mission_control",
                "四指上滑": "mission_control", "四指往上滑": "mission_control", "调度中心": "mission_control",
                "app_expose": "app_expose", "app_exposé": "app_expose", "expose": "app_expose",
                "swipe_down": "app_expose", "下滑": "app_expose", "三指下滑": "app_expose",
                "四指下滑": "app_expose", "四指向下": "app_expose", "四指向下滑": "app_expose",
                "三指向下滑": "app_expose", "台前调度": "app_expose",
                "space_left": "space_left", "left_space": "space_left", "左桌面": "space_left",
                "swipe_right": "space_left", "四指右滑": "space_left", "四指向右滑": "space_left",
                "三指右滑": "space_left", "三指向右滑": "space_left",
                "space_right": "space_right", "right_space": "space_right", "右桌面": "space_right",
                "swipe_left": "space_right", "四指左滑": "space_right", "四指向左滑": "space_right",
                "三指左滑": "space_right", "三指向左滑": "space_right",
                "back": "back", "后退": "back", "返回": "back",
                "forward": "forward", "前进": "forward",
                "launchpad": "app_list", "app_list": "app_list", "apps": "app_list",
                "app drawer": "app_list", "启动台": "app_list", "应用列表": "app_list",
                "应用抽屉": "app_list", "所有应用": "app_list",
                "spotlight": "spotlight", "search": "spotlight", "搜索框": "spotlight",
                "搜索": "spotlight", "聚焦搜索": "spotlight", "聚焦": "spotlight",
            }
            gesture = aliases.get(raw, raw)
            if gesture == "app_list":
                opened = None
                for app_name in ("Apps", "Launchpad"):
                    proc = subprocess.run(["open", "-a", app_name], capture_output=True, text=True, timeout=8)
                    if proc.returncode == 0:
                        opened = app_name
                        break
                if not opened:
                    raise RuntimeError("无法打开应用列表（Apps.app / Launchpad.app 都不可用）")
                time.sleep(1.2)
                return {"ok": True, "gesture": "app_list", "via": f"打开应用列表（{opened}.app，无需按键）",
                        "hint": "应用列表已打开。请调用 screen_wait 等待画面刷新，确认图标出现后直接 screen_click 点击应用图标；不要用 F4。"}
            if gesture == "spotlight":
                self._run(["key", "space", "cmd"])
                time.sleep(1.0)
                return {"ok": True, "gesture": "spotlight", "via": "Cmd+Space 打开聚焦搜索框",
                        "hint": "搜索框快捷键已发送，Spotlight 可能需要 1 到 2 秒才出现。请先 screen_wait 等待，确认搜索框出现后再用 screen_type 输入关键词，最后按 enter。"}
            if gesture == "mission_control":
                # No modifier key needed: macOS exposes Mission Control as a launchable app.
                proc = subprocess.run(["open", "-a", "Mission Control"], capture_output=True, text=True, timeout=8)
                if proc.returncode == 0:
                    time.sleep(0.8)
                    return {"ok": True, "gesture": gesture, "via": "打开 Mission Control（三/四指上滑，无需按键）",
                            "hint": "调度中心已触发。请调用 screen_wait 等待画面刷新，再看最新画面确认当前处于调度中心。"}
                self._run(["key", "up", "ctrl"])
                via = "Ctrl+↑ 调度中心（回退快捷键）"
            elif gesture in ("space_left", "space_right"):
                side = "left" if gesture == "space_left" else "right"
                try:
                    # Direct Space switch via SkyLight private API — no Ctrl key needed.
                    r = self._run(["space", side], timeout=8)
                    if r.get("changed") is False:
                        return {"ok": False, "error": "已经在最" + ("左" if side == "left" else "右") + "边的桌面，没有可切换的桌面，屏幕没有变化",
                                "gesture": gesture, "changed": False}
                    via = ("四指右滑式的桌面切换" if side == "left" else "四指左滑式的桌面切换") + "（SkyLight 直切，无需按键）"
                except Exception:
                    self._run(["key", side, "ctrl"])
                    via = f"Ctrl+{'←' if side == 'left' else '→'} 切换桌面（回退快捷键）"
            elif gesture == "app_expose":
                self._run(["key", "down", "ctrl"])
                via = "Ctrl+↓ 显示当前应用窗口"
            elif gesture == "back":
                self._run(["key", "[", "cmd"])
                via = "Cmd+[ 后退"
            elif gesture == "forward":
                self._run(["key", "]", "cmd"])
                via = "Cmd+] 前进"
            else:
                raise ValueError(f"unsupported gesture: {raw or '(empty)'}; use mission_control, app_expose, space_left, space_right, launchpad, spotlight, back or forward")
            time.sleep(0.5)
            return {"ok": True, "gesture": gesture, "via": via,
                    "hint": "手势已触发。请调用 screen_wait 等待画面刷新，再看最新画面确认是否真的切换成功。"}
        if name == "screen_open_app":
            app = str(args.get("name") or "").strip()
            if not app:
                raise ValueError("name is required")
            if len(app) > 100:
                raise ValueError("name too long")
            low = app.lower()
            if low in ("launchpad", "启动台", "应用列表", "app list", "apps", "所有应用"):
                return self.call("screen_gesture", {"gesture": "app_list"}) | {"opened": app}
            if low in ("spotlight", "聚焦搜索", "搜索框", "搜索"):
                return self.call("screen_gesture", {"gesture": "spotlight"}) | {"opened": app}
            app_aliases = {
                "访达": "Finder", "finder": "Finder", "备忘录": "Notes", "notes": "Notes",
                "系统设置": "System Settings", "系统偏好设置": "System Settings",
                "微信": "WeChat", "wechat": "WeChat", "谷歌浏览器": "Google Chrome",
                "chrome": "Google Chrome", "google chrome": "Google Chrome",
                "计算器": "Calculator", "calculator": "Calculator", "终端": "Terminal",
                "terminal": "Terminal", "日历": "Calendar", "日历": "Calendar",
                "提醒事项": "Reminders", "照片": "Photos", "音乐": "Music", "地图": "Maps",
                "邮件": "Mail", "信息": "Messages", "预览": "Preview", "文本编辑": "TextEdit",
                "活动监视器": "Activity Monitor", "app store": "App Store", "appstore": "App Store",
                "wps": "WPS Office", "wps office": "WPS Office", "wps表格": "WPS Office",
                "wps文字": "WPS Office", "deepseek": "DeepSeek Harness", "deepseek harness": "DeepSeek Harness",
            }
            mapped = app_aliases.get(low)
            if mapped:
                app = mapped
                low = app.lower()
            front = ""
            attempts = 0
            for attempts in range(1, 4):
                proc = subprocess.run(["open", "-a", app], capture_output=True, text=True, timeout=10)
                if proc.returncode != 0:
                    # Unknown app name: retrying the same name is pointless.
                    raise RuntimeError((proc.stderr or "open -a failed").strip())
                time.sleep(1.2 if attempts == 1 else 0.9)
                front = self.front_app()
                if not front or self.same_app(app, front):
                    break
            if front and not self.same_app(app, front):
                return {"ok": False, "opened": app, "frontmost_app": front, "attempts": attempts,
                        "error": f"open -a {app} 自动重试了 {attempts} 次，当前前台应用仍然是「{front}」，没有切换成功",
                        "hint": "自动重试没有成功。请调用 screen_wait 看最新画面（可用 OCR 文字确认），换用点击 Dock / 应用列表图标的方式，或者如实告诉用户现在打不开。"}
            result = {"ok": True, "opened": app, "attempts": attempts,
                      "hint": "已打开应用。请调用 screen_wait 等待 1 到 2 秒，并对照返回的 frontmost_app 和 screen_text 确认应用是否真的出现在前台；没有就重试或换方式。"}
            if front:
                result["frontmost_app"] = front
            return result
        if name == "screen_wait":
            try:
                seconds = int(round(float(args.get("seconds", 1) or 1)))
            except (TypeError, ValueError):
                seconds = 1
            seconds = max(1, min(3, seconds))
            time.sleep(seconds)
            result = {"ok": True, "waited": seconds}
            front = self.front_app()
            if front:
                result["frontmost_app"] = front
            text = self.ocr_latest_frame()
            if text:
                result["screen_text"] = text
                result["hint"] = "screen_text 是最新画面 OCR 出的真实屏幕文字，每行末尾 @(x,y) 是该文字中心的 0-1000 坐标，可直接用来 screen_click 或 screen_drag，不要凭感觉估坐标。frontmost_app 是当前前台应用。请对照它们判断上一步是否生效，再决定下一步；没达到目的就重试，不要编造完成。"
            else:
                result["hint"] = "没有拿到最新画面的 OCR 文字，请以你看到的最新视频画面为准；看不清楚就直说没成功。"
            return result
        raise ValueError(f"unknown tool: {name}")


def env_api_key():
    return (os.environ.get("VOLC_API_KEY") or os.environ.get("VOLCENGINE_SPEECH_API_KEY") or "").strip()


ACTION_TOOL_NAMES = {
    "screen_click", "screen_long_press", "screen_type", "screen_key", "screen_scroll",
    "screen_drag", "screen_move", "screen_open_app", "screen_gesture",
}
_CLAIM_VERBS = ("点", "打开", "关闭", "退出", "切换", "输入", "滚动", "滑动", "启动",
                "进入", "翻到", "切到", "回到", "全屏", "按了", "按下", "翻页", "滑动")
_CLAIM_AUX = ("已经", "已", "好了", "完成", "搞定", "成功", "帮你", "给你")
_TTS_CACHE = {}
_TTS_LOCK = threading.Lock()


def looks_like_action_claim(text):
    t = str(text or "")
    if not t:
        return False
    # Offers/questions like "我可以帮你打开…需要吗？" are not completion claims.
    if any(q in t for q in ("吗", "要不要", "需要我", "我可以", "要我", "你想", "好不好", "行吗")):
        return False
    if not any(w in t for w in _CLAIM_AUX):
        return False
    return any(w in t for w in _CLAIM_VERBS)


_INTENT_PREFIXES = (
    "我重新", "我再试", "我再点", "我再按", "我再操作", "我来点", "我来按", "让我来", "让我点",
    "我试试", "我试一下", "我试下", "我现在就", "我现在点", "我马上", "这就去", "接下来我", "下面我",
    "我这就", "我直接点", "我点", "我按", "我切", "我拖", "我滚", "我输", "我关", "我打开",
    "我关闭", "我关掉", "我选", "我去", "我先", "接着我", "然后我", "下一步我", "现在我",
    "我帮你点", "我先点", "我就点", "我再",
)
_INTENT_QUESTION_WORDS = ("吗", "要不要", "需要我", "我可以", "要我", "你想", "好不好", "行吗",
                          "如果", "要是", "可以帮", "能不能", "能不能帮", "可以吗")


def looks_like_action_intent(text):
    """True when the model says it is about to do something ("我重新点…") rather than having done it."""
    t = str(text or "")
    if not t:
        return False
    if any(q in t for q in _INTENT_QUESTION_WORDS):
        return False
    if not any(p in t for p in _INTENT_PREFIXES):
        return False
    return any(w in t for w in _CLAIM_VERBS + ("按", "拖", "收起", "最小化", "最大化", "找", "操作", "执行", "重试", "快捷键", "键"))


_FAILURE_WORDS = ("没点中", "没点准", "没点到", "没成功", "没反应", "没生效", "没关掉", "点错",
                  "打不开", "失败了", "不行", "没打开", "没切换", "点不动", "没找到", "找不到")


def looks_like_failure_admission(text):
    """The model itself admits the last action failed — it should retry, not stop there."""
    t = str(text or "")
    if not t:
        return False
    return any(w in t for w in _FAILURE_WORDS)


def tts_pcm16(text, voice="Tingting"):
    """Synthesize Chinese speech locally with macOS `say` -> 16 kHz mono PCM16 bytes."""
    key = (voice, text)
    with _TTS_LOCK:
        cached = _TTS_CACHE.get(key)
    if cached:
        return cached
    with tempfile.TemporaryDirectory() as tmp:
        aiff = os.path.join(tmp, "nudge.aiff")
        wav = os.path.join(tmp, "nudge.wav")
        subprocess.run(["say", "-v", voice, "-r", "300", "-o", aiff, text], check=True, timeout=20, capture_output=True)
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav],
                       check=True, timeout=20, capture_output=True)
        with wave.open(wav, "rb") as wf:
            if wf.getnchannels() != 1 or wf.getframerate() != 16000 or wf.getsampwidth() != 2:
                raise RuntimeError("unexpected TTS wav format")
            pcm = wf.readframes(wf.getnframes())
    with _TTS_LOCK:
        _TTS_CACHE[key] = pcm
    return pcm


NUDGE_TEXTS = (
    "系统提醒：快动手，别把这话打出来。",
    "系统提醒：还没做呢，快用工具去做，别打出来。",
    "系统提醒：先确认成功没，不行就重试，别打出来。",
    "系统提醒：没成功就继续重试，别停。",
)


def prewarm_nudge_tts():
    """Synthesize the four fixed nudge prompts in parallel at server start.

    This removes the macOS `say` + `afconvert` latency from the first auto-nudge
    so the reminder can be injected almost immediately (cached PCM is reused).
    """
    def warm(text):
        try:
            pcm = tts_pcm16(text)
            print(f"prewarmed nudge TTS: {len(pcm) // 32} ms", flush=True)
        except Exception as exc:  # noqa: BLE001
            print(f"prewarm nudge TTS failed: {exc}", flush=True)

    for text in NUDGE_TEXTS:
        threading.Thread(target=warm, args=(text,), daemon=True).start()


class UpstreamError(RuntimeError):
    def __init__(self, message, status_line=None, headers=None, body=None):
        super().__init__(message)
        self.status_line = status_line
        self.headers = headers or {}
        self.body = body or ""

    @property
    def logid(self):
        for key, value in self.headers.items():
            if key.lower() in ("x-tt-logid", "x-tt-log-id"):
                return value
        return ""

    def to_payload(self):
        return {
            "message": str(self),
            "status": self.status_line,
            "logid": self.logid,
            "body": self.body[:2000],
        }


class MinimalWebSocketClient:
    """Small RFC6455 text-frame client for WSS."""

    def __init__(self, host, path, headers=None, timeout=20):
        self.host = host
        self.path = path
        self.headers = headers or {}
        self.timeout = timeout
        self.sock = None
        self._lock = threading.Lock()
        self.response_status = None
        self.response_headers = {}
        self.response_body = ""

    def connect(self):
        self.sock = self._open_tls_socket(verify=True)
        self.sock.settimeout(self.timeout)

        key = base64.b64encode(os.urandom(16)).decode("ascii")
        lines = [
            f"GET {self.path} HTTP/1.1",
            f"Host: {self.host}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {key}",
            "Sec-WebSocket-Version: 13",
        ]
        for name, value in self.headers.items():
            lines.append(f"{name}: {value}")
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("ascii"))

        status, headers, body = self._read_http_response()
        self.response_status = status
        self.response_headers = headers
        self.response_body = body
        if " 101 " not in status:
            raise UpstreamError(
                f"upstream handshake failed: {status}",
                status_line=status,
                headers=headers,
                body=body,
            )

    def response_header(self, name):
        for key, value in self.response_headers.items():
            if key.lower() == name.lower():
                return value
        return ""

    def _open_tls_socket(self, verify):
        raw = socket.create_connection((self.host, 443), timeout=self.timeout)
        context = ssl.create_default_context() if verify else ssl._create_unverified_context()
        try:
            return context.wrap_socket(raw, server_hostname=self.host)
        except ssl.SSLCertVerificationError:
            raw.close()
            if not verify:
                raise
            return self._open_tls_socket(verify=False)

    def _read_http_response(self):
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = self.sock.recv(4096)
            if not chunk:
                break
            data += chunk
            if len(data) > 65536:
                raise UpstreamError("upstream handshake response is too large")
        head, _, body = data.partition(b"\r\n\r\n")
        lines = head.decode("iso-8859-1", errors="replace").split("\r\n")
        status = lines[0] if lines else ""
        headers = {}
        for line in lines[1:]:
            if ":" not in line:
                continue
            key, value = line.split(":", 1)
            headers[key.strip()] = value.strip()
        content_length = int(headers.get("Content-Length", "0") or "0")
        while content_length and len(body) < content_length:
            body += self.sock.recv(content_length - len(body))
        return status, headers, body.decode("utf-8", errors="replace")

    def send_json(self, payload):
        self.send_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))

    def send_text(self, text):
        data = text.encode("utf-8")
        header = bytearray([0x81])
        if len(data) < 126:
            header.append(0x80 | len(data))
        elif len(data) < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", len(data)))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", len(data)))
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        with self._lock:
            self.sock.sendall(bytes(header) + mask + masked)

    def recv_text(self):
        while True:
            first = self._recv_exact(2)
            opcode = first[0] & 0x0F
            masked = bool(first[1] & 0x80)
            length = first[1] & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._recv_exact(8))[0]
            mask = self._recv_exact(4) if masked else b""
            data = self._recv_exact(length)
            if masked:
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
            if opcode == 0x1:
                return data.decode("utf-8", errors="replace")
            if opcode == 0x8:
                raise UpstreamError("upstream closed")
            if opcode == 0x9:
                self._send_pong(data)
            elif opcode == 0xA:
                continue
            else:
                return data.decode("utf-8", errors="replace")

    def _send_pong(self, data):
        header = bytearray([0x8A, 0x80 | len(data)])
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        with self._lock:
            self.sock.sendall(bytes(header) + mask + masked)

    def _recv_exact(self, size):
        buf = bytearray()
        while len(buf) < size:
            try:
                chunk = self.sock.recv(size - len(buf))
            except (BlockingIOError, ssl.SSLWantReadError, ssl.SSLWantWriteError, InterruptedError):
                time.sleep(0.01)
                continue
            if not chunk:
                raise UpstreamError("upstream socket closed")
            buf.extend(chunk)
        return bytes(buf)

    def close(self):
        if not self.sock:
            return
        try:
            self.sock.close()
        except OSError:
            pass


class HudState:
    """Latest UI state for the floating macOS HUD (polled via GET /api/hud)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.d = {"active": False, "status": "待命", "kind": "idle", "speaker": "",
                  "text": "", "action": "", "session_id": "", "updated": time.time()}

    def snapshot(self):
        with self.lock:
            return dict(self.d)

    def _upd(self, **kw):
        with self.lock:
            self.d.update(kw)
            self.d["updated"] = time.time()

    def start(self, session_id):
        self._upd(active=True, status="正在接通…", kind="busy", speaker="", text="", action="", session_id=session_id)

    def end(self, session_id=None):
        with self.lock:
            if session_id and self.d.get("session_id") and self.d["session_id"] != session_id:
                return
            self.d.update({"active": False, "status": "待命", "kind": "idle", "speaker": "", "text": "", "action": "", "session_id": "", "updated": time.time()})

    def set_status(self, status, kind):
        self._upd(status=status, kind=kind)

    def set_text(self, speaker, text):
        self._upd(speaker=speaker, text=str(text or ""))

    def clear_text(self, speaker=""):
        self._upd(speaker=speaker, text="")

    def append_text(self, speaker, delta):
        with self.lock:
            if self.d.get("speaker") != speaker:
                self.d["speaker"] = speaker
                self.d["text"] = ""
            self.d["text"] = (self.d.get("text") or "") + str(delta or "")
            self.d["updated"] = time.time()

    def set_action(self, text):
        self._upd(action=str(text or ""))


HUD = HudState()


def format_tool_summary(name, args, result):
    a = args or {}
    r = result or {}
    ok = r.get("ok") is not False
    if name == "screen_click":
        c = r.get("clicked") or {}
        ct = c.get("click_type") or a.get("click_type") or "left"
        verb = {"double": "双击", "right": "右键"}.get(ct, "点击")
        return f"🖱 {verb}屏幕 ({c.get('x', '?')}, {c.get('y', '?')})" + ("" if ok else " ✗")
    if name == "screen_long_press":
        lp = r.get("long_pressed") or {}
        return f"🖱 长按屏幕 ({lp.get('x', '?')}, {lp.get('y', '?')}) {lp.get('seconds', '?')}秒" + ("" if ok else " ✗")
    if name == "screen_move":
        m = r.get("moved") or {}
        return f"🖱 移动鼠标到 ({m.get('x', '?')}, {m.get('y', '?')})" + ("" if ok else " ✗")
    if name == "screen_drag":
        d = r.get("dragged") or {}
        return f"🖱 拖拽到 {d.get('to', '?')}" + ("" if ok else " ✗")
    if name == "screen_type":
        t = str(a.get("text") or "")
        return f"⌨️ 输入「{t[:24]}{'…' if len(t) > 24 else ''}」" + ("" if ok else " ✗")
    if name == "screen_key":
        return f"⌨️ 按键 {a.get('key', '?')}" + ("" if ok else " ✗")
    if name == "screen_scroll":
        return f"🖱 滚动" + ("" if ok else " ✗")
    if name == "screen_open_app":
        return f"📂 打开「{a.get('name', '?')}」" + ("" if ok else " ✗")
    if name == "screen_gesture":
        g = {"mission_control": "调度中心", "app_expose": "应用窗口", "space_left": "左桌面", "space_right": "右桌面",
             "app_list": "应用列表", "spotlight": "搜索框", "back": "后退", "forward": "前进"}.get(r.get("gesture") or a.get("gesture") or "", a.get("gesture") or "手势")
        return f"✋ {g}" + ("" if ok else " ✗")
    if name == "screen_wait":
        return "👀 查看屏幕"
    return f"🔧 {name}"


class RealtimeSession:
    def __init__(self, api_key, mode="camera"):
        self.id = uuid.uuid4().hex
        self.api_key = api_key
        self.mode = mode if mode in ("camera", "screen") else "camera"
        self.events = queue.Queue()
        self.ws = None
        self.connected = threading.Event()
        self.connect_error = None
        self.created = threading.Event()
        self.first_error = None
        self.closed = threading.Event()
        self.close_requested = threading.Event()
        self.greeting_sent = False
        self.control_enabled = True
        self.frame_lock = threading.Lock()
        self.latest_frame_b64 = None
        self.latest_frame_at = 0.0
        self.tools = ScreenTools(frame_provider=self.latest_frame_bytes) if self.mode == "screen" else None
        self._event_seq = 0
        # Per-user-turn verification / auto-nudge state.
        self.turn_tool_calls = 0
        self.turn_actions = 0
        self.unverified_action = False
        self.turn_nudges = 0
        self.pending_nudge_asr = False
        self.current_asr_is_nudge = False
        self.nudging = False
        self.nudge_pending = False
        self.response_nudge_done = False
        self.nudge_lock = threading.Lock()
        self.response_text = ""
        self.response_had_tool = False
        self.last_output_was_text = False
        self._activity = 0
        self._last_nudge_at = 0.0
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def emit(self, event_type, payload):
        payload = {"type": event_type, "ts": time.time(), **(payload or {})}
        self.events.put(payload)

    def next_event_id(self):
        self._event_seq += 1
        return f"event_{self._event_seq}"

    def set_frame(self, image_b64):
        with self.frame_lock:
            self.latest_frame_b64 = image_b64
            self.latest_frame_at = time.time()

    def latest_frame_bytes(self):
        with self.frame_lock:
            b64 = self.latest_frame_b64
        if not b64:
            return None
        try:
            return base64.b64decode(b64)
        except Exception:
            return None

    def _run(self):
        try:
            headers = {"X-Api-Key": self.api_key, "X-Api-Connect-Id": self.id}
            self.ws = MinimalWebSocketClient(UPSTREAM_HOST, UPSTREAM_PATH, headers=headers)
            self.ws.connect()
            self.emit("local.connected", {
                "logid": self.ws.response_header("X-Tt-Logid"),
                "upstream": UPSTREAM_URL,
            })
            create = self._build_session_create()
            print(
                f"[session {self.id[:8]} {self.mode}] session.create: model={create['session'].get('model')} "
                f"tools={len(create['session'].get('tools') or [])} "
                f"voice={create['session']['audio']['output'].get('voice')} "
                f"out_fmt={create['session']['audio']['output']['format']}",
                flush=True,
            )
            self.ws.send_json(create)
            self.connected.set()
            while not self.closed.is_set() and not self.close_requested.is_set():
                raw = self.ws.recv_text()
                try:
                    msg = json.loads(raw)
                except json.JSONDecodeError:
                    msg = {"type": "local.unparsed", "raw": raw}
                mtype = msg.get("type")
                if mtype not in ("response.output_audio.delta", "response.output_text.delta"):
                    extra = ""
                    if mtype == "error":
                        extra = " " + json.dumps(msg, ensure_ascii=False)[:1200]
                    print(f"[session {self.id[:8]} {self.mode}] upstream event: {mtype}{extra}", flush=True)
                self.emit("upstream", {"event": msg})
                self._on_upstream_event(msg)
                if msg.get("type") == "session.created":
                    self.created.set()
                    if not self.greeting_sent:
                        self.greeting_sent = True
                        try:
                            self.send_greeting(self.greeting_text())
                        except Exception:
                            pass
                if msg.get("type") == "error":
                    if not self.created.is_set() and self.first_error is None:
                        self.first_error = msg
                    self.created.set()
                if msg.get("type") == "response.function_call_arguments.done":
                    self._handle_function_call(msg)
                if msg.get("type") in ("session.closed", "error"):
                    break
        except UpstreamError as exc:
            payload = exc.to_payload()
            if not self.connected.is_set():
                self.connect_error = payload
            print(
                "upstream websocket error:",
                f"status={payload.get('status')}",
                f"logid={payload.get('logid')}",
                f"body={payload.get('body')[:300]!r}",
                flush=True,
            )
            self.emit("local.error", payload)
        except Exception as exc:  # noqa: BLE001
            if not self.connected.is_set():
                self.connect_error = {"message": str(exc)}
            self.emit("local.error", {"message": str(exc)})
        finally:
            self.connected.set()
            self.created.set()
            self.closed.set()
            if self.ws:
                self.ws.close()
            if self.mode == "screen":
                HUD.end(self.id)
            self.emit("local.closed", {})

    def greeting_text(self):
        if self.mode == "screen":
            return "你好呀，我现在能看到你的电脑屏幕了，需要我帮你点哪里或者操作什么，直接跟我说就行。"
        return GREETING_TEXT

    def _build_session_create(self):
        session = {
            "model": MODEL,
            "instructions": SCREEN_INSTRUCTIONS if self.mode == "screen" else DEFAULT_INSTRUCTIONS,
            "audio": {
                "input": {"format": {"type": "pcm", "rate": 16000}},
                "output": {
                    "format": {"type": "pcm_s16le", "rate": 24000},
                    "voice": VOICE,
                    "speed": 0,
                    "loudness": 0,
                },
            },
        }
        if self.mode == "screen" and self.tools:
            session["tools"] = self.tools.schemas()
        return {
            "type": "session.create",
            "event_id": self.next_event_id(),
            "session": session,
            "extension": {
                "extra": {"enable_proactive_speak": True},
                "video": {"frame_format": "JPEG", "frame_rate": 2},
            },
        }

    def _reset_turn_state(self):
        self.turn_tool_calls = 0
        self.turn_actions = 0
        self.unverified_action = False
        self.turn_nudges = 0
        self.response_nudge_done = False

    def _on_upstream_event(self, msg):
        mtype = msg.get("type")
        self._activity += 1
        if mtype == "conversation.item.input_audio_transcription.started":
            if self.pending_nudge_asr:
                self.current_asr_is_nudge = True
            else:
                # A real new user request starts here. Reset immediately (the matching
                # transcription.completed can arrive much later, even mid-turn).
                self.current_asr_is_nudge = False
                self._reset_turn_state()
        elif mtype == "conversation.item.input_audio_transcription.completed":
            if self.current_asr_is_nudge:
                # Transcript of our own synthetic nudge audio: same user turn continues.
                self.current_asr_is_nudge = False
                self.pending_nudge_asr = False
        elif mtype == "response.created":
            self.response_text = ""
            self.response_had_tool = False
            self.last_output_was_text = False
            self.response_nudge_done = False
        elif mtype == "response.output_text.delta":
            self.response_text += str(msg.get("delta") or msg.get("text") or "")
            self.last_output_was_text = True
        elif mtype == "response.output_text.done":
            full = str(msg.get("text") or msg.get("delta") or "")
            if full:
                self.response_text = full
            self.last_output_was_text = True
        elif mtype == "response.function_call_arguments.done":
            self.response_had_tool = True
            self.last_output_was_text = False
        elif mtype in ("response.output_audio.done", "response.done"):
            # Trigger as soon as the spoken reply finishes: upstream can delay
            # response.done by several seconds, and waiting for it makes the nudge feel sluggish.
            self._schedule_nudge_if_needed()
        self._update_hud(mtype, msg)

    def _update_hud(self, mtype, msg):
        if self.mode != "screen":
            return
        try:
            def txt(m):
                return str(m.get("text") or m.get("delta") or m.get("transcript") or m.get("content") or "")
            if mtype == "conversation.item.input_audio_transcription.started":
                if not self.current_asr_is_nudge:
                    HUD.clear_text("user")
                    HUD.set_status("聆听中…", "listening")
            elif mtype == "conversation.item.input_audio_transcription.delta":
                t = txt(msg)
                if t:
                    HUD.set_text("user", t)
            elif mtype == "conversation.item.input_audio_transcription.completed":
                t = txt(msg)
                if t:
                    HUD.set_text("user", t)
                HUD.set_status("cncontrol 在想…", "thinking")
            elif mtype == "response.created":
                HUD.clear_text("assistant")
                HUD.set_status("cncontrol 正在说话…", "speaking")
            elif mtype == "response.output_text.delta":
                t = txt(msg)
                if t:
                    HUD.append_text("assistant", t)
            elif mtype == "response.output_text.done":
                t = txt(msg)
                if t:
                    HUD.set_text("assistant", t)
            elif mtype == "response.canceled":
                HUD.set_status("聆听中…", "listening")
            elif mtype == "response.done":
                HUD.set_status("聆听中…", "listening")
            elif mtype == "session.created":
                HUD.set_status("聆听中…", "listening")
            elif mtype == "error":
                HUD.set_action("⚠️ cncontrol 返回错误，请查看日志")
        except Exception:
            pass

    def _schedule_nudge_if_needed(self):
        """If cncontrol ends its reply with talk only (claim or promise to act), push it to really act."""
        if self.mode != "screen" or self.closed.is_set() or self.close_requested.is_set() or not self.control_enabled:
            return
        if self.nudging or self.nudge_pending or self.response_nudge_done or not self.last_output_was_text:
            return  # It just made a tool call and is waiting on the tool result; let it continue.
        text = (self.response_text or "").strip()
        if not text:
            return
        claim = looks_like_action_claim(text)
        intent = looks_like_action_intent(text)
        failure = looks_like_failure_admission(text)
        kind = None
        if claim and (self.turn_tool_calls == 0 or self.unverified_action):
            kind = "no_tool_claim" if self.turn_tool_calls == 0 else "unverified_claim"
        elif intent and not claim:
            kind = "intent"
        elif failure and self.turn_actions > 0:
            kind = "failure"
        if kind is None:
            return
        if time.time() - self._last_nudge_at < 1.2:
            return
        if self.turn_nudges >= 3:
            self.emit("nudge.limit", {"message": "cncontrol 仍想只说不动或直接结束，但自动重试已达上限（3 次），请以屏幕实际结果为准或让它停下"})
            return
        token = self._activity
        self.nudge_pending = True
        threading.Thread(target=self._delayed_nudge, args=(token, kind), daemon=True).start()

    def _delayed_nudge(self, token, kind="unverified_claim"):
        time.sleep(0.12)
        with self.nudge_lock:
            if self.closed.is_set() or self.close_requested.is_set() or self.nudging:
                self.nudge_pending = False
                return
            if self._activity != token:
                self.nudge_pending = False
                return  # A newer event arrived (e.g. model already continued by itself).
            if self.turn_nudges >= 3:
                self.nudge_pending = False
                self.emit("nudge.limit", {"message": "cncontrol 仍想只说不动或直接结束，但自动重试已达上限（3 次），请以屏幕实际结果为准或让它停下"})
                return
            self.nudge_pending = False
            self.response_nudge_done = True
            self.turn_nudges += 1
            attempt = self.turn_nudges
            self._last_nudge_at = time.time()
            guard = "这是系统语音提醒："
            if kind == "intent":
                nudge_text = NUDGE_TEXTS[0]
                message = f"cncontrol 说要做却没动手，自动要求它继续执行（第 {attempt}/3 次）"
            elif kind == "no_tool_claim":
                nudge_text = NUDGE_TEXTS[1]
                message = f"cncontrol 未执行工具却声称完成，自动要求它继续重试（第 {attempt}/3 次）"
            else:
                nudge_text = NUDGE_TEXTS[2]
                message = f"cncontrol 未验证却声称完成，自动要求它继续重试（第 {attempt}/3 次）"
            if kind == "failure":
                nudge_text = NUDGE_TEXTS[3]
                message = f"cncontrol 承认没成功就停下了，自动要求它继续重试（第 {attempt}/3 次）"
            self.pending_nudge_asr = True
            self.nudging = True
            self._activity += 1
            self.emit("nudge", {"message": message, "text": nudge_text, "attempt": attempt, "max": 3, "kind": kind})
            HUD.set_action(f"🔁 {message}")
            print(f"[session {self.id[:8]}] auto-nudge #{attempt} ({kind}): {nudge_text}", flush=True)
            threading.Thread(target=self._stream_nudge_audio, args=(nudge_text,), daemon=True).start()

    def _stream_nudge_audio(self, text):
        try:
            pcm = tts_pcm16(text)
            silence = base64.b64encode(b"\x00" * 640).decode("ascii")
            # 40 ms leading silence, then the nudge speech, then 200 ms trailing silence.
            for _ in range(2):
                if self.closed.is_set() or self.close_requested.is_set():
                    return
                self.ws.send_json({"type": "input_audio_buffer.append", "event_id": self.next_event_id(), "audio": silence})
                time.sleep(0.02)
            for offset in range(0, len(pcm), 640):
                if self.closed.is_set() or self.close_requested.is_set():
                    return
                chunk = pcm[offset:offset + 640]
                if len(chunk) < 640:
                    chunk = chunk + b"\x00" * (640 - len(chunk))
                self.ws.send_json({
                    "type": "input_audio_buffer.append",
                    "event_id": self.next_event_id(),
                    "audio": base64.b64encode(chunk).decode("ascii"),
                })
                time.sleep(0.02)
            for _ in range(10):
                if self.closed.is_set() or self.close_requested.is_set():
                    return
                self.ws.send_json({"type": "input_audio_buffer.append", "event_id": self.next_event_id(), "audio": silence})
                time.sleep(0.02)
            print(f"[session {self.id[:8]}] auto-nudge audio sent ({len(pcm) // 32} ms)", flush=True)
        except Exception as exc:  # noqa: BLE001
            self.pending_nudge_asr = False
            self.emit("nudge.error", {"message": f"自动重试语音触发失败：{exc}"})
            print(f"[session {self.id[:8]}] auto-nudge failed: {exc}", flush=True)
        finally:
            self.nudging = False

    def _handle_function_call(self, msg):
        items = msg.get("items") or []
        if isinstance(items, dict):
            items = [items]
        result_items = []
        for item in items:
            call_id = item.get("call_id")
            fn = item.get("function") if isinstance(item.get("function"), dict) else {}
            name = item.get("name") or fn.get("name") or ""
            raw_args = item.get("arguments") or fn.get("arguments") or "{}"
            arguments = {}
            if name:
                self.turn_tool_calls += 1
                self._activity += 1
                if name in ACTION_TOOL_NAMES:
                    self.turn_actions += 1
                    self.unverified_action = True
                elif name == "screen_wait":
                    self.unverified_action = False
            try:
                parsed = json.loads(raw_args) if isinstance(raw_args, str) else raw_args
                if isinstance(parsed, dict):
                    arguments = parsed
                else:
                    raise ValueError("arguments must be an object")
                if not self.tools:
                    raise ValueError("tools are not enabled in camera mode")
                if not self.control_enabled:
                    raise RuntimeError("用户已暂停 cncontrol 的鼠标键盘控制，请用户在界面上重新开启后再操作")
                result = self.tools.call(name, arguments)
            except Exception as exc:  # noqa: BLE001
                result = {"ok": False, "error": str(exc)}
            self.emit("tool.call", {"name": name, "arguments": arguments, "result": result})
            if self.mode == "screen":
                HUD.set_action(format_tool_summary(name, arguments, result))
            print(f"[session {self.id[:8]} {self.mode}] tool.call {name} {json.dumps(arguments, ensure_ascii=False)} -> {json.dumps(result, ensure_ascii=False)[:300]}", flush=True)
            result_text = json.dumps(result, ensure_ascii=False, separators=(",", ":"))
            result_items.append({
                "call_id": call_id,
                "role": "tool",
                "content": [{"type": "input_text", "text": result_text}],
            })
        if result_items:
            try:
                self.ws.send_json({"type": "conversation.item.create", "items": result_items})
            except Exception as exc:  # noqa: BLE001
                self.emit("local.error", {"message": f"failed to send tool result: {exc}"})

    def send_event(self, payload):
        if self.closed.is_set() or self.close_requested.is_set():
            raise RuntimeError("会话已结束")
        self.ws.send_json(payload)

    def send_greeting(self, text):
        payload = {"type": "speech_text_buffer.commit", "event_id": self.next_event_id(), "text": text}
        self.send_event(payload)

    def send_audio(self, audio_b64):
        self.send_event({"type": "input_audio_buffer.append", "event_id": self.next_event_id(), "audio": audio_b64})

    def send_image(self, image_b64, frame_id):
        self.set_frame(image_b64)
        self.send_event({
            "type": "input_image_buffer.append",
            "event_id": self.next_event_id(),
            "image": image_b64,
            "frame_id": frame_id,
        })

    def close(self):
        if self.close_requested.is_set():
            return
        self.close_requested.set()
        try:
            if self.ws and not self.closed.is_set():
                self.ws.send_json({"type": "session.close", "event_id": self.next_event_id()})
        except Exception:
            pass

        def force_close():
            time.sleep(1.5)
            if self.ws:
                self.ws.close()
            self.closed.set()

        threading.Thread(target=force_close, daemon=True).start()


class SessionStore:
    def __init__(self):
        self.sessions = {}
        self.lock = threading.Lock()

    def add(self, session):
        with self.lock:
            self.sessions[session.id] = session

    def get(self, session_id):
        with self.lock:
            return self.sessions.get(session_id)

    def remove(self, session_id):
        with self.lock:
            return self.sessions.pop(session_id, None)


STORE = SessionStore()


class QuietServer(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        exc_type, _, _ = __import__("sys").exc_info()
        if exc_type in (ConnectionResetError, BrokenPipeError):
            return
        super().handle_error(request, client_address)


class Handler(BaseHTTPRequestHandler):
    server_version = "cncontrol/1.0"

    def _json(self, payload, status=HTTPStatus.OK):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0 or length > 4 * 1024 * 1024:
            return {}
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8") or "{}")

    def _session_or_raise(self, data):
        session = STORE.get(str(data.get("session_id") or ""))
        if not session:
            raise ValueError("session not found")
        return session

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/api/config":
            self._json({
                "has_env_key": bool(env_api_key()),
                "model": MODEL,
                "voice": VOICE,
                "control": ScreenTools().info(),
            })
            return
        if parsed.path == "/api/hud":
            self._json(HUD.snapshot())
            return
        if parsed.path == "/api/events":
            self._events(parsed)
            return
        self.send_error(HTTPStatus.NOT_FOUND)

    def do_POST(self):
        parsed = urlparse(self.path)
        try:
            if parsed.path == "/api/start":
                self._start()
            elif parsed.path == "/api/audio":
                data = self._body()
                session = self._session_or_raise(data)
                audio = str(data.get("audio") or "")
                raw = base64.b64decode(audio)
                if len(raw) > 640:
                    # Voiceprint gate may flush a buffered chunk of 20 ms frames at once.
                    for offset in range(0, len(raw), 640):
                        chunk = raw[offset:offset + 640]
                        if len(chunk) < 640:
                            chunk += b"\x00" * (640 - len(chunk))
                        session.send_audio(base64.b64encode(chunk).decode("ascii"))
                elif raw:
                    session.send_audio(audio)
                self._json({"ok": True})
            elif parsed.path == "/api/image":
                data = self._body()
                image = str(data.get("image") or "")
                if not image:
                    raise ValueError("image is required")
                self._session_or_raise(data).send_image(image, str(data.get("frame_id") or ""))
                self._json({"ok": True})
            elif parsed.path == "/api/control":
                data = self._body()
                session = self._session_or_raise(data)
                session.control_enabled = bool(data.get("enabled"))
                self._json({"ok": True, "enabled": session.control_enabled})
            elif parsed.path == "/api/close":
                data = self._body()
                session = STORE.remove(str(data.get("session_id") or ""))
                if session:
                    session.close()
                    HUD.end(session.id)
                self._json({"ok": True})
            else:
                self.send_error(HTTPStatus.NOT_FOUND)
        except Exception as exc:  # noqa: BLE001
            now = time.time()
            key = (parsed.path, str(exc))
            if now - self._last_err_log.get(key, 0) > 2:
                self._last_err_log[key] = now
                print(f"POST {parsed.path} -> 400: {exc}", flush=True)
            self._json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)

    _last_err_log = {}

    def _start(self):
        data = self._body()
        api_key = str(data.get("api_key") or "").strip() or env_api_key()
        if not api_key:
            raise ValueError("缺少 API Key：请在 App 的菜单里设置 API Key，或配置环境变量 VOLC_API_KEY")
        mode = str(data.get("mode") or "camera")
        if mode not in ("camera", "screen"):
            raise ValueError("mode must be camera or screen")
        session = RealtimeSession(api_key, mode)
        session.connected.wait(timeout=12)
        if session.connect_error:
            session.close()
            err = session.connect_error
            self._json({"ok": False, "error": "连接实时服务失败，请检查 API Key 以及是否已开通 SeedRealtime 服务", **err}, HTTPStatus.BAD_REQUEST)
            return
        # Wait for session.created so configuration errors (bad tool schema, unsupported
        # voice, etc.) are reported immediately instead of silently closing the call.
        session.created.wait(timeout=8)
        if session.first_error:
            err_event = session.first_error.get("error") if isinstance(session.first_error.get("error"), dict) else session.first_error
            detail = err_event.get("message") if isinstance(err_event, dict) else str(err_event)
            code = err_event.get("code") if isinstance(err_event, dict) else ""
            session.close()
            print(f"[session {session.id[:8]}] session.create rejected: {json.dumps(session.first_error, ensure_ascii=False)[:800]}", flush=True)
            self._json({
                "ok": False,
                "error": f"服务拒绝了会话配置（{code or 'error'}）：{detail or '未知错误'}",
                "upstream": session.first_error,
            }, HTTPStatus.BAD_REQUEST)
            return
        STORE.add(session)
        if session.mode == "screen":
            HUD.start(session.id)
        self._json({
            "ok": True,
            "session_id": session.id,
            "model": MODEL,
            "mode": session.mode,
            "control": ScreenTools().info() if session.mode == "screen" else None,
        })

    def _events(self, parsed):
        qs = parse_qs(parsed.query)
        session = STORE.get((qs.get("session_id") or [""])[0])
        if not session:
            self.send_error(HTTPStatus.NOT_FOUND, "session not found")
            return
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.close_connection = True
        while True:
            try:
                event = session.events.get(timeout=15)
            except queue.Empty:
                try:
                    self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError, OSError):
                    return
                continue
            blob = f"data: {json.dumps(event, ensure_ascii=False)}\n\n".encode("utf-8")
            try:
                self.wfile.write(blob)
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                return
            if event.get("type") == "local.closed":
                return

    def log_message(self, fmt, *args):
        message = fmt % args
        if "/api/audio " in message or "/api/image " in message or "/api/hud " in message:
            return
        print("[%s] %s" % (self.log_date_time_string(), message), flush=True)


def load_dotenv():
    """Load VOLC_API_KEY from a sibling .env file if present (stdlib only)."""
    if env_api_key():
        return
    env_path = Path(__file__).resolve().with_name(".env")
    if not env_path.exists():
        return
    try:
        for line in env_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            key = key.strip()
            if key in ("VOLC_API_KEY", "VOLCENGINE_SPEECH_API_KEY"):
                value = value.strip().strip('"').strip("'")
                if value:
                    os.environ[key] = value
    except OSError:
        pass


def main():
    parser = argparse.ArgumentParser(description="cncontrol local backend")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8790)
    args = parser.parse_args()
    load_dotenv()

    server = QuietServer((args.host, args.port), Handler)
    prewarm_nudge_tts()
    url = f"http://{args.host}:{args.port}"
    print(f"cncontrol 本地服务已就绪: {url}", flush=True)
    print("API Key: " + ("已从环境变量读取" if env_api_key() else "由 App 提供"), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n已停止", flush=True)


if __name__ == "__main__":
    main()
