# 会签：高风险动作需多方签字（可选）

本特性默认关闭；不启用时，现有部署的行为完全不变（gitlab 服务只多一个空的只读挂载，见「请求的走向」）。它刻意做得很小：只有两件事不允许出错——没凑够票不合并、不删除（每次都实时核对），机器人以外的人写不进受控分支（服务端钩子）；其余任何出错都允许，由人再做一次来恢复，见「已知限制与出错时怎么重来」。以下命令须先替换示例值（`example-group`、`gitlab.example.com`、账号名等），**任一步失败即停止后续操作**。

## 机制说明

会签（countersign）是一个小引擎：高风险动作不由操作的人直接做成，而要在一个合并请求（MR）上凑够指定名册的签字，再由程序用专用管理员账号执行。签字就是在 MR 上点 **Approve**。规则写在一个 TOML 文件里，每条规则说清三件事：哪些 MR 归它管、谁的票算且各名册要几票、票够了做什么。现在有两种动作，一个程序、一个令牌、一个系统钩子同时跑：

| 动作 | 归它管的 MR | 谁的票算、要几票 | 票够了做什么 |
|---|---|---|---|
| `delete`（删除） | 程序自己在申请工程里开的删除申请 | 规则里各名册的人，每个名册各至少配置的票数；发起人在名册里时自动算一票 | 删除目标工程或组，进回收站 |
| `merge`（受控分支的合并） | 受控组下工程里、目标分支受控的 MR | 规则里各名册的人，每个名册各至少配置的票数 | 以机器人账号带着签字时的提交 SHA 合并；服务端钩子拒绝机器人以外对受控分支的任何改动 |

两种动作各自独立：文件里没有 `delete` 规则，删除就照常放行；没有 `merge` 规则，合并请求一律不碰；文件里一条规则都没有，程序只是原样转发。

两种动作共用同一套计票：读这条 MR 的 Approve，去掉比最新一次推送还早的旧票（删除申请的分支由机器人创建、无人可推，没有推新提交，所以不做这项判断），把每个人按此刻的身份核对一遍，再按名册就座——一人只算一票，同时在两个名册里的人算在需要他的那个名册上，绝不重复计；每个名册都凑够票数才算齐。程序不采信系统钩子里的内容，每次收到通知都用 API 重新读 MR、重新核对每个人；只有申请工程的 ID 会缓存。三条保证对两种动作都成立：**签字不够不执行；一个申请最多执行一次（合并由 GitLab 保证只成功一次）；出错时只会「做不了」，不会「多做」**——看不清是谁、规则文件读不了、令牌不是管理员、GitLab 暂时访问不了，一律不执行，记日志。

### 规则文件

规则放在会签目录（`COUNTERSIGN_SECRETS_DIR`，默认 `./countersign`）下的 `rules.toml`，和令牌、密钥放在一起，只读挂进容器；`ops/countersign/rules.toml.example` 是样例：

```toml
[[rule]]
action  = "delete"
rosters = [{ name = "管理员", votes = 2, members = ["@admin"] }]

[[rule]]
action   = "merge"
groups   = ["example-group/regulated"]
branches = ["main"]
rosters  = [
  { name = "研发负责人", votes = 1, members = ["@maintainer"] },
  { name = "质量放行",   votes = 1, members = ["alice", "bob"] },
]
```

每个字段都必填，没有默认值，也没有省略写法，所以文件写了什么就是什么：

- `action`：`delete` 或 `merge`。`delete` 最多一条；`merge` 可以多条，不同的组各配各的名册。
- `groups`、`branches`：只在 `merge` 里写，都不能为空。`groups` 是受控组的完整路径（不带前导斜杠），受控范围是该组及其子组下的全部工程，含以后新建的，按工程所在命名空间的路径前缀判断，不调 API、不缓存；组改名或移动后要改文件。`branches` 是受控分支的精确名字，不支持通配符。
- `rosters`：每个名册有 `name`（写进会签记录的角色名）、`votes`（最少票数，正整数）、`members`（非空数组）。`members` 里写 GitLab 用户名；`delete` 规则里可以写 `"@admin"`，即现任实例管理员（未封禁、不是机器人账号）；`merge` 规则里可以写 `"@maintainer"`，即这条 MR 所在工程上有效权限达到 Maintainer 的人（Maintainer 和 Owner，含从组继承的和共享组给的，以 GitLab 成员接口返回的级别为准；不是成员的管理员不算，除非点名列入）。`@admin` 只能出现在 `delete` 里，`@maintainer` 只能出现在 `merge` 里。

加载时程序逐项校验：TOML 语法错、字段缺失或多出、类型不对、`votes` 大于点名列出的人数（名册里有 `@admin`/`@maintainer` 时不做这项检查）、`@admin`/`@maintainer` 用错位置、用户名在 GitLab 里不存在、已封禁、是机器人账号或就是程序自己的账号、组路径不存在、一条规则都没有，任何一项不过就拒绝启动，日志有 `configuration error`，进程以非零状态退出；GitLab 连不上（如整机重启时还没起来）也退出，由 Docker 的重启策略反复拉起直到成功。服务不在运行时，转给它的删除请求返回 502，不会被放行。加载成功时日志回显每条规则：动作、组、分支、各名册的名字、票数和解析到的人数。

**规则只在启动时读一次**，改了规则就 `docker compose restart countersign`（见「调整规则」）。请求和钩子处理只用内存里的那份规则。

### 删除

启用后，GitLab 里任何工程或组（包括个人空间下的工程）被点删除时，都不会立即删除，而是由程序在固定的申请工程里开一个 MR，并 @ 名册里的人（名册写了 `@admin` 时是全部管理员）。名册里的人点 **Approve** 表示同意，关闭这个 MR 表示拒绝。每个名册的票数够了，程序立即调用 GitLab 删除，对象进入回收站，在保留期内管理员可以恢复。

常见写法是一个名册 `{ name = "管理员", votes = N, members = ["@admin"] }`：

| N | 管理员点删除 | 普通用户点删除 |
|---|---|---|
| （没有 delete 规则） | 照常删除 | 照常删除 |
| 1 | 立即执行 | 1 位管理员 Approve 后执行 |
| 2 | 再要 1 位其他管理员 Approve | 2 位管理员 Approve 后执行 |

名册也可以点名，比如让某几位不是管理员的负责人签字；他们要能在申请工程上 Approve（对该工程至少 Developer）。

- **谁能发起**：GitLab 本来允许谁删就谁删，即该工程或组的 Owner 和管理员。没有删除权限的人发出删除请求，返回 404，不开 MR。
- **身份按 GitLab 的标准核对**：网页操作须带 GitLab 认可的防跨站令牌（程序把它交给 GitLab 校验）；访问令牌须有 `api` 权限，只读令牌和 CI 作业令牌不能发起删除。核对不通过返回 401。
- **删除对象**：程序把目标的类型、ID 和发起人 ID 写进 MR 的源分支名（如 `delete/project-343/u-57-…`）。分支名建好后不能修改，程序也只认自己的账号开的 MR，所以改 MR 的标题、描述都改不了删除对象和发起人。工程改名或移动不影响，按 ID 执行。
- **计票**：发起人在名册里时自动算一票；再加上点了 Approve 的名册成员，同一人只算一次；每次有人点 Approve，GitLab 通过系统钩子通知程序，程序用 API 重新读这条 MR 的批准人，并按此刻的身份核对——被取消管理员身份的人不再算 `@admin`，已封禁的账号和程序自己的账号不计。
- **执行**：够数时程序先确认 MR 仍开着，然后依次：关闭 MR、删掉申请分支、在 MR 里留一条执行记录（删什么、谁签了字）、调用删除 API（目标进入回收站）、再留一条结果。前三步任何一步失败都不删除。源分支不存在的 MR，GitLab 不允许重新打开，所以执行过的申请不会被重新启用，每个申请最多执行一次。执行成功后给申请打上标签「已删除」。删除失败时留言说明原因，申请保持关闭，需要时重新发起。删除请求发出后没收到 GitLab 答复时，程序回读一次目标：已在回收站就按执行成功记录；读不到就在页面和留言里提示「结果待确认」，不自动重试。留言失败只记日志，不影响结果。
- **拒绝**：名册里的任何人（或任何能关闭 MR 的人）关闭 MR 即拒绝，程序删掉分支并打上标签「已拒绝」，之后这条申请不能重新打开。发起人也可以关闭自己的申请来撤回。两个标签不存在时由机器人在申请工程里创建；打不上只记 `WARN`，不影响结果。
- **重复点删除**：同一对象已有未关闭的申请时，跳到这条申请，不会重复开。
- **立即删除**：已在回收站的对象不能提前永久删除，页面和 API 都会拒绝，到保留期满由 GitLab 自动清除。
- **管理中心的删除**：GitLab 管理中心里删除工程或组是直接永久删除；启用后同样转成申请，执行时进入回收站。
- **API 和脚本**：`DELETE /api/v4/projects/:id`、`/api/v4/groups/:id` 同样转成申请，返回 403 和申请链接（够数立即执行时返回 202）。路径里把 `/` 写成 `%2F` 的变体（如 `/api/v4%2Fprojects/123`）GitLab 照样当删除处理，程序也照样拦。依赖 API 删除的脚本会失败，除非名册 1 票且用名册里的人的令牌。
- **导入覆盖**：GitLab 的工程导入 API（`/api/v4/projects/import`、`remote-import`、`remote-import-s3`）带 `overwrite` 时会删除同路径的原工程，启用后一律拒绝；不覆盖的导入不受影响。

