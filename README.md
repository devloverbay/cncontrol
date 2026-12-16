# cncontrol · 原生 macOS App

<p align="center">
  <img src="assets/readme/logo.png" alt="cncontrol logo" width="140">
</p>

一个独立的 macOS 菜单栏 App（`cncontrol.app`），通过语音对话让 cncontrol 实时看屏幕并操作你的电脑：

- **屏幕共享 · 让 cncontrol 操作电脑**（Skydive 思路）：App 以 2 FPS 采集整个屏幕传给 cncontrol，cncontrol 边看边聊；
  当你说"帮我点一下 xx""打开 Safari 搜一下 xxx"，cncontrol 会通过 **Function Calling** 调用本地工具，
  真正执行鼠标点击、输入文字、按键、滚动、打开应用。
- **声纹锁（可选）**：首次录入机主声纹（3 段 2 秒语音），之后只有机主本人的声音会被发给 cncontrol；
  声纹特征只保存在本机钥匙串，完全离线推理，不保存原始录音。
- 不再需要浏览器页面：录音、屏幕采集、音频播放、权限申请、悬浮窗全部由原生 App 完成；
  本地 Python 服务（由 App 自动拉起）负责代理上游 WebSocket、执行工具、OCR 与自动续跑。

只依赖系统自带的 Python 3 和一个随仓库附带的 Swift 小工具，不需要安装第三方 Python 包。

## 界面预览

![cncontrol 桌面预览](assets/readme/desktop.png)

## 使用

1. 确认已在火山引擎语音控制台开通 **端到端实时音视频通话（Seed-Realtime）**，
   并在 API Key 管理里创建了 Key（与开通服务同一个项目）。
2. 构建并启动 App：

   ```bash
   cd ~/InnoPt/cncontrol
   ./start.sh            # 首次会自动构建 dist/cncontrol.app，然后打开
   ```

   也可以直接双击 `dist/cncontrol.app`。App 只显示菜单栏图标（不占 Dock）。
3. 在菜单栏图标菜单里选 **「设置 API Key…」**，粘贴 API Key（保存在本机钥匙串）。
   也可以把 Key 写进项目根目录的 `.env`（参考 `.env.example`，`VOLC_API_KEY=...`）。
4. 菜单栏图标 → **「开始屏幕通话」**：
   - 首次会请求 **麦克风**、**屏幕录制**、**辅助功能** 权限（见下方「权限与状态」）。
   - 接通后屏幕顶部居中会出现漂亮的**cncontrol 悬浮球**（仅通话期间显示），并显示状态胶囊与字幕气泡。
   - **点击悬浮球即可挂断**：鼠标悬停时它会变成红色电话图标并提示「点击挂断」。
   - 菜单栏里还可以：暂停/恢复 cncontrol 操作、麦克风静音、开关 cncontrol 语音播报、声纹锁、录入机主声纹、查看日志、打开权限设置、退出。
5. 可选开启 **声纹锁**：菜单栏 →「录入机主声纹…」按提示朗读 3 段话（每段约 2 秒）→ 自动开启「声纹锁（仅识别机主）」。
6. 建议戴耳机，避免 cncontrol 的声音被麦克风又收进去。

## 屏幕模式下 cncontrol 能调用的工具

服务端在 `session.create` 的 `session.tools` 里声明以下函数（标准 JSON Schema）；cncontrol 调用后，
终端工具执行，再把结果以 `conversation.item.create`（`role=tool` + `call_id`）回传给模型：

