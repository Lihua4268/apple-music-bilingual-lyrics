# apple-music-bilingual-lyrics

给 Mac 上的 Apple Music 日语歌配一份**实时跟进播放进度的中文翻译**。

可以用原生置顶毛玻璃小窗挂在屏幕角落，也可以在浏览器或终端里看；只用到 macOS 系统自带的环境，不用装任何第三方依赖。

```
♪ YOASOBI — 夜に駆ける
   THE BOOK  ·  04:19
──────────────────────────────────────────────
        抱きしめた温もりで溶かすから
▶       怖くないよいつか日が昇るまで
        一点也不害怕，总有一天太阳会升起
        二人でいよう

──────────────────────────────────────────────
01:40 / 04:19  ━━━━━━━━━━━━━━━━────────────  39%
来源：LRCLIB   ·   翻译：deepseek-chat   ·   Ctrl-C 退出
```

![网页版效果](docs/preview.png)

> **平时不用命令行？** 直接看 [怎么用（零基础）.md](怎么用（零基础）.md)，或者在访达里双击文件夹中的 **`原生悬浮歌词.command`**。

---

## 为什么做这个

从 iOS 26 开始 Apple Music 陆续加了歌词翻译，但日语歌目前只给英语翻译，没有中文；同时 Apple Music 也没有开放写入歌词的接口，外部程序没法把译文塞回它自己的歌词界面里。

能走的就只剩「旁路」这一条路：从系统里读当前放到哪首歌、第几秒，去开放歌词库抓一份时间轴，交给大模型按整首歌的语境翻成中文，再在旁边同步显示出来。

这个小工具做的就是这件事。它不碰你的音乐资料库，也不改动 Apple Music 本身，哪天不想用了把文件夹拖进废纸篓就干净了。

## 四种打开方式

| 方式 | 怎么开 | 适合什么时候用 |
| --- | --- | --- |
| **Mac 原生置顶悬浮窗** | 双击 `原生悬浮歌词.command` 或 `./bin/am-lyrics float` | 平时写代码、回消息、看网页时缩在角落挂着看（不依赖 Chrome / Edge） |
| **浏览器歌词页** | 双击 `网页歌词窗.command` 或 `./bin/am-lyrics serve` | 想连专辑封面一起大屏放着，Safari / Chrome / Edge 都能开 |
| **终端双语歌词** | 双击 `命令行歌词.command` 或 `./bin/am-lyrics sync` | 习惯一直开着终端的人，最朴素省事 |
| **导出双语 LRC** | `./bin/am-lyrics lrc` | 存成 `.lrc` 文件喂给 LyricsX 等本地歌词软件 |

## 环境要求

- **macOS**（直接用系统自带的 Ruby 和 `swiftc`，不需要装 Homebrew、Node 或任何 gem 包）
- 能连上 `lrclib.net` 抓时间轴歌词
- 一个大模型 API Key（默认配的 DeepSeek，一首歌几十行词，花销不到一分钱；不想配 Key 也可以先用免 Key 的免费机翻凑合看）

## 快速上手

```bash
git clone https://github.com/Lihua4268/apple-music-bilingual-lyrics.git
cd apple-music-bilingual-lyrics

# 1. 先拿内置演示试一下（不需要打开 Apple Music，也不消耗 API）
./bin/am-lyrics serve --demo

# 2. 填上 DeepSeek 的 API Key（保存在 ~/.am-lyrics/config.json，权限 600）
./bin/am-lyrics config set api_key sk-xxxxxxxx
#    如果暂时不想配 Key，后面命令加上 --translator mymemory 也能跑

# 3. 启动原生置顶悬浮窗（或者用 serve 开网页版、sync 开终端版）
./bin/am-lyrics float
```

第一次连接真机播放时，macOS 会弹窗问「**想要控制“音乐”**」，点**允许**。如果手滑点错了，去 `系统设置 → 隐私与安全性 → 自动化` 里把对应终端程序下面的「音乐」勾上，或者在终端跑一次 `tccutil reset AppleEvents` 让它重新弹窗。

首次启动原生悬浮窗时，程序会在后台调用系统 `swiftc` 编译一个一百多 KB 的小辅助程序（大约两三秒，编好后缓存在 `~/.am-lyrics/bin/`，以后再开就是秒出）。

如果想在任意目录直接敲 `am-lyrics`：

