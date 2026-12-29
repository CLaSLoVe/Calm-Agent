# 隐私说明 · Privacy

## 中文

**默认行为与授权。** 首次启动可集中启用日常权限，也可跳过。启用后，按你的指令打开应用、切换前台和调整窗口无需逐次确认。授权在重启后保留，可在 Data → 功能与权限 或系统设置中撤销。Computer Use 默认关闭，单独开启后仍会在接管前征求确认。配置模型后，后台预测、排序、记忆整理都可能产生 API 费用。请避免输入机密信息，并查看服务商的数据保留政策。Data → 功能与权限 可管理云端补全和本机 Agent 连接。当前 WebKit 版已暂停跨应用选区读取和选区预判。旧设置和授权保留在本机，暂停期间不生效。

**模型会收到什么？** 处理自然语言请求或生成界面时，Ferrila 会将相关请求、对话、任务状态、生成的代码和所需的网页内容发送给你在设置中选择的模型服务。内容可能包括网页标题、地址、文字和操作按钮；WebKit 版启用视觉输入后，发送任务网页截图前会显示图片和接收模型。确认的图片只用于下一轮判断。macOS 版会把相关的自定义提示词正文发给所选主模型。清除 Agent 记忆会保留这些文件。请留意所使用模型服务的隐私政策。

**卡片何时调用模型？** Ferrila 用本机样例检查卡片的处理步骤。点击发送后，该步骤的文字、重新编码的图片、前一步结果和已启用的上下文会发给「设置 → 模型」中当前使用的服务。密钥由本机宿主保存和使用，不交给卡片脚本。切换模型配置后不会自动发送原配置的对话历史。模型调用可能产生费用。发送前请移除敏感内容。详见[卡片模型接口](docs/card-model.zh-CN.md)。

**WebKit 工具如何接收图片和文件？** 在工具里按 ⌘V 或拖入文件时，Ferrila 会将内容交给对应的输入区。普通工具无法接收时，Ferrila 会提示你，剪贴板保持不变，也不会自动添加附件。指令栏、文件集合和明确使用附件的工作流仍可保存本机附件。剪贴板图片会重新编码，文件输入可收到文件名、类型和原始内容。随图片附带的剪贴板文字、来源链接和本机路径不会传入。使用工具的粘贴按钮时，按当前授权设置确认。

**在 macOS 上打开应用或调用 Codex 时会发送什么？** 明确的应用名在本机匹配。需要判断意图时，选用的 Decision 服务可以收到经过筛选的请求和公共应用名称选项。已安装应用的清单和路径保存在本机。编程任务可交给已登录的 Codex CLI，使用其账户处理请求。同一任务的后续请求可带上经过筛选的近期对话。生成的文件保存在 Application Support/Orvlet/Codex 下各任务自己的目录中。

<!-- webkit:experiment -->
**实验版音乐。** 使用 Jamendo 时，Ferrila 会把 Client ID 和搜索词、音乐标签或曲目标识发送给 Jamendo。自动选择曲库时也可能向 YouTube 搜索。

<!-- webkit:standard -->
**WebKit 正式版如何检查更新？** 默认每天向 GitHub 查询公开的正式版本。有更新清单时，Sparkle 会从 GitHub 获取签名清单，安装前校验下载包。请求会向网络服务暴露 IP 地址和常规客户端信息。更新检查不发送任务、对话、模型密钥或个人文件。可在通用设置中关闭自动检查，或随时手动检查。安装和重启由你决定。

**搜索和下载会发送什么？** 网页搜索默认把经过筛查的公开查询发给 Exa，图片搜索默认使用 Openverse。可以在高级设置中选择其他服务，自己的密钥按模型密钥的方式保存在本机。打开结果和下载文件会单独联系相应的来源。Auto Review 对普通公开读取和已授权范围直接放行。需要判断可逆窗口操作或在选定目录内创建空目录时，可向已配置的决策服务发送经过筛查的指令、动作和目标名称。未授权的外部写入和未知效果需要你确认。你可以在高级设置撤销记住的具体请求，或改用 Ask Every Time。公开依赖按摘要缓存。项目文件及输入在运行时单独暂存，项目可在自己的界面里读取本次输出。