### 受控分支的合并

有些工程合入 `main` 需要多方签字。社区版自带的 Approve 不能设为必需、不能按名册计票、推新提交也不清旧票，所以由引擎来数：

- **归谁管**：规则里 `groups` 下的全部工程，含子组和以后新建的工程，按工程所在命名空间的路径前缀判断；只管目标分支在 `branches` 里的 MR，其他 MR 一律不碰。同一工程被多条 `merge` 规则命中时（如一条管上级组、一条管子组），这些规则的名册合在一起算：每个名册都要凑够票，一人在所有名册里仍只算一票。这样最保守，也最简单——只有一次计票，没有「先满足哪条」的问题。
- **谁合**：Git 服务端的 pre-receive 钩子（`ops/countersign/pre-receive`，装进 GitLab 的全局钩子目录，见「安装」第 8 步）是硬关卡：页面合并、REST、GraphQL、`/merge` 快捷指令、自动合并、`git push`，最终都是对 `refs/heads/<分支>` 的一次更新，钩子看一眼程序写在共享卷里的受控清单，更新受控分支的不是机器人账号就拒绝，页面和终端都会显示「<分支> 是会签受控分支，只能由会签合并（countersign）」。GitLab 的分支保护程序不管：Maintainer 在页面上仍会看到合并按钮，点了被钩子拒绝并显示原因；想让界面也诚实，可以自己把受控分支的「允许合并」设成实例管理员（Instance admins，API 的 `merge_access_level=60`），不设也不影响把关。机器人是管理员，签字凑齐后由它合并。
- **名册**：规则里的 `rosters`，写用户名或 `@maintainer`；几个名册、各几票、谁在里面都在文件里，改了重启服务。记录里的「角色」就是名册的 `name`。
- **计票**：只认 Approve。名册外的 Approve 不算，管理员也不例外；MR 作者自己在名册里时，他的 Approve 照算（要不要作者避嫌由名册的写法决定，比如把作者所在的名册票数设为 2）；每票的时间必须晚于这条 MR 最新一次推送（GitLab 记录的最新 diff 版本的时间），因为社区版推新提交不清旧 Approve，程序自己判新鲜；一人只算一票。票不够什么都不做，不留言催人，只在日志里记一行 `COUNT`。
- **执行**：票够时程序重新读一次 MR，确认仍是打开的、头提交 SHA 和目标分支都与计票时一致（改目标分支不改头提交，GitLab 合并时只核对 SHA，所以程序自己核对）；先在 MR 上留一条**会签记录**（一张表：名册、签字人的姓名和用户名、签字时间；再加签字对应的 SHA 和 MR 链接，样子见下），再以机器人账号调用合并并带上这个 SHA，合并提交信息里写同样的内容（Git 不渲染 Markdown，所以是纯文本列表）。签字时间按 GitLab 返回的时区显示，不换算。记录内容（头提交、签字人及各自的签字时间）与机器人最近一条记录完全相同就不再写，GitLab 反复拒绝也不会刷屏；有变（撤回后重新 Approve、变回更早的组合都算）就再写一条。GitLab 发现头提交已变会返回 409，程序就放弃并留言说明；记录先于动作写入，所以程序中途崩溃也丢不了签字记录。
- **GitLab 自己的检查仍由 GitLab 把关**：「流水线必须成功」「所有讨论已解决」等是工程设置，程序不替它判断。流水线还没跑完时 GitLab 会拒绝立即合并，程序改请 GitLab「流水线成功后自动合并」，仍带 SHA；推新提交或改目标分支时 GitLab 自己会取消自动合并；等待期间签字人有变（又有人签、或有人撤回但票仍够），程序取消再重设自动合并，让记录和合并提交信息写的是最终实际签字的人；有人撤回 Approve 导致票不再够时，程序取消自动合并。流水线失败后重跑成功的，不会触发合并请求事件，需要任一位签字人撤回再点一次 Approve，或编辑一下 MR（如修改描述），程序才会重新计票。
- **状态留言**：受控 MR 的第一个事件（通常是打开）到来时，程序在 MR 上留一条状态留言并 @ 到人，GitLab 据此发通知：「合入 main 需要会签，请以下名册里的人点 Approve」，下面一张表列出每个名册可签字的人（`@maintainer` 解析成该工程上 Maintainer 以上的真实用户；一个名册超过 8 人就只写「名册内 N 人」）、需要几票、已签几票，最后一句「签齐后由机器人自动合并；推新提交后此前的签字作废，要重新签」。这条留言只发一次，之后每次计票都把它**编辑**成当前进度（标题变成「已签 k/n 个名册」，已签列写「✅ 显示名 时:分」，表下一行「还差：…」），内容没变就不碰；编辑时 GitLab 不会再次通知留言里的 @。签齐并立即合并后它变成「已由机器人合并，会签记录见下方留言和合并提交信息」；等流水线时写「会签已齐（n/n），流水线成功后由机器人合并」，流水线成功后 GitLab 自己合并，这条留言就停在那里（已知限制，只影响显示）。名册要多票而没签满时，已签列写「k/n 显示名 时:分 …」，签满才加 ✅。它是给人看的进度，正式的会签记录仍是上面那条独立的表格留言。
- **推新提交**：旧票按上面的新鲜度规则自然作废。确有旧票时，程序把状态留言编辑成「推送了新提交（短 SHA），此前的签字作废，请重新 Approve」加已签清零的表格（@ 保留），日志记 `STALE`。第一版不调用 GitLab 的重置批准接口（它需要另一种令牌），旧的 Approve 在页面上仍显示，但不计票。
- **草稿**：签齐时 MR 还是草稿（Draft），程序不调合并，把状态留言编辑成「签字已齐（n/n），MR 仍是草稿；去掉草稿标记后自动合并」并记 `DRAFT`；去掉草稿标记会触发事件，重算后合并。
- **受控清单（给钩子看的）**：程序启动时把受控信息写到共享卷里的 `/run/countersign/controlled`（先写临时文件再改名，钩子永远读不到半个文件）：第一行 `bot user-<机器人的数字用户 ID>`（令牌所属的账号，钩子用 GitLab 给的 `GL_ID` 精确比较，同名不同 ID 不算），之后每行 `<组路径> <分支>`，一条规则的 `groups` × `branches` 展开成多行；没有 `merge` 规则时只有 `bot` 那一行。写不进去就拒绝启动。钩子读不到文件（服务还没起来、卷没挂上）或文件里没有受控行，就什么都不拦；有受控行时，对匹配的分支更新只认机器人：删除分支同样拒绝；新建分支（旧版本全零）只在仓库里还没有任何分支时放行（GitLab 初始化工程要这样建默认分支），已有分支的仓库里新建受控分支也只认机器人；仓库里有没有分支用 Git 自己看，Git 跑不起来时放行新建，不拦住新工程初始化。

