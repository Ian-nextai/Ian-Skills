<div align="center">

# 🛠 Ian Skills

#### Ian 的 Skill 集合，自己在用的都开源在这里

[![AgentSkills](https://img.shields.io/badge/AgentSkills-Standard-8B5CF6?style=flat-square)](https://agentskills.io)
[![Skills](https://img.shields.io/badge/Skills-7-10B981?style=flat-square)](#-skills)
![Codex](https://img.shields.io/badge/Codex-Skill-10B981?style=flat-square&logo=openai&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-3B82F6?style=flat-square)

</div>

这里的每个 Skill 都是 Agent 能直接加载的结构化指令集，遵循 [Agent Skills](https://agentskills.io) 开放标准。

---

## 📋 目录

| Skill | 一句话 |
|---|---|
| 📦 [**amz-excess-inventory-check**](#-amz-excess-inventory-checkfba-冗余库存检查) | FBA 库存健康度体检，冗余库存与库龄风险一次看清 |
| 🗂 [**amz-real-fba-inventory-unnarf**](#-amz-real-fba-inventory-unnarf真实-fba-库存--排除远程配送) | 按站点导出排除 NARF 的真实本地仓 FBA 库存 |
| 🔧 [**amz-automotive-parts-fitment2keyword**](#-amz-automotive-parts-fitment2keyword汽车配件关键词组合生成器) | 汽车适配表展开成电商关键词矩阵 |
| 🔍 [**ian-search**](#-ian-search批量信息检索与补全) | 批量网页检索、供应商/展会信息清洗与单表补全 |
| 🕷 [**site-scraping**](#-site-scraping带反爬站点的批量抓取) | 逆向网站内部 API，绕验证码，并发抓取并验真 |
| 🔗 [**cf-share**](#-cf-share临时公网分享链接) | 本地文件十秒变临时公网下载链接 |
| 🔁 [**reverse-ssh-tunnel**](#-reverse-ssh-tunnel反向隧道把内网-ssh-挂到公网机) | 无公网机器也能被公网机稳定 SSH 进去 |

---

## 📦 安装方式

在 Codex 等支持 Agent Skills 的工具里，直接说（把 `<skill-name>` 换成目录名，比如 `amz-excess-inventory-check`）：

```
帮我安装这个 skill：https://github.com/Ian-nextai/Ian-Skills/tree/main/<skill-name>
```

你的 Agent 不支持 Skill 也没关系：把对应目录的 `SKILL.md` 全文下载下来，当成项目规则文件（或直接贴进对话）让 Agent 照着执行。

---

## ✨ Skills

<table>
<tr><td>

### 📦 amz-excess-inventory-check（FBA 冗余库存检查）

> *"亚马逊判定冗余、销量、库龄、仓储费，四张表一次看清该清哪些货。"*

分析 Amazon FBA 库存健康度，识别冗余库存与库龄风险，导出固定结构的 Excel 工作簿（分析总览 / 冗余库存 / 库存全量 / 数据检查）。

**数据来源**

| Mode | 来源 | 费用列 |
|---|---|---|
| A | Amazon 后台导出的三份 CSV | 完整 |
| B | Amazon MCP 报表网关（同样三份报表） | 完整 |
| C | 本地领星 MCP 网关 | **留空并标注**（领星不提供历史费用明细） |

**冗余优先级怎么定的**

先看 Amazon 的 `estimated-excess-quantity`，再结合销量与库龄分级：

| 级别 | 条件 |
|---|---|
| 🔴 P0 紧急 | 存在 366 天以上库存 |
| 🟠 P1 高 | 60 天零销，或存在 181 天以上库存 |
| 🔵 P2 中 | 30 天零销，或冗余量 ≥ 可售量的 50% |
| 🟢 P3 低 | 其余 Amazon 判定为冗余的库存 |

**容易踩的口径**

- 超龄附加费是**历史证据**，单凭它不构成 P0。
- 月度仓储费与超龄附加费的**期间往往不同**，不要相加当成"本月费用"。

> ⚠️ 脚本依赖 Codex 内置的 `@oai/artifact-tool`。非 Codex 环境下不用装它，让 Agent 换个表格库重写导出、或直接只交付分析结论即可；判定规则和四个 sheet 的结构不变，排版细节可省。

→ [SKILL.md](./amz-excess-inventory-check/SKILL.md) · [字段定义](./amz-excess-inventory-check/references/output-schema.md)

</td></tr>
<tr><td>

### 🗂 amz-real-fba-inventory-unnarf（真实 FBA 库存 · 排除远程配送）

> *"CA/MX 的可售数字里混着美国仓的 NARF 库存，这里只算真正放在本地仓的货。"*

按站点导出**物理存放在各国 FBA 仓**的库存，Excel 含 `汇总` + 每个站点一个明细 sheet + `数据检查`。

**为什么不能直接用 FBA Inventory API**

`amazon_sp_get_inventory` 和 All Inventory 报告给的是“可发往该站点”的口径，NARF 远程配送会把美国仓库存计入加拿大/墨西哥的可售数量。实测中多个 SKU 的 CA 站可售数量与美国站完全一致 —— 这些不是加拿大本地库存。

本 skill 改用 Inventory Ledger Summary，按 `Location` 列（FC 所在国家）过滤，只保留物理在站点所在国的结存。

**数据来源**

| 步骤 | 工具 |
|---|---|
| 站点列表 | `amazon_sp_list_marketplaces`（排除 Non-Amazon / Shadow） |
| 报告选择 | `amazon_sp_list_reports` 取每站点最新可用 Ledger 报告 |
| 库存明细 | `amazon_sp_get_report_document` 读 `GET_LEDGER_SUMMARY_VIEW_DATA` |
| Excel 导出 | `scripts/build_workbook.py`（openpyxl） |

**容易踩的口径**

- `Location = US` 的库存永远不计入 CA/MX/BR，否则又会把 NARF 共享库存算进来。
- 单次文档读取上限 1000 行；Ledger 行按日期倒序，最新日期分组通常完整，脚本会校验并在截断风险时标红。
- Ledger 有 2–7 天延迟，是快照不是实时库存；某个站点没有对应 Location 行表示本地仓无货，不是报表缺失。

> ⚠️ 需要 Node 18+ 与 Python 3.9+（openpyxl）。脚本带 PEP 723 头，`uv run scripts/build_workbook.py` 会自动装依赖。

→ [SKILL.md](./amz-real-fba-inventory-unnarf/SKILL.md) · [输出结构](./amz-real-fba-inventory-unnarf/references/output-schema.md)

</td></tr>
<tr><td>

### 🔧 amz-automotive-parts-fitment2keyword（汽车配件关键词组合生成器）

> *"把适配表展开成关键词矩阵，39 个区块一次出全。"*

把汽车适配表（Year / Make / Model / Cyl / Engine）展开成电商关键词矩阵，导出 3 个 sheet 的 Excel：关键词组合结果 / 测试摘要 / 原始适配数据。

**数据来源**

| 来源 | 做法 |
|---|---|
| Excel / CSV / TSV | `scripts/read_fitment.py` 自动映射中英文表头，并清洗排量列 |
| 图片截图 | Agent 用视觉读表，只取五列 |
| 粘贴的文本 / 聊天里的表格 | 直接解析成五列 |

**区块数是算出来的，不是手写的**

维度 5 个，区块数 = `n + 2^n - 1 + 3`：

| 维度 n | 区块数 |
|---|---|
| 4（适配表没有缸型列） | 4 + 15 + 3 = **22** |
| 5（含 `Cyl` 缸型） | 5 + 31 + 3 = **39** |

每个区块同时出**普通版**和 **+号限定符版**（`2021 Hyundai Santa Fe L4 2.5L sensor` ↔ `+2021 +Hyundai +Santa Fe +L4 +2.5L +sensor`）。
含连字符的行（`F-150`、`15400-PLM-A02`）自动追加**去连字符变体**，淡黄底色标出。
清单永远问脚本，不要背：`python scripts/build_combinations.py --list-sections`

**容易踩的口径**

- `L4` 和 `I4` 在无衬线字体里是**同一个竖条**。读错不会报错，只会让所有含 `Cyl` 的区块措词全歪。
- `Cyl` 和 `Engine` 是两列，不能合并：`5.7L V8 HEMI` 要拆成 `Cyl=V8` + `Engine=5.7L`。
- `Cyl` 整列恒定（比如全是 `L4`）时，含它的区块只是把现有组合各复制一份，没有区分度 —— 真有多缸型混排时才有意义。

> ⚠️ 需要 Python 3.9+。脚本用 PEP 723 声明了 `openpyxl`，`uv run` 会自动装；直接 `python` 执行需先 `pip install openpyxl`。

→ [SKILL.md](./amz-automotive-parts-fitment2keyword/SKILL.md) · [输出格式规格](./amz-automotive-parts-fitment2keyword/references/output-format.md) · [提取规则](./amz-automotive-parts-fitment2keyword/references/extraction.md)

</td></tr>
<tr><td>

### 🔍 ian-search（批量信息检索与补全）

> *"一份不完整清单，补成每行有值、每值有来源的单 Sheet 总表。"*

面向公司 / 供应商 / 参展商 / 商品清单的信息补全工作流：先合并内部数据与官方 API，再用官网和网页检索补缺口，最后过滤噪音、标注来源并产出 Excel。

**优先级**

| 级别 | 来源 |
| --- | --- |
| 1 | 用户提供的内部数据 |
| 2 | 官方活动 / 官方目录 / 官方 API |
| 3 | 企业官网（产品页、导航、meta、正文） |
| 4 | 网页检索结果 |
| 5 | 名称 / 分类 / 上下文推断（必须标注） |

内置脚本覆盖名称归一化、产品词提取、逐行回填和单 Sheet Excel 导出；联网部分调用环境里的 `web-access` skill，不内置任何账号或 API Key。

**适用场景**

- 批量查供应商 / 参展商 / 商品资料
- “爬展会官网并和已有表匹配”“没数据的去网上查”
- 给每条记录保留最终值、来源和证据链接
- 输出一个 Sheet，空白单元格表示源数据没有该项

> ⚠️ 已做脱敏：公开示例只使用占位公司名、保留域名和本地端口占位符。不要在实际使用脚本时把 API Key、Cookie、手机号或客户数据写回仓库。

→ [SKILL.md](./ian-search/SKILL.md) · [来源优先级](./ian-search/references/merge-priority.md) · [搜索源手册](./ian-search/references/sources.md)

</td></tr>
<tr><td>

### 🕷 site-scraping（带反爬站点的批量抓取）

> *"抓回来的数据有一半是错的，而且不会报错——这个 skill 教你怎么看出来。"*

面向有验证码、JS 渲染、会话绑定的商业站点：不硬刚反爬，而是**当成真实浏览器去用它自己的接口**。

**四步流程**

| 步骤 | 做法 |
| --- | --- |
| 1 找接口 | DevTools → Network → 操作页面 → 找到背后的 JSON 端点 |
| 2 建会话 | Playwright 持久化 profile + `--disable-blink-features=AutomationControlled` |
| 3 并发 | `page.evaluate` 里 `Promise.all`，8 并发实测 345–380 查询/分钟（串行仅 ~40） |
| 4 验真 | 字段缺失率、名称匹配、年份校验三道筛 |

**最有价值的一条经验**

RockAuto 返回的每条记录都有 `car_code`。实测 5,713 条匹配记录中 1,585 条（28%）为空。按年份是否正确来验：

| `car_code` | 年份在 ±2 年内 |
| --- | --- |
| 非空 | 4,128 / 4,128 = **100%** |
| 空 | 449 / 1,430 = **31%** |

**`car_code` 为空 = 模糊名称命中，整条不可信。** 这类记录长得和正常记录一模一样，不丢会让整批结果出现约三成隐性错误。

推广：任何可选字段如果缺失率异常高，先假设「缺失 = 不可信」，再用已知正确样本反向验证。

**其余常见坑**

- `payload` 要 `JSON.stringify` 两次，传对象不报错但返回空
- 在 `about:blank` 上 fetch 全部返回空，必须先 `goto` 目标域名
- 一次查询返回的是该车型**全代际**，不是查询年份——按车型聚合，别逐条比年份
- 同名不同车：`VW Gol` ≠ `VW Golf`、`MG GS` ≠ `Lexus GS`、`BMW C 400 GT`（摩托）≠ `BMW 430i`
- **目录收录 ≠ 当地销售**：RockAuto 收录 LADA，不代表它在北美卖过

内置两个脚本：`ra_session.py`（会话 + 并发查询模板）、`validate_matches.py`（匹配结果验真），后者在真实 4,853 条查询上实测跑通，可信率 69%，其中 12% 是正确丢弃的模糊命中。

> ⚠️ 需要 Python 3.9+ 与 `playwright`（`pip install playwright && playwright install chromium`）。只抓公开数据，控制频率，不写入任何账号、Cookie 或代理凭据。

→ [SKILL.md](./site-scraping/SKILL.md) · [RockAuto 接口参考](./site-scraping/references/rockauto-api.md) · [踩坑记录](./site-scraping/references/pitfalls.md)

</td></tr>
<tr><td>

### 🔗 cf-share（临时公网分享链接）

> *"聊天工具发不了附件，就把文件变成一条十秒有效的下载链接。"*

用 Cloudflare Quick Tunnel 把本地一个文件或目录临时暴露成 `*.trycloudflare.com` 公网下载地址，适合往只能贴文本的聊天、webhook 或邮件里交付报表和图片。

**四步流程**

| 步骤 | 做法 |
| --- | --- |
| 1 隔离 | 在 `/tmp` 建独立分享目录，只把目标软链 / 复制进去，不暴露父目录 |
| 2 起服务 | `python3 -m http.server` 只绑 `127.0.0.1`，端口默认随机 |
| 3 建隧道 | `cloudflared tunnel --url` 指到本地端口，从日志里取出隧道域名 |
| 4 交付 | 脚本直接输出 `SHARE_URL` 和 `CLEANUP_CMD` 两行 |

**用完就销毁**

脚本成功后隧道继续在后台跑，输出里的 `CLEANUP_CMD` 是 kill 掉两个进程并删临时目录。执行它，链接立即失效。

**容易踩的口径**

- 链接是**公开**的，拿到 URL 就能下载 —— 别分享含密钥、账号或客户隐私的文件
- Quick Tunnel 不用 Cloudflare 账号，但域名随机、重启即变，不能当固定地址
- 目录模式会把整个目录复制出去，分享前先清掉 `.env`、日志、备份
- cloudflared 走 QUIC / HTTP2，设 `https_proxy` 一般无效；网络出不去时先解决出口
- 同一台机器长期自动跑，每次生成新链接前先清理上一次的进程，否则会越积越多

> ⚠️ 需要 `cloudflared`（脚本默认找 `/usr/local/bin/cloudflared`，可用 `CLOUDFLARED_BIN` 覆盖）、`python3` 与 `curl`。

→ [SKILL.md](./cf-share/SKILL.md) · [脚本](./cf-share/scripts/cf-share.sh)

</td></tr>
<tr><td>

### 🔁 reverse-ssh-tunnel（反向隧道：把内网 SSH 挂到公网机）

> *"没有公网 IP 的容器、沙箱、内网机，也能被公网机在 localhost:10022 直接 ssh 进去。"*

由"没有入口"的那一端主动出站，在公网机上开一个只绑 `127.0.0.1` 的监听口，再把该口流量送回本机 sshd。
两把密钥、两个方向，权限完全隔离：**公网机可以控制目标机，目标机碰不到公网机。**

**链路**

```
目标机 A（NAT 后） ──① 主动出站 ssh ──> 公网机 B
                                        B 监听 127.0.0.1:10022
B ──② ssh -p 10022 -i target_login 127.0.0.1 ──> A 的 sshd:22
```

**权限隔离怎么保证**

| 限制 | 作用 |
|---|---|
| `command="/bin/false"` | A 在 B 上开不了 shell |
| `permitlisten="127.0.0.1:10022"` | 只能开这一个监听口 |
| `permitopen="127.0.0.1:1"` | 堵死 `-L` 转发 |
| `no-pty` / `no-agent-forwarding` / `no-X11-forwarding` / `no-user-rc` | 关掉其余一切 |
| `GatewayPorts no` | 监听不暴露到公网网卡 |

**最容易踩的坑**

- 公钥手抄错一个字符 → `Permission denied`，两边都"看起来对"。**必须 `ssh-keygen -lf` 比指纹。**
- 隧道公钥加 `from=` → 出站方是 NAT 出口，地址会变，必被拒。
- **`pkill -f "ssh ... <IP>"` 会杀掉自己当前会话**，隧道和唯一入口同时消失。
- 前台 `ssh -N -R` 关窗即断，必须 `setsid nohup ... & disown`，日志里要能看到 `pid`。
- 两台目标机用同一端口 → 第二台 `remote port forwarding failed`，按 10022/10023 顺延。

**持久化选型**

| 目标机环境 | 做法 |
|---|---|
| 有 systemd | `Restart=always` 的 unit |
| 有 supervisord（无 systemctl） | 写 include 目录里的 `[program:]`，XML-RPC 热加载 |
| 容器，什么都没有 | `flock` 单实例 + `while` 重连脚本，`setsid nohup` 拉起 |

容器会被重建时，**重建脚本要存在公网机上**——放目标机里会一起被抹掉。

> ⚠️ 需要两端都有 `openssh`。目标机必须能出站到公网机的 SSH 端口，否则方案不成立。

→ [SKILL.md](./reverse-ssh-tunnel/SKILL.md) · [恢复手册模板](./reverse-ssh-tunnel/references/recovery-playbook.md) · [排障](./reverse-ssh-tunnel/references/troubleshooting.md)

</td></tr>
</table>

---

## 🌟 关于

我是 Ian，这些 Skill 都是自己业务里跑通之后才搬出来的。

开源出来如果对你有帮助，给个 ⭐ 就行。有问题或建议，欢迎在 Issues / Discussions 里说一声。

---

<div align="center">

[MIT License](./LICENSE) · 自由使用 / 修改 / 再分发

Made by [@Ian-nextai](https://github.com/Ian-nextai)

</div>
