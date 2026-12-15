# WebKit 更新与发布

WebKit 1.14.0 起，设置中的「自动检查更新」默认开启。启动 20 秒后检查上次成功查询时间，每小时复查一次是否已满一天。手动检查绕过时间间隔。自动检查只提示更新，安装由用户决定。

「接收 Beta 版本更新」默认关闭。1.14.5 仍只查正式版。首次体验 1.15.0 Beta 1 需要从 [GitHub Releases](https://github.com/CLaSLoVe/Calm-Agent/releases) 手动下载，退出旧进程再打开。需要持续收到测试更新时，在通用设置中开启该选项。两条通道共享用户数据，安装前建议备份。关闭开关不会降级，之后等待版本不低于当前版本且构建号更大的正式版。

正式通道查询 GitHub 最新正式版，沿用 [WebKit 清单](https://github.com/CLaSLoVe/Calm-Agent/releases/latest/download/Ferrila-WebKit.xml)。开启 Beta 会立即检查一次，并允许检查最近 100 条发布中的预发布版本。仅接受同仓库、标签与预发布标记一致、具有 WebKit 清单和对应安装包的候选版本。更新器在版本兼容的候选中比较构建号。Beta 清单取自对应标签，不能用 API 返回的任意下载地址替代。Sparkle 按通道过滤并验证清单和归档签名。若有任务正在运行，可稍后到通用设置点「更新并重启」。

## 制作下一版

1. 两条通道共用构建号。核对远端两个通道已发布的最高构建号，在[构建脚本](../../scripts/build.sh)中把 CURRENT_PROJECT_VERSION 设为更大的整数。MARKETING_VERSION 保留三个数字段。测试版设置 beta_number 为正整数，标签形如 v1.15.0-beta.1。转正式版时设为 beta_number=""，标签形如 v1.15.0，并使用更高构建号。构建还会检查本地上一个安装包，实际构建号可能更大。
2. 按项目要求先备份，再执行下列命令。最后一个参数是不存在或空的输出目录。正式构建使用本机发布身份。对外发布前需另外核实 Developer ID 签名与公证，并在干净设备上测试升级及回退。

    python3 scripts/app_backup.py dist/Ferrila-WebKit.app
    scripts/build.sh Release
    codesign --verify --deep --strict dist/Ferrila-WebKit.app
    python3 scripts/webkit_updates.py package dist/updates/new

3. 打包工具使用钥匙串中账号为 app.orvlet.desktop.WebKit.updates 的专用密钥签名，并验证清单及归档。保管好该签名身份。公钥与内置身份不匹配时，打包工具会退出。不要在项目中保存私钥。
4. 在 [Calm-Agent 发布页](https://github.com/CLaSLoVe/Calm-Agent/releases) 建立独立标签和草稿，加入原样生成的 ZIP 和 Ferrila-WebKit.xml。测试版清单必须带 sparkle:channel 的 beta 值，GitHub 发布必须标记 Pre-release，禁用 Latest。正式版清单使用默认通道。发布后核对两条通道、下载文件的散列和签名。打包脚本仅生成本地文件。
5. 从上一版检查安装、重启、任务数据及权限。排查断网、签名被破坏、版本回退和正在运行的任务，原应用应保持可用。新版本号和安装路径均要通过真实安装后确认。

依赖来自 [Sparkle 2.11.0](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.0)。脚本固定归档哈希并仅为 WebKit 版嵌入框架。安装使用[沙盒安装服务](https://sparkle-project.org/documentation/sandboxing/)，清单和归档按 [Sparkle 签名选项](https://sparkle-project.org/documentation/customization/)校验。