| 工具 | 作用 |
| --- | --- |
| `screen_click {x, y, button?, count?}` | 在归一化坐标 (0–1000) 处单击/双击/右键 |
| `screen_long_press {x, y, seconds?}` | 在归一化坐标处按住左键长按 0.3–5 秒再松开（默认 1.2 秒），用于长按语音按钮、Dock 图标/列表项菜单等 |
| `screen_type {text}` | 向当前焦点输入文字（中文/长文本自动用剪贴板粘贴，短英文直接键盘输入） |
| `screen_key {key, modifiers?}` | 按键/快捷键，如 `enter`、`escape`、`cmd+q`、`cmd+w`、`cmd+t`、`cmd+l`、`cmd+space`、`cmd+c`；提示词要求**优先使用快捷键**；其中退出应用 `cmd+q`、关闭窗口/标签页 `cmd+w`、最小化到程序坞 `cmd+m` 是**硬性限制**：禁止用鼠标点窗口左上角红/黄/绿按钮或菜单项完成退出/关闭/最小化，快捷键无效只能重试或如实报告 |
| `screen_scroll {x, y, direction, amount?}` | 在指定位置上下左右滚动 |
| `screen_move {x, y, dwell_seconds?}` | 把鼠标缓慢移动到目标并悬停 1–3 秒不点击；用于自动隐藏 Dock、菜单栏/子菜单、悬停预览、拖文件前悬停 |
| `screen_drag {x1, y1, x2, y2}` | 按下 → 小步缓慢拖动 → 在目标处停顿 → 松开；用于拖文件/图标/文件夹、拖放、选字、拖滑块/窗口 |
| `screen_gesture {gesture}` | 触控板手势/系统界面：`mission_control`（调度中心，打开 Mission Control.app）、`app_expose`（Ctrl+↓）、`space_left` / `space_right`（SkyLight 直接切桌面）、`launchpad`（打开 `/System/Applications/Apps.app` 应用列表）、`spotlight`（Cmd+Space 打开聚焦搜索框）、`back` / `forward`（后退/前进） |
| `screen_open_app {name}` | `open -a` 打开 macOS 应用 |
| `screen_wait {seconds?}` | 等画面刷新后再操作 |

> 说明：macOS 没有公开 API 能向 WindowServer 注入"原生四指触控板手势事件"。这里改用系统级入口实现同样结果：
> 调度中心 = 启动 `Mission Control.app`；切换桌面 = SkyLight 私有 API `CGSManagedDisplaySetCurrentSpace` 直接切换（已在本机实测可切换 4 个桌面，无需任何按键）；
> 后退/前进 = Cmd+[ / Cmd+]；`app_expose` 没有独立入口，仍是 Ctrl+↓ 快捷键（Mac 键盘左下角标 `control` 或 `^` 的键）。
> 两指滚动用 `screen_scroll`（滚轮行滚动），不是带惯性的触控板手势。
> 应用列表：macOS 27 已把 Launchpad 换成 `/System/Applications/Apps.app`，`open -a Apps` 可直接打开（已实测）；
> 聚焦搜索框：合成 `Cmd+Space` 可打开 Spotlight（已实测）。F1–F12 默认是媒体键（亮度/音量等），不要指望它稳开应用列表或搜索框。
> `screen_key` 支持 `key="cmd+h"`、`key="command+shift+4"` 这种组合写法，也支持 `key="space", modifiers="cmd"`。

坐标约定：cncontrol 看到的每帧画面短边缩放到 ≤720、长边 ≤1280（保持原始宽高比），
工具坐标统一使用 **0–1000 归一化坐标**（x=0 最左、x=1000 最右、y=0 最上、y=1000 最下），
服务端按主屏幕实际点数（本机为 1470×956）等比换算成全局屏幕坐标后交给 `bin/skyctl` 执行。

## 多步连续操作与防"假装完成"

- **一次用户请求 = 连续做到完成**：系统提示要求模型在一个回合内反复执行
  「看最新画面 → 调用工具 → `screen_wait` 等 1–3 秒 → 检查是否生效 → 下一步」，最多自纠 3 次；
  多步任务（如打开应用→点地址栏→输入→回车）不中断、不等用户说"继续"。
- **工具返回值**：每个操作类工具的结果里带 `hint`，提醒模型必须等待新画面验证；`ok:true` 只代表动作发出去了。
- **防撒谎**：提示词加入"诚实原则"（没调用工具不得说已点击/已打开；画面没变就如实说没成功）；
  前端另有检测：当前这一轮用户请求期间如果**一次工具都没调用**，回复里却声称"已完成/已点击/已打开"，
  会在「通话文字」里追加一条 ⚠️ 警告。所有实际工具调用都以 `🖱 点击屏幕 (x, y) ✓` 或 `未执行：原因` 的形式列出，方便核对。