会签记录在 MR 上长这样（各段之间空一行，GitLab 才不会把相邻两行并成一段；合并提交信息里是同样的内容，表格换成每行一条的列表）：

```markdown
签字已齐，尝试合并。

| 名册 | 签字人 | 签字时间 |
| --- | --- | --- |
| 研发负责人 | 张三 @dev1 | 2026-11-29 13:36:59 +08:00 |
| 质量放行 | 李四 @qa1 | 2026-11-29 13:40:02 +08:00 |

签字对应的提交：3f1a9c…（完整 SHA）

合并请求：https://gitlab.example.com/example-group/regulated/app/-/merge_requests/12
```

### 记录在哪、怎么查

程序不另存状态，固化的记录就是 GitLab 自己的东西：

- **合并**：签字记录写在机器人的合并提交信息里，位于受控分支的历史上。钩子保证只有机器人能写受控分支，禁止强制推送保证历史不能改，所以这是改不掉的副本；GitLab 的 approved 系统备注是第二份佐证。MR 上的会签留言和状态留言是便于阅读的现场记录，Maintainer 可以删，不作为依据。
- **聚合**：因为钩子的存在，受控组里合入受控分支的 MR 必然经过会签，所以在组的合并请求列表里筛「已合并」加目标分支，就是全部上线记录；签字详情用 `git log --first-parent <分支>` 看合并提交，或在 GitLab 里搜索「会签记录」。
- **删除**：申请工程只有机器人和管理员有 Maintainer 以上权限，机器人的留言只有管理员能删；按标签「已删除」「已拒绝」筛申请工程的合并请求，就是全部删除记录，每条申请上有执行记录、签字表和 Approve 系统备注。
- **边界**：受控工程整个被删除时，它的合并提交随之进回收站（保留期满即消失）；删除本身要会签，并留在申请工程里。

### 请求的走向

```text
用户 ──> 前置代理（可选）──> GitLab 自带的 Nginx ─┬─ 可能删除工程或组的请求 ─> countersign:8931
                                                 │     ├─ 不是删除 ─> 原样转发 ─> gitlab:8932（须带密钥）─> GitLab
                                                 │     └─ 是删除 ─> 开申请 MR（或够数时直接执行）
                                                 └─ 其余请求（含往 main 的 MR）─> GitLab
有人点 Approve ──> GitLab 系统钩子 ──> countersign:8933 ──> 重新计票，够数则经 gitlab:8932 删除或合并
任何通道改 refs/heads/<受控分支> ──> Gitaly 跑全局 pre-receive 钩子 ──> 读共享卷里的受控清单 ──> 不是机器人就拒绝
```

| 组件 | 文件 | 作用 |
|---|---|---|
| Nginx 规则 | `ops/countersign/gitlab.rb.example` | 写进持久化的 `gitlab.rb`，由 GitLab 自带的 Nginx 执行：另开一个 8932 入口供程序调用 GitLab，只接受带密钥的请求（两种动作都需要）；把可能删除工程或组的请求交给 countersign（只有 `delete` 需要） |
| countersign 服务 | `ops/countersign/countersign.py` | 识别删除请求、开申请 MR；收系统钩子后按规则计票并执行；维护受控分支的保护；其余请求原样转发 |
| 规则文件 | 会签目录下的 `rules.toml`（样例 `ops/countersign/rules.toml.example`） | 哪些动作要签、谁能签、各签几票；启动时读一次，改了重启服务 |
| 服务端钩子 | `ops/countersign/pre-receive` | 装进 GitLab 的全局钩子目录（`pre-receive.d/`），按受控清单拒绝机器人以外对受控分支的任何更新（只有 `merge` 需要） |
| 受控清单 | Compose 卷 `countersign-state`，两个容器都挂在 `/run/countersign`（gitlab 只读） | 程序启动时写 `controlled`：机器人用户名、受控的组路径和分支 |
| GitLab 里的设置 | — | 一个专用管理员账号及其令牌、一个系统钩子；`delete` 还要一个内部可见的申请工程 |
| 会签目录 | `COUNTERSIGN_SECRETS_DIR` | 宿主机上的 `token`（专用账号的令牌）、`upstream-key`（8932 入口的密钥）和 `rules.toml`，不进入仓库和备份 |

程序只用 Python 标准库（读 TOML 的 `tomllib` 要 3.11 以上），使用上游 `python:3.12-alpine` 镜像挂载脚本运行，不构建镜像；容器以 UID 65534 运行，根文件系统只读、去掉全部 capability，不发布端口；容器日志按大小轮转（5 × 10 MiB）。受控清单放在 Compose 的 tmpfs 卷 `countersign-state` 里（Docker 建卷时就把属主设成 65534，宿主机上不用建目录），两个容器都挂载，gitlab 只读；挂载不能按 profile 开关，所以 gitlab 服务总带着它，不启用会签时是个空目录，从没有这条挂载的版本升级时下一次 `docker compose up -d` 会重建 gitlab 容器一次。两个容器都停掉（如整机重启）时卷会清空，countersign 起来后再写，起来之前钩子什么都不拦。重启策略固定为 `unless-stopped`，不跟随 `GITLAB_RESTART_POLICY`：Nginx 把网页表单提交，以及 `/api/v4/projects/`、`/api/v4/groups/` 下的写请求都转给它判断，它没运行时这些请求会返回 502；浏览页面、登录、GraphQL、Git 推拉和其他 API 不经过它。

## 前提

- **GitLab 19.6 及以上**：本功能按 19.6 的行为实现和验证，不兼容更早的版本。例如「源分支已删除的合并请求不能重新打开」在 19.6 才是无条件生效的规则，「一个申请最多执行一次」依赖它；取消自动合并的接口（`cancel_auto_merge`）在 19.5 才有。
- **名册里的人够用**：每个名册至少要有 `votes` 个能签字的人；`@admin` 名册就是至少要有那么多位可用的管理员。
- **两项实例设置保持关闭**（`delete`）：「允许用户删除自己的账号」（`allow_account_deletion`）和「删除不活跃工程」（`delete_inactive_projects`）。删除账号会连带删掉该用户的个人工程，自动清理会删掉长期不活跃的工程，都不经过删除操作。GitLab 新装时允许用户删除自己的账号，需在 **管理中心 → 设置 → 通用 → 帐户和限制** 中关闭。
- **申请工程内部可见**（`delete`）：普通用户要能打开自己的申请。GitLab 不允许工程比所在的组更公开，所以建议把申请工程建在专用账号的个人空间里；放在组下时，该组也须为内部可见。点名的（非管理员）签字人还要对申请工程至少 Developer，GitLab 才给他们 Approve 按钮。
- **合并方式**（`merge`）：受控工程的合并方式须为「合并提交」或「半线性历史」，不能是「快进」：快进合并没有合并提交，记录就只剩 MR 留言。程序发现工程是快进时记一条 `WARN` 日志，仍按签字合并。开了 squash 不影响：squash 提交之外仍有带记录的合并提交。
- **名册成员能在受控工程上 Approve**（`merge`）：GitLab 要求对工程有 Developer 以上权限才能点 Approve，所以点名的签字人还须通过受控组或工程的成员关系拿到至少 Developer；`@maintainer` 名册天然满足。
- **受控分支的保护设置自便**（`merge`）：钩子是硬关卡，程序不碰分支保护。想让 Maintainer 在页面上看不到可用的合并按钮，就自己把受控分支的「允许合并」设成实例管理员；不设也不影响把关。
- **全局服务端钩子目录**（`merge`）：钩子装在 Gitaly 的 `custom_hooks_dir`（Omnibus 默认 `/var/opt/gitlab/gitaly/custom_hooks`）下的 `pre-receive.d/` 里，见「安装」第 8 步；用了 Gitaly Cluster 的话每个节点都要装（本工程是单机）。
- **镜像**：服务器须能取得 `python:3.12-alpine`。无法访问 Docker Hub 时，在可访问的机器上拉取对应平台的镜像，用 `docker save` / `docker load` 导入同名镜像。