```bash
ln -sf "$PWD/bin/am-lyrics" /usr/local/bin/am-lyrics
```

---

## 悬浮窗与网页版的细节

最开始只做了浏览器的画中画小窗，实际天天挂在桌面上用下来发现两个挺别扭的问题：一是 Safari 不支持文档画中画，非得开个 Chrome 或 Edge；二是日常挂悬浮窗一般都会缩到不超过屏幕五分之一，原来一屏塞五七行双语歌词，窗口一缩字就小得费眼，按钮和进度条反而占了半壁江山。

所以后来补上了 **Mac 原生毛玻璃置顶窗**，并在「专辑模式」「歌词模式」之外专门加了一档**「悬浮模式」**：

- **悬浮模式（单行大字）**：专门给缩小后的小窗准备的。舞台上只留**当前正在唱的这一句**（一行日文 + 一行中文，间奏时居中亮三颗呼吸圆点），按钮全部收进鼠标移上去才露头的顶栏微缩胶囊里，鼠标一移开 0.2 秒就退干净，底下只留一条 `2px` 的细线提示整首歌走到哪了。默认 `540 × 126` 大小（大概占屏幕面积的 5%，还能继续往小缩），字号能维持在三十多到四十多像素，遇到特别长的句子会单独把那一句的字号收一点铺满横宽，不会上下裁掉半截。
- **锁定与鼠标穿透**：原生悬浮窗启动后，屏幕右上角菜单栏会多一个 `♪` 图标。摆好位置后点「锁定穿透」，鼠标点击就会直接穿过歌词落到底下的窗口上，完全不挡干活；想挪位置或调参数时再去菜单栏 `♪` 解锁。背景也可以在「封面流体染色」和「透明桌面毛玻璃」之间切。
- **专辑模式 & 歌词模式**：窗口拉大看的时候，按 `M` 键（或在设置面板的「视图模式」里）可以切回左边大封面 + 右边多行歌词的**专辑模式**，或者纯居中的多行**歌词模式**。

![专辑模式](docs/preview-album.png)

![置顶小窗](docs/preview-pip.png)

![设置面板](docs/preview-settings.png)

视觉上尽量照着 Apple Music 自己的呼吸感去调，没有用那种一到时间硬跳一下的做法：

- **背景与暂停省电**：取当前专辑封面缩小到 1/16 分辨率后做流体混色再由 GPU 放大，出来的柔化过渡和原版很接近，但显卡开销极低；歌曲暂停或切到后台标签页时，渲染循环直接停到 `0fps`，不白跑风扇。
- **景深与阻尼滚动**：不是把非当前行全都糊成同一种灰，而是离当前句越远模糊度慢慢加深，紧挨着的下一句只做很轻的柔焦，眼睛余光刚好能提前瞄到下一句词；滚动用了过阻尼二阶弹簧，快歌连续换句不顿挫，慢歌停稳不乱晃。日文做了 `NFC` 归一化与行尾标点禁则，避免浊音点脱落或句末括号孤零零掉到下一行开头。
- **字体**：中文走 macOS 自带的苹方 `PingFang SC`，日文优先走 `Hiragino Sans`（ヒラギノ角ゴ），不用额外装字体。

### 顺手的小交互

在实际听歌过程里慢慢加了几个每天都会用到的交互：

- **单击歌词跳进度**：看到哪句想重听，直接**单击那句歌词**，`Music.app` 就会跳到对应位置唱（在单行悬浮模式下用滚轮前后翻句预览时，单击预览句也能直接跳过去）。进度条本身目前保持纯展示，免得挪窗口时误触。
- **双击中文直接改译文**：歌词这东西多义词和省略太多，再好的模型偶尔也会翻出一两句不够贴切的话。不用去翻缓存目录，直接在界面上**双击那句中文**就能原地编辑，按 `Enter` 回车立刻写回本地缓存，以后再放到这首歌永远按你改过的词显示（按 `Esc` 放弃修改）。
- **错轴换源与 `0.1s` 微调**：社区上传的 LRC 偶尔会有错轴（比如我们测试《BLACK SHOUT》时就撞见过一条越唱越快、到副歌抢跑一秒半的野生轴）。现在除了打分器会自动压制纯罗马音稿和伪伴奏稿、优先挑带官方段落结束标记的轴之外，万一还是碰上对不准的词，打开设置点一下 **「重新查找歌词」** 就会自动排除刚试过的版本、换 LRCLIB 上的下一条候选；如果只是整首固定快一点或慢一点，按键盘上的 `[` 或 `]` 就能以 `0.1s` 为步长实时微调。