**WebKit 版怎样组合工具？** Agent、卡片和本地程序可向宿主请求工具。程序能使用指定输入、前一步的结果或临时文件引用。卡片预览使用虚构数据。涉及服务调用的按钮须由你触发。宿主会在发送动态数据前展示目标和内容，服务返回的文件可逐次确认转发，明确保留在本机的文件无法由此发送。请在允许前检查来源、目的地和参数。凭据由宿主按注册的地址、端口、路径及方法添加。

**本机服务可以看到什么？** 你允许的请求可发往本机回环地址的指定端口。公开服务使用 HTTPS。每次授权可以包括按指定条件、间隔和时长查询状态。撤销权限或停止任务会阻止后续查询。已经发出的操作可能仍在服务端执行。文件可保存到你选择的目录，写入后由宿主回读核对。

**怎样接入扩展？** 自行添加的 MCP 服务支持本机回环 HTTP 或公开 HTTPS。Ferrila 可向配置的地址请求能力清单。经筛查的能力名称、描述和参数结构可交给模型。首次执行前会显示服务地址、操作名和参数。可以仅允许一次，或记住这项具体请求。更改服务、操作、参数或工具结构需要重新批准。删除服务会撤销相应授权。服务自身的访问权限由其运行环境决定。模型可收到经筛查的文本、结构化结果和文件引用。WebKit 版读取服务返回的资源链接时会单独确认，并交由原服务读取。请只配置可信服务，不要向其提交敏感内容。

**本机编程会发送哪些信息？** Ferrila 默认使用已配置的模型规划任务。在支持的 Mac 上，模型生成的 Python 程序在独立临时目录里运行，可使用随包标准库和项目固定的依赖，不能直接联网、启动子进程或读取个人目录。未使用附件时，模型可收到经过敏感信息筛查的有限控制台输出。程序一旦获得本次提交附件的只读副本，后续控制台内容便不再发送。任务也可以在同一隔离目录逐步运行系统命令。已保存的本地程序按下按钮时读取当前输入和附件副本，原文件名只传给本机程序。执行状态、模型指定的交付文件名和通过的检查说明可用于验收。已交付文件保存在本机。拖出会产生临时副本，运行中的应用会在十分钟后尝试清理。

**什么留在本机？** Finder 的用户内容目录只提供卡片、附件、文档和保留成果的副本。手动修改这些文件不会自动同步回卡片。模型、搜索和服务密钥按账户保存在本机的 Application Support/Orvlet/Private/credentials-v1.json，只有当前用户可读写（目录 0700、文件 0600），正常运行不访问 Keychain。这是本地明文存储，不是加密保险库；密钥不写入源码或安装包。设置、每个任务最近 500 条对话及其归属、任务记录、最近访问的网页、生成的界面及其代码和输入状态保存在本机。卡片管理器会在本机保存缩略图，其中可能包含卡片里显示的内容。移入回收站时保留缩略图，永久删除卡片时一并清除。计算按钮在独立的 JavaScript 进程中运行，不接触模型密钥，也不直接访问文件、终端或网络；选择交由 Agent 继续处理的操作时，相关状态和输入会发送给模型。持续时钟、经过时间、周期计算和计时更新、直接播放控制、窗口移动和透明度变化本身不调用模型。

**按习惯排序会发送什么？** 打开、操作及拖动的衰减统计保存在本机；手动排序优先。根据所选配置，后台排序可向 OpenAI（api.openai.com）或 Jev（api.typesafe.ai）发送匿名任务类别、播放／计时／完成状态和汇总习惯分数。排序不发送任务标题、网页内容、网址或聊天记录。没有可用密钥或网络时使用本地排序，直接控制无需等待模型。