## 安装

只用其中一种动作时，跳过另一种专用的步骤（第 2 步只属于 `delete`），其余步骤共用。

### 1. 专用管理员账号和令牌

在 **管理中心 → 用户** 新建一个只给程序用的账号（如 `countersign-bot`），访问级别设为 **管理员**。邮箱填管理员都能收到的地址：令牌到期前 GitLab 会发提醒邮件到这里。

用该账号签发 Personal Access Token：范围只选 **api**（实例开启了 Admin Mode 时再勾选 **admin_mode**），到期日按实例上限填写，并记下续期日期。程序每次执行前都会确认令牌仍有管理员权限（账号被降权或中途开启 Admin Mode 都会立刻发现），没有就不执行，并在日志中说明原因。管理员可在 **管理中心 → 用户 → 该账号 → 模拟** 后在其 **用户设置 → 访问令牌** 中签发，或用 API 为其签发。

持有该令牌即可删除实例里的任何对象、合并任何 MR、改任何工程的分支保护；钩子也只放行这个账号。令牌只放在第 3 步的会签目录中，不写进 `.env`、仓库、镜像或日志；泄露时立即在 GitLab 中撤销。

### 2. 申请工程（delete）

以第 1 步的专用账号在它的个人空间里建一个内部可见的工程存放删除申请，例如 `countersign-bot/requests`，勾选「使用自述文件初始化仓库」，让它有默认分支。个人空间不受组的可见性限制；如果放在组下，该组也须为内部可见。

在该工程 **设置 → 仓库 → 受保护分支** 中，把默认分支的「允许合并」和「允许推送和合并」都设为 **无人**。每个申请 MR 带一个提交（在 `requests/` 下新增一个说明文件）：没有改动的 MR，GitLab 不显示 Approve 按钮；默认分支无人可合并，申请就只能 Approve 或关闭，不会被误合并。可选：关闭该工程的议题、Wiki、CI/CD 等用不到的功能。

### 3. 会签目录：令牌、密钥和规则

目录里放三个文件：`token` 是第 1 步的令牌；`upstream-key` 是程序访问 8932 入口的密钥，随机生成，第 6 步会把它写进 `gitlab.rb`；`rules.toml` 是规则，从 `ops/countersign/rules.toml.example` 复制后按「规则文件」一节改成你们的组路径、分支、名册和人。目录 `0700`、文件 `0600`；容器以 UID 65534 运行，Linux 上交给该 UID。ECS 建议放在 ESSD 上，并在 `.env` 中设置 `COUNTERSIGN_SECRETS_DIR=/srv/gitlab/countersign`。在 Linux root 的 bash 中执行：

```bash
umask 077
D=/srv/gitlab/countersign
mountpoint -q /srv/gitlab && install -d -m 0700 "$D"
read -rsp '粘贴令牌后回车：' token && printf '%s\n' "$token" > "$D/token"; unset token; echo
od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$D/upstream-key"
cp ops/countersign/rules.toml.example "$D/rules.toml"   # 然后编辑 "$D/rules.toml"
chown -R 65534:65534 "$D"
```

Mac（Docker Desktop）在工程目录使用默认路径 `./countersign`，无需 `chown`；`countersign/` 已在 `.gitignore` 中：

```bash
umask 077
mkdir -p countersign
read -rsp '粘贴令牌后回车：' token && printf '%s\n' "$token" > countersign/token; unset token; echo
od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > countersign/upstream-key
cp ops/countersign/rules.toml.example countersign/rules.toml   # 然后编辑 countersign/rules.toml
```

程序每次使用时重新读取令牌和密钥，覆盖文件后立即生效；规则文件只在启动时读，改了按「调整规则」里的办法替换文件并重启服务。规则里 `merge` 的 `groups` 写组的完整路径，`@maintainer` 以外的签字人写用户名。

### 4. 填写 .env

在 `.env` 中加入（变量说明见 `.env.example`）：

```dotenv
COMPOSE_PROFILES=countersign
COUNTERSIGN_REQUESTS_PROJECT=countersign-bot/requests
```

| 变量 | 说明 |
|---|---|
| `COMPOSE_PROFILES` | 设为 `countersign` 后，日常 `docker compose` 命令即包含 countersign 服务 |
| `COUNTERSIGN_REQUESTS_PROJECT` | 申请工程的完整路径；规则文件里有 `delete` 规则时必填 |
| `COUNTERSIGN_SECRETS_DIR` | 可选；宿主机上的会签目录，默认 `./countersign` |

这些变量缺失或格式不对时，`docker compose config` 仍会通过，由程序启动时报配置错误并退出；这样未启用本特性的部署不受新变量影响。

### 5. 启动服务

**注意**：钩子（第 8 步）装好后，受控工程里机器人以外的任何合并都会被拒，而钩子接上前程序也不会替他们合并；所以要么在没人合并的时段一次做完第 5 到第 9 步，要么先用只含 `delete` 规则的文件启动，接好钩子、通过检查后再把 `merge` 规则写进文件并重启服务。

已经在运行的 GitLab 容器是用没有 `/run/countersign` 挂载的旧定义建的，reconfigure 加不上挂载，要重建一次 gitlab 容器（GitLab 中断一两分钟）。先检查，缺少时重建并等它健康，再启动 countersign：

```bash
docker inspect dockseed-gitlab --format '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' | grep -qx /run/countersign && echo "mounted" || echo "gitlab needs recreating: docker compose up -d gitlab"
```

```bash
docker compose up -d gitlab && docker compose ps gitlab   # 只在上一条说 needs recreating 时执行；等 STATUS 变成 healthy
```

```bash
docker compose config --quiet
docker compose up -d countersign
docker compose ps
docker compose logs --tail=20 countersign
```

服务应显示 `healthy`，日志先有 `rules loaded from /run/secrets/countersign/rules.toml` 和每条规则的回显（如 `rule 1: delete: rosters 管理员 needs 2 of @admin`、`rule 2: merge: groups example-group/regulated; branches main; rosters 研发负责人 needs 1 of @maintainer; 质量放行 needs 1 of 2 users`），再有一行 `listening on :8931 (hooks on :8933); rules from …`。日志是 `configuration error` 就按提示改规则文件或 `.env` 再启动；是 `ERROR starting: GitLab is unreachable` 说明 GitLab 还没起来或 `gitlab.rb` 的 8932 入口还没加（第 6 步），容器会退出并由 Docker 反复重启，GitLab 起来后自然就好。它没有 `depends_on`，这条命令不会启动或重建 gitlab 容器。

### 6. Nginx 规则

把 `ops/countersign/gitlab.rb.example` 中的 `REPLACE_WITH_UPSTREAM_KEY` 换成第 3 步的密钥，追加到持久化的 `gitlab.rb` 末尾（`gitlab.rb` 已设置 `custom_nginx_config` 或 `custom_gitlab_server_config` 时，按文件开头的说明合并），然后 reconfigure。只改了这一段时，reconfigure 重新生成配置并重载 Nginx，不会重启 GitLab。`D` 必须和第 3 步、`.env` 里的 `COUNTERSIGN_SECRETS_DIR` 是同一个目录（Mac 默认 `./countersign`），整段用 `&&` 串起来：密钥读不到或为空就在第一步停下，不会把空密钥写进 `gitlab.rb`：

```bash
D=/srv/gitlab/countersign   # Mac 用 ./countersign
key=$(cat "$D/upstream-key") && [ -n "$key" ] &&
  docker exec dockseed-gitlab cp -p /etc/gitlab/gitlab.rb "/etc/gitlab/gitlab.rb.before-countersign-$(date +%Y%m%d)" &&
  sed "s/REPLACE_WITH_UPSTREAM_KEY/$key/" ops/countersign/gitlab.rb.example | docker exec -i dockseed-gitlab sh -c 'cat >> /etc/gitlab/gitlab.rb' &&
  docker exec dockseed-gitlab gitlab-ctl reconfigure &&
  docker exec dockseed-gitlab /opt/gitlab/embedded/sbin/nginx -t -p /var/opt/gitlab/nginx
```