常用快捷键汇总：

| 操作 | 说明 |
| --- | --- |
| 单击歌词 | 让 `Music.app` 跳到这一句的时间点 |
| 双击中文译文 | 原地修改这句翻译，`Enter` 保存，`Esc` 取消 |
| 滚轮 / 触控板滑动 | 多行模式下自由上下看词；悬浮模式下逐句前后翻看（停手 2.8 秒自动回正） |
| `M` | 在「专辑模式 → 歌词模式 → 悬浮模式」之间循环切换 |
| `[` / `]` | 歌词延后 `0.1s` / 提前 `0.1s` |
| `+` / `-` | 放大 / 缩小字号（设置里点「自动」恢复自适应） |
| `↑` / `↓` | 调整多行模式下一屏显示几行（3 / 5 / 7 / 9 / 11 行） |
| `F` / `Esc` | 全屏切换 / 关掉设置弹窗或浏览器小窗 |

---

## 全部命令

| 命令 | 作用 |
| --- | --- |
| `am-lyrics float` | 起服务并直接弹出 Mac 原生置顶毛玻璃悬浮窗 |
| `am-lyrics serve` | 起本地网页版歌词窗（默认 `http://127.0.0.1:8777`） |
| `am-lyrics sync` | 在终端里实时显示中日双语歌词 |
| `am-lyrics lrc` | 导出当前歌曲双语 `.lrc`，默认写到 `~/Music/Lyrics` |
| `am-lyrics now` | 打印当前正在播的歌名、歌手与进度 |
| `am-lyrics find` | 按 `--track` / `--artist` 手动查词并测试翻译 |
| `am-lyrics cache [status\|slim]` | 看本地缓存占了多大空间，或调用系统 `sips` 给历史封面大图瘦身 |
| `am-lyrics doctor` | 自检环境：权限、Swift 原生组件、LRCLIB 网络、翻译 Key |
| `am-lyrics config` | 查看或修改配置 |

常用参数：

```bash
--translator deepseek|openai|mymemory|none
--model deepseek-chat
--base-url https://api.deepseek.com
--key sk-xxx
--lang zh-CN           # 繁体可设 zh-TW，英文设 en
--no-translate         # 只看日文原文
--demo                 # 用内置假播放器演示，不碰 Music.app
-v                     # 打印调试日志
```

如果想接本地跑的 Ollama / LM Studio，直接走 OpenAI 兼容参数就行：

```bash
./bin/am-lyrics float --base-url http://127.0.0.1:11434/v1 --model qwen2.5:7b --translator openai --key ollama
```

## 导出双语 LRC 给 LyricsX

```bash
./bin/am-lyrics lrc                      # 导出当前正在放的这首
./bin/am-lyrics lrc --out ~/Music/Lyrics # 指定目录
./bin/am-lyrics lrc --style stack        # 原文和译文拆成同时间戳的两行
```

默认 `inline` 格式长这样，指给 LyricsX 的本地歌词目录就能直接认：

```text
[00:30.40]「さよなら」だけだった  ｜  只有一句"再见"
```

---

## 背后是怎么跑的（以及怎么少打扰 `Music.app`）

早期用 `osascript` 高频轮询 `Music.app` 时有个隐患：Apple Event 每次都要过一遍 `Music.app` 主线程，问得太勤不仅费电，戴蓝牙耳机切歌那一下如果正好撞上提取几百 KB 的专辑封面，极端情况下甚至会干扰音频路由握手。所以现在这套机制特意把动静压到了最小：

1. **零轮询听广播**：默认编译启用 Swift 辅助进程后，直接订阅 macOS 系统的 `com.apple.Music.playerInfo` 分布式通知。暂停或没放歌时**一次 `osascript` 都不会调**；切歌、暂停、恢复的瞬间由系统广播直接唤醒并通过 `SSE` 推给前端，平时播放中只隔 5 秒做一次极轻量的单字段进度核对，中间全靠前端单调时钟平滑插值（并扣除了约 `0.12s` 的 CoreAudio 输出延迟）。
2. **避开切歌高峰取封面**：切歌后先用本地已缓存的封面秒切背景；没缓存过的新歌会故意等 2.5 秒、避开蓝牙耳机重连窗口再去取封面，拿到超过 `350 KB` 的大图自动用系统 `sips` 压到 `720px` JPEG 存盘。
3. **就近优先翻译**：抓到日文轴（通常不到半秒）立刻先上屏显示；随后把当前播放位置前后 9 行单独打包发第一次请求，**大约 1 秒左右眼前正在唱的这几句就会浮现出中文**，剩下的行再按离当前位置的远近分成小批并发补齐。中途切歌会立刻停掉没发完的批次，已经译出来的部分也会如实存盘，下次再听到只补漏掉的行。