- **参数容错**：坐标写成 `"165 135"`、方向/按键/click_type 写成中文（"双击""下一页""命令"）都能正确解析。
- 字幕重复问题已修：`response.output_text.done` 用最终全文替换增量内容，不再追加两遍。
- **硬性事实校验（不靠模型自觉）**：
  - 服务端保存 App 上传的最新一帧，`screen_wait` 返回时自动做 macOS Vision OCR，把真实屏幕文字 `screen_text` 和当前前台应用 `frontmost_app` 一起塞回工具结果，模型必须对照事实再说下一步。
  - `screen_open_app` 执行后用 `NSWorkspace.frontmostApplication` 校验前台应用是否真的切过去了；没切过去直接返回 `ok:false` 并说明"前台仍然是 X"，不再给模型编造成功的机会。
  - 切换桌面如果已经在最边上（没有可切的），返回 `ok:false` 而不是 `ok:true`。
  - 前端在检测到"本轮零工具调用却声称完成"时，画面顶部弹出红色横幅警告（不只是聊天记录里一行小字）。
- **自动续跑重试（auto-nudge）**：服务端维护每个用户回合的状态机（是否有工具调用、最后一个动作是否经过 `screen_wait` 验证）。
  当 cncontrol 结束回复却没有实际动手时，服务端用 macOS `say`（Tingting）合成一句简短提醒，按 20ms/包注入同一会话作为"用户语音"，逼它继续：
  - **只说不动**（"我重新点…/我点窗口左上角…/我再试试…/我马上…" —— "我点/我按/我切/我来/让我/接下来我"等开头都算）：`系统提醒：别只说，快动手，别把这话打出来。`
  - **零工具却声称完成**：`系统提醒：还没操作呢，快用工具去做，别把这话打出来。`
  - **做了动作但没验证就说完成**：`系统提醒：先看最新画面确认，不行就重试，别急着说完成。`
  - **自己承认没成功就停下**（"没点中/没反应/没关掉/打不开/点错…"且本轮做过操作）：`系统提醒：没成功就继续想办法重试，别停下来。`
  - 疑问/假设句（"我可以帮你点一下，需要吗？""如果我点了没反应…"）会被排除，不误触发。
  - 每个用户回合最多强制续跑 3 次，间隔 ≥3 秒；达到上限会在悬浮球/日志提示"自动重试已达上限"。
  - 触发判定：只在模型这一轮**最后输出的是文字**（不是刚发完工具调用等结果）且包含"完成声明"或"动手承诺"时触发；
    修复了原先把"说了打算做但停在半截（例如同一个 response 里先调用工具、后说'我重新点…'"）漏掉的问题。
  - 用户真实语音的 `transcription.started` 才重置回合状态（`completed` 可能迟到，原先会误清空计数）。
  - 合成语音的识别结果不会重置当前回合状态；前端显示 `🔁 cncontrol 说要做却没动手，自动要求它继续执行（第 N/3 次）` 等提示。
  - 不是完成声明、而是询问/提议（"我可以帮你打开…需要吗？"）不会误触发。
- **可验证工具自动重试**：`screen_open_app` 若打开后前台应用不是目标，自动再试，最多 3 次；仍失败才返回 `ok:false` 与尝试次数。

## 声纹锁（仅识别机主）

- 模型：SpeechBrain `spkrec-ecapa-voxceleb`（ECAPA-TDNN，192 维声纹向量），已转换为 CoreML 并内置在 App 资源中；
  Fbank 预处理在 `tools/voiceprint.swift` 中用 Accelerate 实现，运行时完全离线、无需联网、无需安装 Python 包。
- 录入：菜单栏「录入机主声纹…」→ 连续朗读 3 段提示语（每段 2 秒），3 段特征做 L2 平均后存入本机钥匙串
  （只保存 192 个浮点数，不保存原始录音）；样本一致度过低会提示重新录入。
- 工作方式：
  - 声纹锁开启后，每次说话缓存约 1–2 秒有效语音做声纹比对（余弦相似度阈值约 0.35），通过才把整段语音发给 cncontrol；
    未通过时按 20 ms 静音帧占位，cncontrol 听不到非机主的内容，悬浮球提示「未识别到机主，已静音」。
  - 说话中每 1.5 秒左右会滚动复核；停顿超过约 0.45 秒会重新上锁，下一句话需要再次验证。
  - 开启声纹锁后，打断前的语音需要先通过声纹验证（约 0.8–2 秒），所以打断响应会比关闭声纹锁时慢一些；关闭声纹锁时为系统 AEC 全双工打断。
  - 录入、验证、阈值结果都会写入 `~/Library/Logs/cncontrol.log`（如 `voiceprint verified cos=0.78`）。