文件里的 8932 内部入口两种动作都需要，程序启动时就要通过它加载规则（这一步没做完之前第 5 步启动的容器会退出重启，做完就好）；这个入口不记 Nginx 访问日志（`access_log off`），因为请求行里可能带 `private_token`/`access_token` 查询参数，排查它的问题看 countersign 的日志；把删除请求转给程序的那段（`custom_gitlab_server_config`）只有 `delete` 需要，只用 `merge` 时可以不追加这一段，删除请求就不经过程序。追加了这一段而服务没运行时，转给它的请求会得到 502，所以第 5 步在前。

`gitlab.rb` 里因此有了这把密钥；它随配置备份保存，与其他 GitLab 机密同等对待。

`nginx -t` 失败时恢复备份并再次 reconfigure 后排查。回退方法相同：复制备份回原位，reconfigure。

### 7. 系统钩子

在 **管理中心 → 系统钩子** 新建：

- **URL**：`http://countersign:8933/hook`
- **触发器**：只勾选 **合并请求事件**，取消推送、标签推送和仓库更新事件
- 不填密钥令牌；8933 端口不经过 GitLab 的 Nginx，外部访问不到；程序收到通知后还会用 API 重新核对，伪造的通知不会造成删除或合并。

系统钩子默认允许发往本地网络（`allow_local_requests_from_system_hooks`），无需修改出站请求设置。

### 8. 服务端钩子（merge）

把 `ops/countersign/pre-receive` 装进 GitLab 容器里 Gitaly 的全局钩子目录。先确认目录（Omnibus 默认 `/var/opt/gitlab/gitaly/custom_hooks`）：

```bash
docker exec dockseed-gitlab grep -A2 '^\[hooks\]' /var/opt/gitlab/gitaly/config.toml
```

输出里 `custom_hooks_dir` 的值就是钩子目录；没有这一项时，在持久化的 `gitlab.rb` 中加上 `gitaly['configuration'] = { hooks: { custom_hooks_dir: '/var/opt/gitlab/gitaly/custom_hooks' } }`（已有 `gitaly['configuration']` 的合并进去）并 reconfigure。然后安装脚本——目录和脚本按 GitLab 的要求归 `git` 用户、脚本可执行、文件名不能以 `~` 结尾：

```bash
H=/var/opt/gitlab/gitaly/custom_hooks
docker exec dockseed-gitlab install -d -o git -g git -m 0755 "$H" "$H/pre-receive.d"
docker cp ops/countersign/pre-receive "dockseed-gitlab:$H/pre-receive.d/countersign"
docker exec dockseed-gitlab sh -c "chown git:git '$H/pre-receive.d/countersign' && chmod 0755 '$H/pre-receive.d/countersign'"
docker exec dockseed-gitlab sh -c "ls -l '$H/pre-receive.d' && cat /run/countersign/controlled"
```

不用 reconfigure 或重启，下一次 Git 操作就会跑它。最后一条应列出 `countersign` 脚本，并打印受控清单：第一行 `bot user-<ID>`（机器人的数字用户 ID），之后是受控的组路径和分支；清单打不开说明服务还没加载规则或卷没挂上，这时钩子什么都不拦。目录在 `/var/opt/gitlab`（数据卷）里，GitLab 升级、容器重建都保留；恢复 GitLab 备份不会带回它，见「服务器重建后恢复」。

**验证**：用管理员账号在页面上直接合并一个受控工程的测试 MR，应失败并显示「main 是会签受控分支，只能由会签合并（countersign）」；用 Maintainer 账号 `git push origin main` 一个提交，应被拒并在终端看到 `remote: GL-HOOK-ERR: main 是会签受控分支…`（该分支设了「允许推送」=无人的保护时，GitLab 会先以自己的提示拒绝，此时用页面合并来验证）。推到不受控的分支照常；在已有分支的受控工程里新建一个受控分支（如 `git push origin HEAD:refs/heads/release`，release 在规则里）同样被拒，只有全新的空仓库才能由人建第一个分支。GitLab 升级后重做这一步。

### 9. 部署后检查

在任意能访问正式地址的机器上执行，不带令牌、使用不存在的 ID，不会改动任何数据：

```bash
B=https://gitlab.example.com
curl -s -X POST "$B/.countersign"; echo
curl -s -X DELETE "$B/api/v4/projects/999999999"; echo
curl -s -X POST -H 'X-HTTP-Method-Override: DELETE' "$B/example-group/no-such-project"; echo
curl -s "$B/api/v4/version"; echo
```

第一条应输出 `countersign: requests reach this service`，第二、三条为 `无法确认你的身份或权限` 的提示（有 `delete` 规则时），最后一条为 GitLab 自己的 `401 Unauthorized`。前三条若是 GitLab 的 404 或 401，说明规则没有生效，立即排查。只有 `merge` 规则时，第二、三条本来就是 GitLab 自己的答复，只看第一条；没追加第二段 Nginx 规则时第一条也是 GitLab 的答复，这一段整个跳过。

再在服务器上确认 8932 入口拒绝不带密钥的请求，应输出 `countersign upstream key mismatch`：

```bash
docker exec dockseed-gitlab curl -s http://127.0.0.1:8932/api/v4/version
```

`merge` 的检查点：在 **管理中心 → 系统钩子** 对这个钩子点 **测试 → 合并请求事件**，钩子页的「最近事件」应显示 202；`docker compose logs countersign` 里没有 `ERROR`，启动回显里有你的 `merge` 规则。最后以「演练」为准。

## 演练

### 删除

用两个管理员账号和一个普通账号，在不含业务数据的测试工程上完成（名册为 `@admin`、2 票）：

1. **普通用户发起**：普通账号作为 Owner，在工程 **设置 → 通用 → 高级** 中删除，浏览器应跳到新开的申请 MR；工程不变。普通账号和全部管理员的待办里都有这条申请。
2. **计票**：管理员点 Approve。同意的管理员不足 2 位时工程不变；达到 2 位后几秒内工程进入回收站，MR 下先后出现「会签已凑齐，正在删除」和「已删除工程」两条留言并关闭。
3. **回收站**：对待删除的工程执行「立即删除」，应看到「已在回收站」的提示页。
4. **恢复**：在工程 **设置 → 通用 → 高级** 中恢复，或调用 `POST /api/v4/projects/<ID>/restore`；恢复不受限制。
5. **管理员发起**：管理员删除同一工程，申请里写明「发起人已计 1 票」，再由另一位管理员 Approve 才执行；记录里发起人带「（发起人）」。
6. **拒绝**：再发起一次，由管理员关闭 MR，工程保持原样，分支被删除。
7. **无权删除**：没有 Owner 权限的账号用 API 删除，返回 404，不开申请。

演练结束后，测试工程可再走一次申请删除，或留在回收站到期。

### 受控分支的合并

在受控组下建一个测试工程，两个名册里各放一个测试账号（都对工程有 Developer 权限），再用一个 Developer 账号和一个 Maintainer 账号：

