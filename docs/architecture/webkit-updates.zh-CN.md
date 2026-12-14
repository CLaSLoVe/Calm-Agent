# WebKit 更新与发布

WebKit 1.14.0 起，设置中的「自动检查更新」默认开启。启动 20 秒后检查上次成功查询时间，每小时复查一次是否已满一天。查询 GitHub 最新正式版时不用用户令牌。预发布、失败响应以及其他构建渠道均不能触发安装。自动检查不自动安装。手动检查绕过时间间隔，读取同一发布源。

GitHub 版本信息只用于发现更新。Sparkle 固定读取 [WebKit 清单](https://github.com/CLaSLoVe/Calm-Agent/releases/latest/download/Ferrila-WebKit.xml)，验证清单和归档的 EdDSA 签名，按构建号判断是否更新。若有任务正在运行，在重启前可以延后，回到通用设置点「更新并重启」。旧版需要手动安装一次带更新器的版本。

## 制作下一版

1. WebKit 发布构建会读取上一个本地正式包并递增构建号。在其他机器发布时，在[构建脚本](../../scripts/build.sh)中把 CURRENT_PROJECT_VERSION 的下限设为高于此前发布的构建号。更新 MARKETING_VERSION，标签采用 v 加三段版本号。
2. 按项目要求先备份，再执行下列命令。最后一个参数是不存在或空的输出目录。正式构建使用本机发布身份。对外发布前需另外核实 Developer ID 签名与公证，并在干净设备上测试升级及回退。

    python3 scripts/app_backup.py dist/Ferrila-WebKit.app
    scripts/build.sh Release
    codesign --verify --deep --strict dist/Ferrila-WebKit.app
    python3 scripts/webkit_updates.py package dist/updates/new

3. 打包工具使用钥匙串中账号为 app.orvlet.desktop.WebKit.updates 的专用密钥签名，并验证清单及归档。保管好该签名身份。公钥与内置身份不匹配时，打包工具会退出。不要在项目中保存私钥。
4. 在 [Calm-Agent 发布页](https://github.com/CLaSLoVe/Calm-Agent/releases) 建立对应版本草稿。一次加入生成的 ZIP 和 Ferrila-WebKit.xml，保持文件名及内容不变。核对资产可以访问后再发布为最新稳定版。打包脚本仅生成本地文件。
5. 从上一版检查安装、重启、任务数据及权限。排查断网、签名被破坏、版本回退和正在运行的任务，原应用应保持可用。新版本号和安装路径均要通过真实安装后确认。

依赖来自 [Sparkle 2.11.0](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.0)。脚本固定归档哈希并仅为 WebKit 版嵌入框架。安装使用[沙盒安装服务](https://sparkle-project.org/documentation/sandboxing/)，清单和归档按 [Sparkle 签名选项](https://sparkle-project.org/documentation/customization/)校验。