| 阶段 | 大致耗时（以 60 行词为例） |
| --- | --- |
| 日文歌词上屏 | 约 0.1–0.8 秒（查 LRCLIB） |
| 当前正在唱这句出中文 | **约 0.6–1.2 秒** |
| 整首歌全部翻完 | 约 3 秒 |
| 下次再放到同一首歌 | **0 秒**（全走 `~/.am-lyrics/cache/` 本地缓存，不再花 Token） |

## 配置文件与环境变量

配置文件在 `~/.am-lyrics/config.json`（自动设为 `600` 仅当前用户可读）：

| 键 | 默认值 | 说明 |
| --- | --- | --- |
| `translator` | `deepseek` | 翻译后端（`deepseek` / `openai` / `mymemory` / `none`） |
| `base_url` | `https://api.deepseek.com` | 任意 OpenAI 兼容接口地址 |
| `model` | `deepseek-chat` | 模型名 |
| `api_key` | 空 | API Key（也可不落盘，走环境变量） |
| `target_lang` | `zh-CN` | 目标语言 |
| `artwork` | `true` | 是否提取专辑封面做流体背景 |
| `poll` | `1.0` | 无 Swift 环境退回传统轮询时的间隔秒数 |
| `port` | `8777` | 本地网页服务起始端口（被占用会自动顺延） |
| `lrc_dir` | `~/Music/Lyrics` | `.lrc` 导出目录 |
| `lrc_style` | `inline` | `inline` 或 `stack` |

环境变量优先级高于配置文件：`DEEPSEEK_API_KEY`、`OPENAI_API_KEY`、`AM_LYRICS_TRANSLATOR`、`AM_LYRICS_MODEL`、`AM_LYRICS_BASE_URL`、`AM_LYRICS_LANG`、`AM_LYRICS_HOME`。

## 已知局限

- 只能旁路同步显示，没法改写 Apple Music 窗口内部自带的歌词视图。
- 歌词全靠 [LRCLIB](https://lrclib.net) 社区曲库：常见日音、动画与乐队曲目覆盖挺全，但太冷门的同人曲、刚发的新单曲或纯音乐可能查不到。
- 只针对 macOS 自带的 `Music.app` 做了适配，不支持 Windows / iOS / Spotify。
- 歌词来自社区开放库，工具仅作本地实时同步与个人听歌学习使用，请勿将导出的歌词用于公开二次分发。

## 开发与自测

```bash
ruby -w test/smoke.rb   # 离线冒烟测试（不联网、不启动 Music.app）
```

目录结构：

```text
bin/am-lyrics                            命令行入口
lib/am_lyrics/apple_music.rb             Music.app 状态读写、跳转与内置 DemoPlayer
lib/am_lyrics/native.rb                  Swift 原生辅助进程按需编译与生命周期管理
lib/am_lyrics/native/am_companion.swift  系统播放通知监听 + 原生置顶毛玻璃悬浮窗 & 菜单栏 ♪
lib/am_lyrics/lrclib.rb                  LRCLIB 检索、罗马音过滤、轴质量打分与候选轮换
lib/am_lyrics/lrc.rb                     LRC 解析与双语导出
lib/am_lyrics/translator.rb              DeepSeek / OpenAI 兼容接口 / MyMemory 分批并发翻译
lib/am_lyrics/library.rb                 歌词、断点续译、手改译文与封面瘦身缓存层
lib/am_lyrics/renderer.rb                终端双语界面渲染
lib/am_lyrics/server.rb                  本地 HTTP / Gzip / SSE 推送 / 反向跳转服务
lib/am_lyrics/web/index.html             单文件网页端（专辑 / 多行歌词 / 单行悬浮三模式）
```

## License

[MIT](LICENSE)