1. **钩子**：管理员在页面上直接合并一个往 `main` 的测试 MR，应失败并显示「main 是会签受控分支，只能由会签合并（countersign）」。
2. **开 MR**：Developer 从分支开一个往 `main` 的 MR。几秒内 MR 下出现机器人的状态留言，@ 了两个名册里的人，表里「已签」都是 0；被 @ 的人收到 GitLab 通知。Maintainer 打开它，合并按钮不可用；用 Maintainer 的令牌调 `PUT .../merge` 得到 401。
3. **签字**：第一个名册的账号点 Approve，状态留言被编辑成「已签 1/2 个名册」、该名册一行出现 ✅ 和时间、表下「还差：…」，不新发留言，日志有 `COUNT`；第二个名册的账号点 Approve，几秒内 MR 被 `countersign-bot` 合并，状态留言变成「已由 countersign-bot 合并，会签记录见下方留言和合并提交信息」。MR 下有一条「签字已齐，尝试合并」的会签记录：一张表列出两位签字人、名册、签字时间，表下是 SHA 和 MR 链接；合并提交的信息里是同样的内容。日志有 `EXECUTED merge`。
4. **名册外的票**：再开一个 MR，名册外的人点 Approve，不合并。
5. **推新提交**：第一个名册的账号签字后往源分支再推一个提交，状态留言变成「推送了新提交（…），此前的签字作废，请重新 Approve」且已签清零；旧 Approve 仍显示但不计票，第二个名册再签也不合并；第一个名册撤回 Approve 再点一次后合并，记录里的 SHA 是新的头提交。
6. **改规则**：把第二个名册的 `votes` 改成 2，按「调整规则」替换文件并重启服务，启动回显里是新票数；再开一个 MR 签两票，日志有 `COUNT … 1/2`，不合并；改回 1 并重启，下一次 Approve 后合并。再把文件改坏（比如删掉一个引号）重启，服务拒绝启动、日志有 `configuration error`；改好再启动。
7. **流水线**：在带 CI 且开了「流水线必须成功」的工程里，流水线还在跑时签够两票，MR 显示由 `countersign-bot` 设置的「流水线成功后自动合并」，日志有 `AUTOMERGE`；流水线成功后 GitLab 合并。再来一次，自动合并设好后由一位签字人撤回 Approve，自动合并被取消，日志有 `CANCEL`。自动合并设好后再有人签字，日志先 `CANCEL` 再 `AUTOMERGE`，MR 上多一条列着新签字人的记录。
8. **草稿**：把一个 MR 标为草稿后签齐两票，不合并，状态留言写「MR 仍是草稿」，日志有 `DRAFT`；去掉草稿标记后几秒内合并。

## 调整规则

改会签目录里的 `rules.toml`：票数、名册里的人、受控组、受控分支、整条规则的增删都一样。写法：在同一目录写临时文件，`chmod 600`，Linux 上 `chown 65534`，再用同一文件系统上的 `mv` 替换（Mac 普通用户不设属主）。不要用编辑器就地改写：它多半先清空再写，程序可能读到半截；程序读两遍一致才采用，所以不会出事，但会晚一步。

```bash
D=/srv/gitlab/countersign   # Mac 用 ./countersign
cp "$D/rules.toml" "$D/rules.toml.new" && "${EDITOR:-vi}" "$D/rules.toml.new" && chmod 600 "$D/rules.toml.new" && { [ "$(uname)" != Linux ] || chown 65534:65534 "$D/rules.toml.new"; } && mv "$D/rules.toml.new" "$D/rules.toml"
```

然后 `docker compose restart countersign`：启动回显里能看到新规则。新 MR 和新的计票按新规则；已开着的 MR 在下一次事件（有人 Approve、推送、编辑）时也按新规则重算；机器人已经挂上的「流水线成功后自动合并」不追溯，需要就在 MR 上先取消自动合并再让人重新 Approve。文件写错了服务拒绝启动，日志有 `configuration error`，这期间删除请求返回 502、合并不会发生，改对后再启动。

- **停用删除会签**：删掉 `delete` 规则，删除照常放行，已开出的申请原样保留，不再处理；要彻底停用，按「停用与回退」操作。
- **停用某个组的合并会签**：删掉那条 `merge` 规则并重启。程序不再给那些工程计票，钩子也不再拦它们（清单随启动重写）；如果你自己给受控分支设过「允许合并」=实例管理员，记得改回团队原来的设置。
- **换人**：改 `members`。被拿掉的人已经签的字，在下一次计票时不再算。
- **用户改了用户名**：文件里也要改，否则下一次重启会因「user … does not exist」拒绝启动。

## 日常运维

- **令牌续期**：到期前用专用账号签发新令牌，按第 3 步覆盖 `token` 文件（立即生效，无需重启），确认部署后检查正常，再在 GitLab 中撤销旧令牌。换成另一个账号的令牌时要重启服务，受控清单里的机器人用户 ID 才会跟着换，否则新账号的合并会被钩子拒绝。令牌文件只能有一行，多了一行服务拒绝启动，日志只说「the token file must hold one line」，不会带出令牌。令牌过期时，删除请求会显示「删除申请暂时无法创建」，合并也不会发生，都不会被放行。令牌不备份，需要时重新签发。
- **GitLab 升级后**：GitLab 升级会重新生成自带 Nginx 的配置。升级后按第 9 步复查，再 `ls` 一下钩子目录确认钩子还在；有条件时做一次两种动作的演练第 1、2 步。
- **程序停机期间**：转给它的请求（网页表单提交，`/api/v4/projects/`、`/api/v4/groups/` 下的写请求）返回 502，其他请求不受影响。停机期间点的 Approve 不会补执行；恢复后让一位签字人撤回 Approve 再点一次，或编辑一下这个 MR（如修改描述），程序都会重新计票。
- **新建的受控工程**：钩子按组路径前缀判断，新工程自动受控，不用做什么。分支保护程序不管，要界面上也看不到合并按钮就自己设。
- **健康检查**：程序提供 `/healthz`。GitLab 停机、升级期间转发失败返回 502，恢复后自动继续，无需停止服务。
- **更换入口密钥**：重新生成 `upstream-key`，再把 `gitlab.rb` 中的旧密钥换成新值并 reconfigure；两处不一致期间，转给程序的请求会返回 502 或 503，钩子处理和保护维护会报错。
- **日志**：`docker compose logs countersign`。启动时的规则回显（`rules loaded` 加每条规则）；删除记录开出的申请（`REQUEST`）、执行（`EXECUTED`）、拒绝（`REFUSE`）、删除失败（`FAILED`）、计票中申请被关闭（`SKIP`）、请求不合规被拒（`REJECT`）；合并记录执行（`EXECUTED merge`）、设置自动合并（`AUTOMERGE`）、取消自动合并（`CANCEL`）、票不够时的计票结果（`COUNT`，各名册几票/需要几票、几张旧票）、事件到得比 GitLab 写库早而留待下一事件（`WARN … the next event recounts`）、头提交或目标分支变化、MR 已关闭而放弃（`ABANDON`、`SKIP`）、GitLab 拒绝（`FAILED`）、旧票作废（`STALE`）、签齐但 MR 是草稿（`DRAFT`）、工程是快进合并（`WARN`）；两种动作共用：答复丢失且回读不到（`UNKNOWN`）、记录写不进去而未执行（`NOT EXECUTED`）、其他错误（`ERROR`）。不含令牌和会话信息，正常转发的请求不记录。容器日志按 5 × 10 MiB 轮转，需要长期留存就外接日志采集。
- **记录**：见「记录在哪、怎么查」。程序不另存状态，重启不丢东西。

## 服务器重建后恢复

`ops/backup.sh` 的部署包包含本文、程序、`gitlab.rb.example`、`rules.toml.example` 和带有上述变量的 `.env`；`gitlab.rb`（含 Nginx 规则）在配置备份中，系统钩子、申请工程和受保护分支设置在 GitLab 数据中；服务端钩子在数据卷的 Gitaly 目录里，不在 GitLab 备份里，恢复后要重装。**会签目录不在任何备份里**：令牌要重新签发，规则文件 `rules.toml` 要自己留副本（建议放在内部运维仓库里，它不含机密）。按 [备份与人工恢复](recovery.md) 恢复 GitLab 后：