- 说明：声纹属于生物特征，适合作为"防误唤醒/只让机主使用"的便利锁，不建议作为高安全等级的唯一认证；
  环境嘈杂或感冒变声时可能误拒，可重新录入或暂时关闭声纹锁。

## 权限与状态

- **麦克风**：首次开始通话时由 App 请求（系统设置 → 隐私与安全性 → 麦克风）。
- **屏幕录制**：首次开始通话时由 App 请求；如果弹窗没有出现或未授权，到
  系统设置 → 隐私与安全性 → 屏幕录制 勾选 **cncontrol**，然后重新打开 App。
- **辅助功能（Accessibility）**：`bin/skyctl` 用 CoreGraphics `CGEvent` 发送鼠标键盘事件，
  需要 **cncontrol** 在「系统设置 → 隐私与安全性 → 辅助功能」中被勾选（若条目里出现 Python/终端也一并勾选）。
  菜单栏里「打开权限设置…」可以直接跳到该页面。未授权时 App 会提示：cncontrol 仍能看到屏幕和说话，但点击/输入会被 macOS 拦截。
- App 的本地服务会通过 `/api/config` 检查辅助功能状态并在开始通话前给出警告。

## 悬浮圆球（仅通话中显示）

- 悬浮窗已内置在原生 App 里（`tools/app.swift`），不再有单独的 悬浮球 进程，空闲时完全不显示。
- 通话接通后屏幕顶部居中显示：
  - **cncontrol 悬浮球**：参考 Freefall 的动效风格重做——毛玻璃圆盘内嵌渐变轨道机器人 Logo，外圈两条渐变轨道弧线旋转，整体有呼吸缩放/浮动、聆听脉冲环随麦克风音量响应、思考/说话时流光扫过圆盘。
  - **状态胶囊**：系统毛玻璃胶囊 + 柔和投影，`聆听中… / cncontrol 在想… / cncontrol 正在说话…` 以及通话计时；聆听时圆点呼吸，思考/说话时文字有流光效果。
  - **字幕气泡**：带小尾巴的毛玻璃气泡，用户与助手有轻微色调区分，出现/切换带弹簧缩放淡入动画；没有字幕时显示工具动作短提示胶囊。
- **点击悬浮球挂断**：悬停时悬浮球以弹簧动画放大并变为红色 `phone.down.fill` 电话图标，轨道弧线加速，同时滑出「点击挂断」红色渐变胶囊，点击后立即结束通话并隐藏悬浮球。
- 悬浮窗加入所有桌面和全屏空间，层级 `.statusBar`，并且设置 `sharingType = .none`，不会被采集进发给 cncontrol 的屏幕帧里，也不会出现在系统截图中。
- 菜单栏图标始终保留，用于开始/挂断通话、设置 API Key、切换操作权限/静音/语音、查看日志等。

## 文件说明

| 文件 | 说明 |
| --- | --- |
| `tools/app.swift` | 原生 macOS App 源码（菜单栏、悬浮窗容器、屏幕/麦克风采集、播放、声纹锁 UI、控制逻辑） |
| `tools/hud_ui.swift` | SwiftUI 悬浮球/状态胶囊/字幕气泡与动画（呼吸、脉冲环、轨道弧线、流光、毛玻璃表面） |
| `tools/voiceprint.swift` | 声纹特征提取（Fbank + CoreML ECAPA）与实时门控 VoiceprintGate |
| `tools/audio_io.swift` | 基于 VoiceProcessingIO 的全双工音频输入输出（48k 采集/AEC + 播放） |
| `tools/skyctl.swift` | macOS 鼠标/键盘/屏幕信息小工具源码 |
| `bin/skyctl` | 编译好的工具（`swiftc -O tools/skyctl.swift -o bin/skyctl`） |
| `server.py` | 本地无页面 API 服务：cncontrol WebSocket 代理、工具声明与执行调度、OCR、自动续跑 |
| `build_app.sh` | 构建 `dist/cncontrol.app`（打包 `server.py`、`bin/skyctl`、图标并 ad-hoc 签名） |
| `start.sh` | 按需构建并启动 App |
| `assets/AppIcon.icns` | App 图标（由 `assets/AppIcon-source.png` 生成） |
| `assets/AppIcon-source.png` | App 图标源图（渐变轨道机器人标志） |
| `assets/readme/logo.png` | README 顶部 Logo |
| `assets/readme/desktop.png` | README 界面预览截图 |
| `assets/EcapaEmbedding.mlmodelc` | 声纹模型（CoreML，来自 SpeechBrain `spkrec-ecapa-voxceleb`） |
| `assets/voiceprint_fbank.bin` | 声纹 Fbank 预处理用 Hamming 窗与 mel 滤波器矩阵 |
| `assets/VOICEPRINT_MODEL_NOTICE.txt` | 声纹模型来源与 Apache-2.0 许可说明 |
| `.env.example` | API Key 配置示例（可选，也可在 App 里设置） |

