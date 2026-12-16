![Ferrila 菲莉拉，桌上放着一杯热茶，正在用笔记本电脑工作](docs/brand/ferrila-banner.png)

<h1 align="center"><sub>ChatGPT → Codex → Grok&nbsp;Bot →</sub> <strong>Calm&nbsp;Agent</strong></h1>

<p align="center">一种全新的人与 Agent 交互范式。</p>

<p align="center">macOS · <a href="https://github.com/CLaSLoVe/Calm-Agent/releases/download/v1.15.0/Ferrila-WebKit-1.15.0-78.zip">下载 Mac 版</a> · <a href="https://claslove.github.io/Calm-Agent/?lang=zh#watch">观看 57 秒演示</a> · <a href="https://claslove.github.io/Calm-Agent/?lang=zh">产品介绍</a> · <a href="#开始使用">开始使用</a> · <a href="README.md">English</a></p>

## 一句话，把需求变成可交互的桌面卡片。

任务在后台持续运行，安静地收在屏幕边缘，需要时看一眼、随手调整。

- **输入需求**　<kbd>⌥</kbd> + <kbd>空格</kbd> 唤起，长按语音输入，<kbd>→</kbd> 补全，<kbd>↓</kbd> 选择，<kbd>回车</kbd> 执行。
- **操作卡片**　点击胶囊展开，拖出独立悬浮。拖出胶囊或点击卡片左上角时，按住 <kbd>⌘</kbd> 关闭，按住 <kbd>⌘</kbd> + <kbd>Shift</kbd> 移入回收站，3 秒内可撤销。

---

**放点爵士乐，调出色轮，再设一个 40 秒的专注计时。**

<p align="center">
  <a href="https://claslove.github.io/Calm-Agent/?lang=zh#watch"><img src="docs/assets/ferrila-create.gif" width="720" alt="桌面上依次出现音乐播放器、色轮和专注计时器。"></a>
</p>

**拖动演出照片，同时预览竖版海报和方形缩略图。**

<p align="center">
  <a href="https://claslove.github.io/Calm-Agent/?lang=zh#watch-14"><img src="docs/assets/ferrila-refine.gif" width="720" alt="在实时裁剪工具里调整照片，两种构图同步更新。"></a>
</p>

**让 Ferrila 查引文出处，你继续给幻灯片排版。**

<p align="center">
  <a href="https://claslove.github.io/Calm-Agent/?lang=zh#watch-30"><img src="docs/assets/ferrila-source.gif" width="720" alt="Ferrila 找到 Mark Weiser 1991 年的文章，用户把引文信息贴回幻灯片。"></a>
</p>

*动图节选自 [57 秒模拟桌面演示](https://claslove.github.io/Calm-Agent/?lang=zh#watch)，已加速。点击动图可从对应片段开始观看有声原片。*

## 为什么叫 Calm Agent？

有些任务只需偶尔看一眼，有些想法得亲手试过才清楚。哪些事交给 Agent，哪些事自己来，你可以边做边定。

## 开始使用

<details>
<summary>在 Mac 上设置 Ferrila</summary>

Ferrila 的 WebKit 版需要 macOS 14 或更高版本。拿到安装包后，解压并将 `Ferrila-WebKit.app` 拖进「应用程序」。此版本使用本地签名，尚未经过 Apple 公证。

1. 在 Ferrila 的 **Settings → Models** 里填入 OpenAI API 密钥。如果看不到密钥框，按住 <kbd>⌥</kbd> 选择 **GPT**。其他服务商选 **Custom**。
2. 点击 **Test connection**，连接成功后点击 **Save changes**。
3. 按 <kbd>⌥</kbd> + <kbd>空格</kbd>，输入「做一个能显示十六进制色值的色轮」并按回车。点选颜色，查看对应的色值。

</details>

<details>
<summary>数据与费用</summary>

Ferrila 把卡片和对话保存在这台 Mac 上。处理请求时，它会把相关内容发给你配置的模型服务。API 密钥以明文保存在仅当前用户可读写的本地文件中。

即使没有按下回车，后台预判、排序和记忆整理也可能产生 API 费用。详情见[隐私说明](PRIVACY.md)和[模型设置](docs/model-connections.md)。

</details>

<details>
<summary>从源码构建 WebKit 版</summary>

安装 Xcode 和 Python 3，在仓库根目录运行以下命令。构建脚本会在本机签名，生成的应用未经 Apple 公证。

```sh
./scripts/build.sh Release
open dist/Ferrila-WebKit.app
```

</details>
