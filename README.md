# DigUp-Enhanced

<p align="center">
<a href="README.en.md">English</a> · <b>中文</b>
</p>

> ⚡ **DigUp-Enhanced 是 [DigUp](https://github.com/ARahim3/DigUp)（作者 [ARahim3](https://github.com/ARahim3)）的社区增强 fork。** 它保留了原版的全部能力，并加强了文件与索引管理——搜索模式、完整磁盘目录树、索引切片、文件名过滤、以及面向国内用户的模型镜像源。一切仍然本地运行：无需账号、不上传。

## 本 fork 新增功能

- **🔎 搜索模式 / Search profiles** — 给文件夹组合命名，一键切换。只改变**搜索**集合，不碰索引；候选集在**评分前**就限定好，所以模式外的文件夹不会挤占 top-k。
- **📁 完整磁盘文件夹树 / Full disk folder tree** — 从盘符开始浏览、展开整块磁盘上的任意文件夹（点开才加载下一层，不会卡顿）。每个文件夹都能单独设置两个状态——**索引**（是否扫描保留）与**搜索**（是否出现在结果里），可以「暂停搜索、保留索引」。
- **🧩 相同内容的文件只建一份索引 / Identical files are indexed once** — 字节完全相同（同一 XXH3-128 内容指纹）的文件共享一条索引，移动/复制/改名都不会重复索引。**你的文件绝不会被改动、改名或删除。**
- **🔍 文件名过滤 / Filename filter** — 搜索框旁独立的文件名输入框（纯过滤，与语义搜索取交集），支持 `*` / `?` 通配符，可选区分大小写 / 全字匹配 / 匹配路径。
- **💾 索引切片 / Index slices** — 把某个子文件夹的索引导出为自包含 `.sqlite` 切片，可导入合并到别的电脑（路径冲突时新指纹覆盖旧路径），按引用计数清理孤儿内容。
- **👻 残留索引 / Left-behind index** — 路径已失效（拔盘、删文件夹）但索引仍在的文件夹，单独列出，可导出备份或彻底清除。
- **📡 模型下载源 / Model download source** — 首次启动时可选 huggingface.co 或 hf-mirror.com 社区镜像（Settings → General），解决国内下载难的问题。
- **✨ 找相似文件 / Find Similar** — 右键任一结果 →「Find Similar」，按语义找出内容最相近的其它文件（纯含义匹配，无需再输入查询词）。
- **🔎 以文件搜文件 / Search by a file** — 搜索栏旁的文件按钮：挑一个任意文件（**不必已索引**，也不限类型），用它的内容去搜相似文件；还能叠一段文字 prompt 做加权融合（`--prompt` / `--file-weight`）。
- **🛡️ 修复上游索引崩溃 / Fixes an upstream indexing crash** — 上游 DigUp 在 Windows / Linux 上遇到「把 `.doc` 另存成 `.docx` 的 Office 二进制（OLE2 格式）」或「网盘同步中断留下的半截 `.docx`」时，解压器（miniz）会直接崩溃，使整个索引卡在原地。本 fork 会在交给解压器前先校验 zip 文件头与中央目录结尾，把这些损坏文件当作「not a zip file」跳过，索引得以继续。此修复已回馈上游（[PR #221](https://github.com/ARahim3/DigUp/pull/221)）。

---

<p align="center"><img src="docs/logo.png" width="96" alt=""></p>

## 这是什么

DigUp-Enhanced 基于 Google DeepMind 的 [EmbeddingGemma 2](https://huggingface.co/google/embeddinggemma-2)（2026 年发布的多模态嵌入模型），用**自然语言**搜索你电脑里的文件。文字、图片、音频、视频被放到同一个向量空间里：一张「海边有只狗」的照片会贴近「a dog on the beach」这句话，一段「谈论睡眠」的录音会贴近「他们聊到睡眠的地方」。它支持 100+ 种语言，开源（Apache 2.0），7.4 亿参数，笔记本就能跑。

选定要搜索的文件夹后，它会读取其中的图片、PDF、文档、录音和视频；之后你用大白话描述要找的东西，无论文件是什么类型，它都能找到。

## 隐私

你索引的任何东西都**不会离开你的电脑**。DigUp 只在两种情况下联网：下载一次模型（约 865 MB）、每天检查一次更新。更新检查不会发送任何与你文件有关的内容，也可以关闭。无账号、无遥测。

## 安装

> [!NOTE]
> DigUp-Enhanced 只在**本仓库的 Releases 页面**发布，其他网站提供的下载都不是本项目，请勿下载。

**Windows。** 从 [Releases](https://github.com/githug2024/DigUp-Enhanced/releases/latest) 下载 `DigUp-Enhanced_0.1.0_x64-setup.exe` 并运行。它只为当前用户安装，无需管理员权限。因为安装包尚未签名，Windows 可能会提示「无法识别此应用」：点「更多信息」→「仍要运行」即可。需要 64 位 Windows 10 或 11。

> 本 fork 目前只发布 Windows 版；Mac 和 Linux 版请见上游 [DigUp](https://github.com/ARahim3/DigUp)。

之后：

1. 打开 DigUp-Enhanced。模型下载（865 MB，仅一次）期间，选定要搜索的文件夹——可以整盘，也可以只选部分子文件夹。程序会按你这台电脑的实测速度显示首次扫描所需时间。
2. 在任意应用里按下快捷键，用大白话描述要找的东西：**Ctrl+Shift+Space**。

模型下载源可在 Settings → General 里切换（huggingface.co 或 hf-mirror.com）；上游 DigUp 的自更新机制本 fork 未使用（手动下载新版即可）。

## 用法

| 快捷键 | 作用 |
|---|---|
| Ctrl+Shift+Space | 从任意应用打开搜索面板（可改） |
| ↓ ↑ | 在结果间移动 |
| Enter | 打开结果：PDF 跳到那一页、录音/视频跳到那一刻、代码在编辑器里跳到那行 |
| Space | 大图预览（移动到某条结果后） |
| Ctrl+Enter | 在文件管理器里显示该文件 |
| Ctrl+O | 在更大的窗口里做同样的搜索，带图片网格和过滤器 |

DigUp 常驻系统托盘，可以看到索引进度、暂停索引、打开设置；从开始菜单打开则显示搜索窗口。

PDF 会在支持跳页的阅读器（Edge、Chrome、Firefox、Acrobat、SumatraPDF 等）里打开到对应页码，录音/视频会在 VLC、mpv 等播放器里跳到对应时刻。

## 它读什么

只读你**选定**的文件夹：

- 图片和截图（JPEG、PNG、HEIC、WebP 等），按它们**显示的内容**搜索
- PDF，逐页读取，扫描件也支持；长文档先读前 30 页，其余等内容都进来后再补（单个文件最多 5000 页）
- 文档：txt、md、rtf、docx、odt、html 等；纯数字内容（如数据导出）只按精确文本匹配
- 表格和演示：xlsx、ods、pptx、odp，读取文本（表名/行、幻灯片文字/备注）
- 任意长度的音频：模型每 30 秒听一段，取重叠窗口，匹配定位到对应时刻
- 任意长度的视频：每几秒取一帧、每个镜头一帧，音轨同音频处理

它**从不**读密钥、证书、密码文件、`.ssh` 之类的隐藏目录、或应用与缓存的代码；会跳过疑似数据集的文件夹，也从不下载只存在于云端的文件。DigUp 只读取你的文件，**从不修改、移动或上传它们**。

## 常见问题（FAQ）

**和 Spotlight / Windows 搜索有什么区别？** 它们按文件名、文本和元数据找文件；DigUp 还按文件**显示或说出的内容**找，并带你到具体页码或时间点。两者可并存。

**为什么下载要 865 MB？** 那是模型本身：文本部分 310 MB + 图像/音频编码器 555 MB。程序本体在 Windows 上约 40 MB（自带 PDF、视频、图片读取器）。

**会不会拖慢电脑？** 只有首次扫描比较重，之后只读新文件。模型跑在独立进程里，用完就退出；搜索侧只有在你搜索时才加载。

**支持哪些语言？** 模型掌握 100+ 种语言，跨语言也能搜。但精确词匹配有两个限制：截图文字只在 Mac 上能读；中日泰等无空格语言不切分词（这不影响语义搜索）。

**怎么卸载？** Windows 上在「设置 → 应用」里卸载，勾选「删除应用数据」可一并删除模型和索引。

## 协议

MIT。基于并致谢 [EmbeddingGemma 2](https://huggingface.co/google/embeddinggemma-2)（Google DeepMind，Apache 2.0）与 [llama.cpp](https://github.com/ggml-org/llama.cpp)（MIT），以及 [Tauri](https://tauri.app)、[PDFium](https://pdfium.googlesource.com/pdfium/)、[FFmpeg](https://ffmpeg.org) 等上游项目。本 fork 沿用了原版 [DigUp](https://github.com/ARahim3/DigUp) 的 MIT 许可。

DigUp-Enhanced 与 Google、Apple、Microsoft 无关。「Gemma」是 Google LLC 的商标。