## 开源许可

本项目源码、构建脚本、文档和原创素材采用 **PolyForm Noncommercial License 1.0.0**（非商业许可），完整条款见 [LICENSE](LICENSE)。

- 允许个人学习、研究、测试等非商业用途。
- **未经作者书面授权，禁止任何商业用途**，包括但不限于商业产品集成、商业部署、付费服务、企业内部商业运营等。
- 如需商用，请联系仓库作者获取商业授权。
- 第三方组件例外：`assets/EcapaEmbedding.mlmodelc` 来自 SpeechBrain `spkrec-ecapa-voxceleb`，仍遵循 **Apache License 2.0**（详见 `assets/VOICEPRINT_MODEL_NOTICE.txt`）；上游模型许可证不因本项目许可而改变。

## 接口要点

- 本地服务：仅监听 `127.0.0.1` 随机端口（由 App 启动），只提供 `/api/*` JSON / SSE 接口，不再提供网页
- cncontrol 地址：`wss://openspeech.bytedance.com/api/v3/realtime`，请求头 `X-Api-Key`
- 模型：`session.create` 中 `session.model = "1.3.0.0"`
- 语音：上行 `pcm` / 16000 Hz / 单声道，每 20ms 一包 640 字节（Base64）；下行 `pcm_s16le` / 24000 Hz
- 视频：`extension.video = {frame_format: "JPEG", frame_rate: 2}`，通过 `input_image_buffer.append` 发送
  Base64 图片；屏幕模式发送整个屏幕（保持宽高比，短边 ≤720、长边 ≤1280，JPEG 约 q0.82，过大自动降质）
- 工具：创建会话时 `session.tools = [...]`；模型下发 `response.function_call_arguments.done` 后，
  执行工具并回传 `conversation.item.create`，`items[].call_id` 必须与下发的一致
- 状态机：`response.created` 进入播报态；`response.canceled`（被用户语音打断）立即停止本地播放；
  `response.done` 回到聆听态
- 协议文档：参考火山引擎 Realtime WebSocket 接口说明

## 排查

- **提示没有屏幕录制权限**：到「系统设置 → 隐私与安全性 → 屏幕录制」勾选 cncontrol，然后重新打开 App。
- **开始通话提示"辅助功能未授权"**：到系统设置 → 隐私与安全性 → 辅助功能，勾选 cncontrol（以及条目里的 Python/终端），然后重新打开 App。
- **启动就报 401/403 或握手失败**：API Key 不正确、不属于已开通 SeedRealtime 的项目，或服务未开通；
  App 弹窗会显示状态行、logid 和上游返回的 body，日志在 `~/Library/Logs/cncontrol.log`。
- **声纹锁总是提示"未识别到机主"**：先在安静环境下重新「录入机主声纹…」并靠近麦克风；悬浮窗下的提示和日志里的
  `voiceprint rejected cos=...` 可帮助判断；暂时不需要时可在菜单栏关闭「声纹锁」。
- **没声音 / 没点击**：先确认系统输出设备正常，并检查菜单栏里的「cncontrol 语音播报」「暂停 cncontrol 操作」状态；
  悬浮球下方会显示最近一次工具动作，也可以打开日志查看 `tool.call`。