1. **隔离恢复验收期间不启动本特性**：不建会签目录，`docker compose up` 该服务会因绑定源不存在而失败；也可以临时注释 `COMPOSE_PROFILES`。恢复的 `gitlab.rb` 带着转发规则，服务没运行时网页表单提交和工程、组的 API 写请求都会返回 502，删除不会被放行。**受控分支此时没有硬拦截**：服务端钩子不在 GitLab 备份里，受控清单也没写出来，有权限的人就能合并，所以隔离环境里也不要开放给会往受控分支合并的人。
2. **正式切换前**，按这个顺序，做完再开放入口或解除隔离：重新签发令牌并撤销旧令牌，按第 3 步写入 `token`、放回 `rules.toml`；`upstream-key` 写入恢复出的 `gitlab.rb` 中的那把密钥（或生成新密钥并同步改 `gitlab.rb`）；按第 5 步启动服务；按第 8 步重装服务端钩子，`cat /run/countersign/controlled` 确认清单的第一行是机器人的 `user-<ID>`、后面是受控的组和分支，再用管理员账号在页面上合并一个受控 MR 看到拒绝消息；最后完成第 9 步检查。

## 停用与回退

1. 从 `gitlab.rb` 中删去 Nginx 规则（含不记访问日志的 8932 入口；或复制回第 6 步的备份），执行 `gitlab-ctl reconfigure`。
2. 再停止服务：`docker compose stop countersign`，并注释 `.env` 中的 `COMPOSE_PROFILES`。
3. 有 `merge` 规则的：删掉服务端钩子，`docker exec dockseed-gitlab rm /var/opt/gitlab/gitaly/custom_hooks/pre-receive.d/countersign`。只停服务不够：gitlab 容器还在跑时共享卷里的清单也还在，钩子会继续拦，连机器人也没了。
4. 自己给受控分支设过「允许合并」=实例管理员的，改回团队原来的设置。
5. 可选：在 **管理中心 → 系统钩子** 删除钩子，撤销令牌。

顺序不能反过来：规则还在而服务已停时，网页表单提交和工程、组的 API 写请求都会返回 502。

## 故障排查

- **删除没有转成申请**：按第 9 步检查；`gitlab.rb` 里的规则是否被后面的同名赋值覆盖；`docker compose ps` 是否健康；规则文件里有没有 `delete` 规则（启动回显里看）。
- **网页提交表单返回 502**：服务没有运行，或 GitLab 容器解析不到 `countersign`（两者须在同一个 Compose 工程网络中）。
- **服务反复重启，日志为 `can't open file ... Permission denied`**：容器用户 65534 读不到 `ops/` 下的脚本，常见于在 `umask 077` 下检出或更新工程。在工程目录执行 `chmod 0755 ops/countersign && chmod 0644 ops/countersign/*` 后重启服务；以后更新工程前先 `umask 022`。
- **服务启动即退出，日志为 `configuration error`**：规则文件或 `.env` 不对，提示里写着是哪条规则的哪个字段（如 `rule 2 roster 1: votes must be a positive integer`、`rule 2 roster 质量放行: user alice does not exist`、`rule 2: group example-group/regulated does not exist`、`a delete rule needs COUNTERSIGN_REQUESTS_PROJECT`）。`cannot read /run/secrets/countersign/rules.toml` 是会签目录里没有这个文件。
- **服务反复重启，日志为 `ERROR starting: GitLab is unreachable`**：GitLab 还没起来，或 `gitlab.rb` 还没有 8932 入口（第 6 步）；GitLab 起来后它自己就好。
- **删除请求显示「删除申请暂时无法创建」或转发返回 502**：看 countersign 日志中的 `ERROR`（8932 入口不记 Nginx 访问日志）。`refused the upstream key` 或 `upstream key must be` 是 `upstream-key` 与 `gitlab.rb` 不一致或格式不对；`service token was rejected` 是令牌失效；`must belong to an administrator` 是令牌账号不是管理员；`no administrator access` 是令牌没有管理员效力（实例开启了 Admin Mode 时，令牌要勾选 `admin_mode`）；`requests project ... is missing` 是申请工程路径错误或没有默认分支。
- **Approve 后没有执行**：确认签字的人在名册里（`@admin` 要是未封禁的管理员，`@maintainer` 要在这个工程上有 Maintainer 以上的有效权限），每个名册都够票，Approve 在最新一次推送之后；看日志的 `COUNT` 行（各名册几票/要几票）和 MR 上有没有「合并未执行」的留言（GitLab 拒绝的原因在里面，如流水线失败、有冲突、讨论未解决）。确认系统钩子的 URL 和「合并请求事件」触发器，并看日志有无 `ERROR handling a system hook`。
- **票够了却留言「合并未执行：GitLab 返回 405」**：GitLab 自己的检查没过（流水线失败、讨论未解决、有冲突），处理后让任一位签字人撤回再点 Approve，或编辑 MR。
- **留言「提交 … 已不是最新的头提交」**：计票到合并的几秒间有人推了新提交，属正常；按新提交重新签。
- **推送或合并被拒，提示「… 是会签受控分支，只能由会签合并（countersign）」**：钩子在工作，受控分支只能靠会签合并。连机器人的合并也被拒时，看共享卷里清单的第一行（`docker exec dockseed-gitlab cat /run/countersign/controlled`）是不是机器人现在的数字用户 ID（`user-<ID>`）；不是就重启服务。
- **服务启动即退出，日志为 `configuration error: cannot write the controlled branch list`**：共享卷没挂上或属主不是 65534；`docker compose config` 看 countersign 和 gitlab 两个服务是否都挂了 `countersign-state`。
- **普通用户打不开自己的申请**：申请工程或其所在的组不是内部可见。
- **返回 413**：超过 8 MiB 的表单无法安全检查，被直接拒绝。超过 8 MiB 的 multipart 请求（如大附件）照常流式转发，只检查各段的段头；只有段头里出现 `_method` 字段时才拒绝。
- **返回 400，日志为 Transfer-Encoding**：规则中的 `proxy_request_buffering on` 被改掉了，程序需要完整的请求体。

## 边界与已知缝隙

- **能登录服务器本机的人可以绕过**：改 `gitlab.rb`、改规则文件、读取密钥后直连 8932、停止服务或使用 `gitlab-rails` 都能删除或合并。服务器登录权必须由另一方掌握，这不是本工程能解决的。
- **管理员是信任根**：管理员能把别的账号设为管理员、重置其他人的密码、模拟其他用户登录替他们点 Approve，也能拿掉钩子后直接合并受控分支。本特性防的是误操作和一个人的正常流程，不防蓄意绕过的管理员；这些操作在 GitLab 的管理日志和用户事件中有记录。**用户模拟（impersonation）功能此阶段保持开启**，便于管理员排障；运行稳定后再在 `gitlab.rb` 中关闭（`gitlab_rails['impersonation_enabled'] = false`）。
- **钩子没装、卷没挂、服务没起来时没有硬拦截**：硬关卡只有服务端钩子，程序不监测、不补救。没装它、卷没挂上、或两个容器都停过而 countersign 还没起来，受控分支就和普通分支一样，谁有权限谁能合。按「安装」第 8 步装好钩子并验证，GitLab 升级后复查。
- **状态留言可被删**：它是进度提示，谁删了下一个事件（有人 Approve、推送、编辑 MR）就重发一条；删掉并不影响计票和记录。
- **钩子放行的更新**：机器人账号的一切更新（持有其令牌的人也一样，按数字用户 ID 认）；在还没有任何分支的仓库里新建分支（GitLab 初始化工程要建默认分支）；不受控的分支和标签。规则文件改动后，清单在服务重启时重写。
- **@maintainer 名册的边界**：谁是 Maintainer 由工程和组的成员关系决定，能改成员关系的人（Owner、管理员）就能给自己或别人签字资格；程序按 GitLab 成员接口此刻返回的级别判断，不看成员资格的到期日（到期的成员 GitLab 自己会清掉）。要把签字人钉死，就点名写用户名。
- **哪些记录可以被删**：机器人留在 MR 上的会签记录、结果、状态留言都是普通留言，Maintainer 以上和管理员可以编辑或删除；改不了的是合并提交信息（随 `main` 历史，推送=无人、禁强推保证不被重写）、GitLab 的 Approve 和 merged 系统备注、程序日志。删除申请工程的留言同样可删，依据是 Approve 系统备注和日志。
- **管理中心删除用户**：会连带删除该用户的个人工程，不在拦截范围内，属于管理员有意为之的操作。
- **程序自己的账号**：它是管理员，持有其令牌的人可以绕过申请直接删除或合并；令牌只放在会签目录中。
- **停机期间的 Approve**：不会补执行，见「日常运维」。
- **执行前一瞬间的变化**：删除算完票后会确认申请仍开着并先关闭它，再删除。如果在算票之后、关闭之前的一瞬间，有人恰好撤回 Approve 或关闭申请，删除仍会执行，对象进入回收站，可以恢复。合并时带着 SHA，头提交变了 GitLab 会拒绝；程序在合并前重读时也核对目标分支，但重读到合并之间的一瞬间改目标分支，GitLab 不核对目标，合并会进到新分支；算完票到合并之间的一瞬间有人撤回 Approve，合并仍会执行，记录里仍列着这个人的签字和时间。
- **流水线成功后自动合并期间撤回签字**：程序收到撤回事件后取消自动合并，但 GitLab 发事件是异步的，若流水线恰好在这几秒内成功，GitLab 可能已经合并。
- **被拒绝的申请没清掉分支时**：程序停机期间被关闭的申请，分支还在，发起人可以重新打开它；重新打开后只是回到待审批，仍需签字够数才执行。
- **调整服务账号的瞬间**：程序查目标和查权限是两次调用。更换失效的令牌、调整专用账号的管理员权限或 Admin Mode 的那一瞬间，正在处理中的单个请求可能判断不准。需要做这类调整时，先 `docker compose stop countersign`，改完再启动；服务停着时删除请求返回 502，不会被放行。按期续期（新旧令牌都有效）不受影响。
- **GraphQL**：GitLab 19.6 没有删除工程或组的 mutation；升级 GitLab 后若新增，需要重新评估。合并的 GraphQL mutation 受同样的「允许合并」限制，不需要程序拦。
- **升级 GitLab 大版本后**：除「日常运维」中的复查外，再确认已关闭、源分支已删除的申请仍然不能重新打开，以及 `approved_by[].approved_at`、`versions`、`auto_merge`、`cancel_auto_merge`、`protected_branches` 这些接口仍在。