**请求如何分流？** Ferrila 可把经本地筛选的短请求发给与主模型配套的 GPT Decisions 或 Jev。选择卡片时，服务可收到临时代号、类别、播放状态，以及通过筛选的标题、用途或指标标签。批量修改时，它也可以根据图表类型和字段描述判断哪些卡片已经满足要求。具体读数、图表数据、界面代码和聊天历史留在这次判断之外。长文本和明显含有凭据或敏感信息的请求会跳过分流。服务不可用或判断不确定时，由主模型处理。后台排序仍使用匿名汇总数据。

**对话记忆与网站经验怎么保存？** Ferrila 在对话超过 12 条时整理较早的消息，每天跨过本地零点后也会整理各任务前几天尚未处理的消息，包括短对话。启动或唤醒时会补跑。后台整理可将同一任务的非敏感片段发送给配置的主模型，提取仍然有效的要求和决定，不会因此删除聊天记录。任务记忆及其来源保存在本机 SQLite 中，后续处理该任务时会选取相关条目。网站经验记录指定入口的访问结果、访问方式和时间，可供今后访问同一入口时参考。访客会话的登录状态只存在内存中。网站经验不保存密码、验证码、Cookie 或页面原文。Jev 分流和智能排序不会收到任务摘要或网站经验。

在卡片管理页删除预装卡会移除该实例及其修改，删除状态保存在本机。清除 Agent 记忆会清除项目的使用状态，已删除的预装卡仍不显示。「Reset App」执行同样的记忆清理，并恢复随包预装卡的默认版本。两项操作都保留设置和本机凭据。

在设置的本地数据页选择「Review memory」可以查看和忘记单条记忆。清除任务对话也会清除它的任务记忆及它贡献的网站经验。清除最近页面会清除网站经验，清除所有对话会清除所有对话衍生的记忆。

**macOS 记忆召回。** 小规模任务记忆直接进入模型上下文。超出预算时，系统在本机用句向量选择相关片段，向量只在内存中缓存。系统没有对应语言的模型或计算超时时，只提供预算内的记录。

**macOS 听写与预测。** 按住唤出快捷键会临时录音，松开后使用配置的 OpenAI 官方密钥发送给 OpenAI 转写。按 Esc 取消。Ferrila 在读取录音准备上传后或取消时删除临时文件，识别文字会填入可编辑的草稿。预判由语言模型根据当前情境生成。支持的 Mac 可使用 Apple 设备端模型。云端补全默认关闭。开启学习并选择 OpenAI 配置后，可在 Settings → Data → 功能与权限 单独开启。开启后，OpenAI 可收到不超过 160 个字符的合规草稿、界面语言、本地时间、经筛选的任务标题、类型与状态、近期操作结果和使用次数。空输入唤起时，即使没有选区或辅助功能权限，模型也可根据 Ferrila 内的活动数量、分时段使用习惯、近期计时时长分布和各类建议的采纳、忽略及删除次数生成建议。在 Ferrila 内使用网页选区时，每次发送原文都需要确认。预判请求不包含窗口标题、历史指令原文、剪贴板或截图。隐私筛选无法识别所有敏感内容。默认开启个性化，升级时保留此前停用学习的选择。Data → Reset personalization 可重置指令、窗口偏好和排序习惯，不删除对话或手动排序。

**阅读卡片。** 提交翻译、总结、润色或解释请求时，Ferrila 会向配置的模型发送请求和相关对话。针对选区或页面的提问可包含当前 Ferrila 文档里的选中文字或可读正文。回答随任务保存。折叠独立窗口时，卡片回到胶囊。关闭卡片会保留项目数据。移入回收站后，任务、对话和附件仍保存在本机，不会自动清空。可在任务历史的回收站中恢复或永久删除。清除全部聊天记录也会清除回收站中的对话。

**公开数据查询。** 刷新数据卡时，Ferrila 可以直接请求公开 HTTPS 接口。查询地址会发给数据源，字段、计算输入和结果随任务保存在本机。

**网页和日历呢？** 原网页会正常联网并使用 Cookie。用户安装的扩展可按获准的权限读取网页和联网。内置 Chromium 默认使用临时会话，退出后清除该会话的网站登录。主动开启“记住网站登录”后，Chromium 才使用受 macOS 钥匙串保护的持久配置。广告过滤不能阻止所有追踪。首次设置时可申请日历自动化和日历完整访问，用于检查重复、创建并核对日程。WebKit 版可以在你确认后查询指定时间段的日程、修改或删除选中的单次日程。修改有参与者的日程可能通知对方。关闭结果卡片不会删除事件。

**故障诊断保存什么？** 本机最多保留 600 条诊断事件，包括请求阶段、耗时、错误类别、模型与服务主机名、用量及任务标识。可在 General → Advanced 复制，分享前请检查内容。它们不包含对话内容、网页地址、生成代码、输入值或密钥。

<!-- webkit:experiment -->
**TraceLab 实验日志。** 仅 Ferrila 实验版提供此功能，默认关闭。征得记录对话正文的同意后，主试可在 Settings → Data 开始记录。每次在本机新建两份 JSONL。对话文件保存提问和回答原文，可能包含未完成的答复或错误提示。事件文件保存时间、事件、随机编号，以及可获得的窗口位置和接口用量。另行勾选问答摘要后，事件文件还会记录可与已知题库比对的 SHA-256 摘要。退出即停止，Ferrila 不自动上传这两份文件。Copy log 只复制事件文件。可通过 Show files 在 Finder 中查看、删除两份文件。

**可选连接有什么影响？** 本机连接默认关闭。开启并连接本机 Agent 后，对方可以通过支持的操作读取网页、查询历史和控制任务。只连接你信任的客户端，不要分享配对码。

你可以在设置中分别清除对话和最近页面。旧版本未保存的对话无法恢复。可在 Data → 功能与权限 关闭本机连接，在 General → Advanced 关闭会话恢复。关闭任务会释放其运行中的网页，但不会自动清除所有历史和网站数据。要清空供 Agent 使用的本地历史，请从「本地数据」的更多菜单选择「清除全部 Agent 记忆」并确认退出。再次启动前会验证恢复记录和记忆库已清除。生成文件、附件及已导出的卡片定义会移入本机独立目录，可通过「在 Finder 中显示文件」查看和删除。清理不修改模型设置、访问授权、浏览器配置、外部文件或实际日历事件。

## English

**Defaults and permissions.** First-run setup is optional. Everyday permissions let Ferrila open, switch and arrange apps on request without repeated prompts. Grants survive restarts and can be revoked in Data → Features & Permissions or System Settings. Computer Use is off by default and still requires approval before takeover. With a configured model, background prediction, ranking and summarization may incur API fees. Avoid confidential input and review provider retention policies. Data → Features & Permissions manages cloud completion and local agent connections. Cross-app selection capture and selection prefetch are paused in the WebKit app. Previous preferences and grants remain stored locally and inactive.

**What reaches the model?** Natural-language assistance and interface generation send relevant requests, conversation, task state, generated code, and necessary page content to the model provider you choose in Settings. This may include page titles, URLs, text, and controls. In the WebKit app with vision enabled, you can review a task page image and its recipient before sending it for the next model decision. On macOS, relevant custom prompt text goes to the selected main model. Clearing agent memory leaves your prompt files in place. Review your provider's privacy policy.

**When do cards call a model?** Ferrila checks workflow steps locally with synthetic samples. Pressing Send passes the step’s text, re-encoded images, preceding result and enabled conversation context to the active service in Settings → Models. The host stores keys locally and keeps them out of card scripts. Changing profiles starts a new context without forwarding earlier turns. Model calls may incur charges. Remove sensitive content before sending.