## 已知限制与出错时怎么重来

程序只对两件事负责到底：没凑够票不合并、不删除；机器人以外的人写不进受控分支。其余出错一律记日志、结束这次处理，由人再做一次：

| 情况 | 会怎样 | 怎么重来 |
|---|---|---|
| 服务停机期间有人点了 Approve | 没人计票，什么都不发生 | 服务恢复后任一位签字人撤回再点 Approve，或编辑一下 MR（如改描述） |
| 计票时 GitLab 报错（令牌失效、暂时 500、查不到人） | 日志 `ERROR handling a system hook`，这次不算 | 同上 |
| 改了规则 | 重启后新 MR 和新的计票按新规则；机器人已挂上的「流水线成功后自动合并」不追溯 | 需要追溯就在 MR 上取消自动合并，让人重新 Approve |
| 规则文件写错 | 服务拒绝启动（`configuration error`），删除请求返回 502，合并不会发生 | 改对后 `docker compose up -d countersign` |
| 很长的讨论里找不到状态留言 | 可能再发一条状态留言（只影响显示） | 删掉多余的那条即可 |
| 自动合并由 GitLab 完成 | 状态留言停在「流水线成功后由机器人合并」（只影响显示），会签记录和合并提交信息都在 | 不用处理 |
| 状态留言或记录留言写失败 | 日志 `could not …`；记录写不进去时不合并、不删除（`NOT EXECUTED`） | 撤回再 Approve |
| 钩子没装、卷没挂、服务没起来 | 硬拦截不存在，受控分支和普通分支一样 | 按安装第 8 步装好并验证；GitLab 升级后复查 |
| 撤回 Approve 与流水线恰好同一时刻成功 | GitLab 已排入队列的合并任务可能仍会执行（窗口几秒；GitLab 不提供原子核对）；程序对撤销失败只记 `ERROR` | 事后在受控分支上 revert，再走一次会签 |
| 计票后到执行前的几秒里目标分支或票数变了 | 合并按计票时的头提交执行，记录里仍列着当时的签字（见「边界」） | 同上 |

## 设计取舍

- **为什么是一个引擎两种动作**：删除和受控分支的合并要的是同一件事——在 MR 上凑够指定名册的签字，再由系统执行。一个机器人、一个令牌、一个系统钩子、一个服务、一套计票，少一半要维护的东西；规则只是「谁的票算、要几票、票够了做什么」三个问题的不同答案。
- **为什么不买 Premium、不用现成方案**：Premium 的审批规则能设必需人数，但做不到「多个名册各几票、绑定提交、可审计」合在一起；现成的机器人（marge-bot、Zuul 等）管的是流水线和队列，不管名册。社区版的 Approve 按钮和 API 是免费的，缺的只是数票和执行，几百行标准库就够。
- **为什么合并不走 Nginx 拦截，而是 pre-receive 钩子**：删除没有「谁能删」的开关，只能在 HTTP 入口拦；合并的所有通道最终都落到一次 Git 引用更新，Git 服务端钩子就是那个绕不开的点，和 Nginx 对删除的作用一样。程序只需要在票够时以机器人身份合并，并在启动时把受控清单写给钩子。钩子只做一件事——读清单、比路径和分支、看用户名——几十行 POSIX sh，不依赖 Python 或 Ruby，GitLab 升级也不受影响。
- **为什么用 GitLab 自带的 Nginx**：规则随 `gitlab.rb` 进入配置备份，不依赖主机 Nginx；无论前面是主机 Nginx、Cloudflare Tunnel 还是 IP 直连，所有 HTTP 入口都会经过这道检查。代价是 GitLab 升级后需要复查（见「日常运维」），规则写错时 reconfigure 会失败，须按第 6 步用 `nginx -t` 验证。规则只使用 GitLab 提供的 `custom_nginx_config`、`custom_gitlab_server_config` 两个配置项，不改动 GitLab 自己的 location。
- **为什么判断放在程序里**：Nginx 只按方法和路径粗筛，凡是可能删除工程或组的请求都交给程序；程序按 Rails 的方式解析 `_method` 和路径编码（包括 GitLab 的 API 路由把 `%2F` 当 `/` 的习惯），再用 GitLab API 确认目标是否存在。Nginx 的排除项只针对 GitLab 不会当作删除工程或组的路径（如 `/-/` 下的子页面、Git 传输、登录）。
- **为什么先记录再执行**：执行记录（谁签的字、对哪个提交、删什么）在调用删除或合并之前就写进 MR，动作本身的答复丢了还能回读确认；程序崩溃也丢不了记录。代价是 MR 上多一条留言。
- **为什么名册写在文件里，而不是 GitLab 小组或环境变量**：一个文件说清全部规则，谁能签一眼可见，可以放进内部仓库评审和留档；`@admin`、`@maintainer` 借用 GitLab 现成的角色，不用另建小组、另维护成员；改了重启服务就生效。环境变量放不下多条规则，GitLab 小组则把「谁能签」散落在 GitLab 里，还要程序去读成员、算到期。
- **为什么程序不管分支保护、不监测、不补救**：钩子已经是硬关卡，分支保护只影响界面；监测、补写、重试每一样都是新代码和新的出错方式，而这些出错都能靠人再做一次恢复。程序只保证两件事不出错，其余出错记日志就停，见「已知限制与出错时怎么重来」。
- **为什么多条规则命中时合在一起算**：另一种做法是「取第一条命中的」，但那样子组的规则就得重复写上级组的名册，改一处漏一处；合在一起算最保守，也最不容易写错。
- **为什么用 MR 而不是 Issue**：社区版只有 MR 有 Approve。社区版一个 MR 只能指定一位 reviewer，所以用 @ 提醒名册里的人；发起人可以在右侧栏自己指定一位 reviewer，不影响计票。
- **为什么需要管理员令牌**：删除规则对所有工程和组生效，执行删除的账号须能删任何地方的对象；合并由机器人以管理员身份执行，才能不受各工程自己的保护设置牵制；GitLab 也只向管理员显示谁是管理员、谁是机器人账号，程序据此实时核对。