**How do WebKit tools receive images and files?** When you press ⌘V or drop a file in a tool, Ferrila sends the content to the corresponding input. If a standalone tool cannot accept it, Ferrila displays a message, leaves the clipboard unchanged and does not create an attachment. The command bar, file collections and workflows that explicitly use attachments can still keep local attachments. Ferrila re-encodes pasted image pixels. File inputs can receive the file name, type and original contents. Accompanying clipboard text, source links and local paths stay private. Paste buttons follow your confirmation settings.

**What happens when I open an app or use Codex on macOS?** Ferrila matches explicit app names locally. For an ambiguous request, the selected Decision service can receive the screened request and public product-name choices. The installed app list and bundle paths stay on this Mac. Coding tasks can run through the signed-in Codex CLI using its account. Follow-ups can include screened recent conversation from the same task. Generated files remain in per-task folders under Application Support/Orvlet/Codex.

<!-- webkit:experiment -->
**Music in the experimental app.** Jamendo receives the Client ID and a search query, music tags or a track ID. Automatic selection can also search YouTube.

<!-- webkit:standard -->
**How does the standard WebKit app check for updates?** By default, Ferrila checks GitHub for stable releases daily. When available, Sparkle retrieves a signed feed from GitHub and verifies the downloaded archive before installation. These requests expose the IP address and ordinary client metadata. Update checks send no tasks, conversations, model credentials or personal files. You can disable automatic checks or check manually in General settings. You decide when to install and restart.

**What do searches send?** Screened public queries go to Exa for web search and Openverse for images by default. You can configure alternatives in Advanced settings. Keys use the same local storage as model credentials. Opening and downloading results separately contacts their sources. Auto Review allows ordinary public reads and scoped grants. For reversible window changes and empty folder creation inside a selected workspace, it may send a screened request, target name and action to the configured decision service. Unapproved external writes and unknown effects need confirmation. Revoke remembered requests or select Ask Every Time in Advanced settings. Public dependencies are cached by digest. Programs receive isolated inputs. The active project can display its own output.

**How can tools work together in WebKit?** The agent, cards and local programs can request tools through Ferrila. They can refer to selected inputs, prior results and temporary files. Card checks use fictional data. Service actions on saved cards require a user gesture. Ferrila shows the destination and parameters before sending dynamic data. Each transfer of a service file needs separate approval. Local-only files stay on this Mac. Check the source, destination and arguments before allowing a transfer. Ferrila applies stored credentials only within the registered address, port, path and method.

**What reaches a local service?** Approved requests can go to an explicit port on the loopback interface. Public services use HTTPS. A review can cover repeated status checks with a specified condition, interval and duration. Revocation or cancellation stops subsequent checks. Operations already sent may continue on the service. Ferrila reads back files it saves to the folder you select.

**How do extensions work?** Ferrila can discover operations on manually registered loopback HTTP and public HTTPS services and send screened names, descriptions and parameter schemas to the model. You can approve once or remember the exact endpoint, operation, schema and arguments for that registration. Removing the service revokes its grants. Services operate with their own permissions. The model can receive screened text, structured results and file references. In WebKit, reading a resource link requires separate approval and uses the original service. Only register trusted services and keep sensitive content out of arguments and responses.

**What does local programming share?** Ferrila uses the configured model by default. On supported Macs, generated Python programs run in a temporary workspace with the bundled standard library, pinned project dependencies and no direct network, child processes or personal directory access. The model can receive limited, screened console output until the program gets read-only copies of submitted attachments. Console output then stays local for the remainder of that workspace. System commands can share that isolated workspace. Saved local programs receive the current inputs and read-only copies of files with their original names on button clicks. Review can use execution status, model-specified output names and descriptions of passed checks. Delivered files stay on this Mac. Dragging out creates a temporary copy that the running app attempts to clean up after ten minutes.

**What stays on this Mac?** Finder opens user copies of projects, documents, attachments and retained outputs. Changes to those copies do not sync back to cards. API keys are stored in the local Application Support/Orvlet/Private/credentials-v1.json with owner-only permissions (directory 0700, file 0600). Normal operation does not access Keychain. This is local plaintext storage, not an encrypted vault; keys are never written to source files or the app bundle. Settings, the latest 500 conversation messages per task and their attribution, task history, recent pages, generated interfaces, their code, and input state are stored locally. The card library stores thumbnails on this Mac. They can include visible card contents. Moving a card to Trash keeps its thumbnail until you permanently delete the card. Calculation buttons run in a separate JavaScript process without access to model keys, files, a shell, or networking. Actions that ask the agent to continue send the relevant state and inputs to the model. Continuing clocks, elapsed time, scheduled local calculations, timer updates, direct playback controls, window movement, and opacity changes do not themselves call the model.

**What does habit-based ordering send?** Decaying aggregates of opens, controls, and reorders stay on this Mac; manual ordering takes precedence. Depending on your configuration, background ordering may send anonymous task categories, playback/timer/completion state, and aggregate habit scores to OpenAI (api.openai.com) or Jev (api.typesafe.ai). Ranking sends no task titles, page content, URLs, or conversations. Without an available key or network it uses local ordering; direct controls never wait for a model.

**How does routing work?** Ferrila can send locally screened short requests to the GPT Decisions or Jev service associated with the model configuration. To select cards, the service can receive temporary references, card types, playback state and screened titles, purposes or metric labels. For a group edit, it can also use chart types and field descriptions to identify cards that already meet the request. These checks exclude reading values, chart data, interface code and chat history. Long requests and those containing recognizable credentials or sensitive information bypass this service. The main model handles unavailable or uncertain decisions. Background ordering continues to use anonymous aggregate data.

**How does memory work?** Ferrila summarizes older messages once a task exceeds 12 messages. After local midnight it also processes outstanding messages from prior days, including short conversations. It catches up on launch or wake. This background work can send non-sensitive excerpts from one task at a time to the configured main model to extract requirements and decisions. Summarizing does not delete chat history. Task memory and its source references are saved in local SQLite storage. Ferrila selects relevant entries when continuing the task. Website experience records the observed outcome, access method and time for an operation on a site. Future tasks can use that experience when accessing the same operation. Guest session sign-in observations stay in memory. Website experience excludes passwords, verification codes, cookies and page text. Jev triage and smart ordering do not receive either kind of memory.

**Clear all agent memory** quits Ferrila and removes its task history, recovery snapshots and learned context before the next launch. Generated files, attachments and exported card definitions are retained separately. Use **Reveal files in Finder** to locate or delete them. Model settings, permissions, browser profiles, external files and actual calendar events are preserved.

Deleting a built-in card removes its local instance and edits. Clearing agent memory clears project state and keeps deleted built-ins out of the catalog. **Reset App** performs the same cleanup and restores all bundled defaults. Both actions preserve settings and locally saved credentials.

Choose **Review memory** under Local data in Settings to inspect or forget individual entries. Clearing a task conversation also clears its task memory and its contributions to website experience. Clearing recent pages clears website experience. Clearing all conversations clears all conversation-derived memory.

**macOS memory retrieval.** Small sets of active task memories fit directly in the prompt. For larger sets, macOS ranks passages locally using sentence embeddings cached in memory. If a language model is unavailable or ranking times out, Ferrila uses the records that fit the context budget.

**macOS dictation and predictions.** Holding the summon shortcut records a temporary microphone clip. Releasing sends the clip to the official OpenAI transcription endpoint using your configured OpenAI key. Escape cancels. Ferrila removes the temporary clip after reading it for upload or on cancellation. The transcript appears in the editable draft. A language model generates suggestions from the current context. Supported Macs can use Apple’s on-device model. Cloud completion is off by default. With learning enabled and an OpenAI profile selected, you can opt in under Settings → Data → Features & Permissions. OpenAI may receive eligible drafts of up to 160 characters, interface language, local time, screened task titles, types and states, recent actions and outcomes, and usage counts. Opening an empty command bar can trigger suggestions even without a selection or Accessibility access. The model can receive aggregate Ferrila activity counts, time-of-day habits, a histogram of recent countdown lengths and counts of accepted, ignored and dismissed suggestions by category. Ferrila asks each time before sharing text selected on a page inside Ferrila. Predictions exclude window titles, past command text, clipboard contents and screenshots. Privacy filters cannot identify all sensitive text. Learning is on by default. Upgrades respect earlier opt-outs. Data → Reset personalization clears learned commands, window preferences and ranking habits while retaining conversations and manual order.

**Reading cards.** When you submit a translation, summary, rewrite or explanation, Ferrila sends the request and relevant conversation to the configured model. For a request about a selection or page it can include the selected text or readable page text from the active Ferrila document. It saves the answer with the task. Collapsing an independent window returns the card to the strip. Closing a card keeps its project data. Trash keeps tasks, conversations and attachments on this Mac until restored or permanently deleted from Task history. Clearing all chat messages also clears conversations in Trash.

**Public data.** Refreshing a data card can send its query URL directly to a public HTTPS API. Ferrila saves field mappings, calculation inputs and results locally with the task.

**What about websites and Calendar?** Original webpages make their own network requests and use cookies. User-installed extensions can read pages and contact services as their permissions allow. Built-in Chromium uses a guest session by default and discards its website logins on quit. Enabling **Remember website logins** selects a persistent Chromium profile protected by macOS Keychain. Ad filtering does not block all tracking. Ferrila can request Calendar automation and full calendar access during setup to check for duplicates, create and verify requested events. In WebKit, you can confirm a query for a date range, or review an update or deletion of a selected occurrence. Attendees may be notified. Closing a result card leaves the event in place.

**What do diagnostics store?** Up to 600 diagnostic events stay on this Mac. They can include stages, timings, error categories, model and service host names, usage and task identifiers. Review them before sharing a copy from General → Advanced. They contain no conversation text, page URLs, generated code, input values or keys.

<!-- webkit:experiment -->
**TraceLab experiment logs.** Recording is available only in Ferrila 实验版 and is off by default. With consent to record full chat text, the researcher can start a session in Settings → Data. Each session saves two local JSONL files. The chat file contains submitted text and replies, which can include interrupted replies and error messages. The event file contains times, events, random IDs, window bounds and reported token counts when available. The separate quiz option adds SHA-256 hashes to the event file. These hashes can be matched to known questions. Recording stops on quit. Ferrila does not automatically upload either file. Copy log copies only the events. Use Show files to locate or delete both files in Finder.

**What do optional connections allow?** Local connections are off by default. When enabled and connected to a local agent, supported operations can read pages, query history, and control tasks. Connect only trusted clients and do not share pairing codes.

Settings has separate actions to clear conversations and recent pages. Conversation text not saved by older versions cannot be recovered. Disable local connections in Data → Features & Permissions and session restoration in General → Advanced. Closing a task releases its live page but does not erase all history or website data. The agent memory reset leaves browser caches and user-installed extensions in place.

## Public data APIs

Structured queries can read public HTTPS JSON APIs directly, without opening a browser. Requests carry the query URL, not model credentials, browser cookies or custom authorization headers. The selected source URL, field mappings, calculation inputs/code and extracted results are saved with the task so Refresh can fetch and recompute without another model call. Cards distinguish the source publication date from the retrieval time; an unavailable refresh preserves and labels the previous result. No API key is bundled for these public data sources. API responses are treated as untrusted data.
