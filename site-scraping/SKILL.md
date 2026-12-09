---
name: site-scraping
description: >-
  抓取有反爬保护的商业网站（RockAuto 等）的实用方法：从浏览器网络面板逆向出前端内部 API、用 Playwright 持久化会话绕过验证码、在页面内并发 fetch 提速、以及识别"看似成功其实错配"的假数据。当任务需要批量取一个网站的车型/商品/目录数据，直接 requests 拿不到、或用搜索框手工查太慢时使用。触发场景：爬 RockAuto、批量查车型市场、逆向网站内部 API、绕过验证码、页面内并发请求、验证爬取结果可信度。
---

# site-scraping：带反爬站点的批量抓取

面向**有验证码、有 JS 渲染、有会话绑定**的商业站点。核心思路不是"硬刚反爬"，而是**当成真实浏览器去用它自己的接口**。

## 何时使用

- 目标站点直接 `requests` 返回空、返回验证码页、或数据在 JS 里渲染
- 需要按几百上千条记录批量查询，手工点太慢
- 已经抓到数据，但不确定里面有多少是"看着对其实错"
- 需要判断某车型/商品属于哪个市场（US / CA / MX）

若目标站点有公开官方 API（带 key），优先用官方 API，不必启动本 skill。

## 核心信条

1. **先开 DevTools 找接口，再写爬虫。** 页面上每一次搜索、翻页、展开，背后都有一个 JSON 接口。找到它，就等于拿到了官方 API。
2. **会话比代码重要。** 验证码考的不是你的解析能力，是"这个会话像不像人"。用持久化的真实浏览器 profile。
3. **并发在页面内做，不在进程内做。** 用 `page.evaluate` 里的 `Promise.all`，走浏览器自己的连接池和 Cookie。
4. **抓到的数据必须验真。** 一个字段缺失往往意味着整条记录不可信，而不是"这条恰好没填"。

---

## Step 1：逆向出内部 API

打开目标页 → DevTools → Network → 筛 `Fetch/XHR` → 操作页面（搜索/翻页）→ 看请求。

RockAuto 的实例（已实测）：

| 用途 | 端点 | 请求体 |
| --- | --- | --- |
| 站点内搜索建议（**推荐入口**） | `POST /catalog/searchapi.php` | `{func:"catalogtopbarsuggest", payload:"<json string>"}` |
| 车型树展开（拿市场标记） | `POST /catalog/catalogapi.php` | `{func:"navnode_fetch", payload:"<json string>"}` |
| 品牌页标签 | `POST /catalog/catalogapi.php` | `{func:"tab_fetch", ...}` |
| 买家指南 | `POST /catalog/catalogapi.php` | `{func:"getbuyersguide", ...}` |

注意 `payload` 是**二次编码的 JSON 字符串**，不是对象。这是最容易写错的一步。

```js
body: JSON.stringify({
  func: 'catalogtopbarsuggest',
  payload: JSON.stringify({ is_search: 0, tab: 'catalog', text: '2019 nissan qashqai', selectedcarcode: 0, carcode: 0 }),
})
```

详细字段和响应结构见 [references/rockauto-api.md](references/rockauto-api.md)。

---

## Step 2：建立可信会话

```python
from playwright.sync_api import sync_playwright

with sync_playwright() as p:
    ctx = p.chromium.launch_persistent_context(
        PROFILE_DIR,                       # 固定目录，复用 Cookie 和指纹
        headless=False,                    # 首次建会话建议有头
        args=['--disable-blink-features=AutomationControlled'],
        user_agent='Mozilla/5.0 ... Chrome/131.0.0.0 Safari/537.36',
    )
    pg = ctx.pages[0] if ctx.pages else ctx.new_page()
    pg.goto('https://www.rockauto.com/en/catalog/', wait_until='domcontentloaded')
```

要点：

- **持久化 profile 是复用的关键**。验证码过一次，后续几天都省事。
- 启动后先 `goto` 一个正常页面，**不要直接在 `about:blank` 上 fetch**。
- 判断是否被拦：`!!document.querySelector('input[name=captchacode]')`。有就是被拦。
- 被拦时**不要反复重试**，那只会加深风控。手动过一次，或换 profile。

完整可跑模板见 [scripts/ra_session.py](scripts/ra_session.py)。

---

## Step 3：页面内并发

```js
await page.evaluate(async (queries) => {
  const out = [];
  for (const q of queries) {                      // 分批，不要一次几百条
    const batch = await Promise.all(q.map(async (text) => {
      const r = await fetch('/catalog/searchapi.php', { method: 'POST', headers: {'Content-Type':'application/json'}, body: ... });
      return { text, json: await r.json() };
    }));
    out.push(...batch);
  }
  return out;
}, chunkedQueries)
```

- 并发度 **8 左右**是实测甜点（RockAuto 约 345–380 查询/分钟；串行只有 ~40/分钟）。
- 每批之间加 **200–500ms 间隔**，别把并发拉满成 DoS。
- 结果**立刻落盘**，别攒到最后。爬一半被拦，前面不至于白跑。
- 断点续跑：读已有 JSON，用 query 做 key 跳过已完成项。

---

## Step 4：验真（最容易忽略、也最值钱的一步）

抓回来的数据要过三道筛，否则会得到"看起来完整、实际一半是错的"结果。

### 4.1 识别字段级不可信信号

以 RockAuto 为例，实测统计了 4,853 次查询：

| 信号 | 含义 | 处理 |
| --- | --- | --- |
| `car_code` 为空 | 该条是模糊名称命中，不是精确车型 | **年份只有 31% 对得上，直接丢弃** |
| `car_code` 非空 | 精确车型记录 | 年份 100% 对得上，可信 |
| 一次查询返回跨 20+ 年份 | 返回的是该车型全代际，不限于查询年 | 按 model 聚合，不要按年份逐条判 |
| `raw_count` > 0 但 `matched` 为空 | 搜到了但没解析出可用记录 | 当作"无结果"，不要当"有结果" |

这条 `car_code` 规则是本 skill 最有价值的经验：**任何"可选字段"如果缺失率异常高，先假设缺失=不可信，用已知正确样本反向验证。**

### 4.2 校验名称匹配

查询词 `seat ibiza` 命中 `seat ibiza` 是正常的；命中 `seat` 或 `chrysler` 是误撞。

```python
def same_model(query, hit):
    q, h = words(query), words(hit)   # 去品牌前缀、去代际后缀 ii/iii/mk
    return q == h or q in h or h in q
```

必须处理的两类噪音：
- **品牌当车型**：`VW Gol` → `Volkswagen Golf`（Gol ≠ Golf，两个车系）
- **同名跨品牌**：`MG GS` → `Lexus GS`，必须先比 make

### 4.3 交叉验证

单一来源不下结论。至少两个独立来源一致，或有一个权威来源（原厂目录、OEM 号反查）。

---

## 常见坑

| 坑 | 现象 | 对策 |
| --- | --- | --- |
| `payload` 传了对象 | 400 或空响应 | 必须 `JSON.stringify` 两次 |
| 在 `about:blank` 上 fetch | 空字符串，status 200 | 先 goto 目标域名的真实页面 |
| 并发拉满 | 中途全部返回空 | 降到 8 并发 + 批间隔 |
| 无头模式首次访问 | 立刻要求验证码 | 首次用有头，跑通后再无头 |
| 只看 `raw_count` | 以为抓到了 | 要看 `matched` 里是否有可用字段 |
| 按查询年份逐条判 | 大量"年份错配" | 一次查询返回的是全代际，按车型聚合 |
| 把"未收录"当"不存在" | 漏判 | RockAuto 收录大量非美市场车，收录≠当地销售 |

## 交付前核验

1. 总查询数 / 成功数 / 空结果数
2. 可信记录占比（`car_code` 非空比例）
3. 误撞样本 5–10 条，说明判定依据
4. 交叉验证覆盖率：多少条有两个以上来源
5. 明确列出"仍不可信"的条目，不要混进结论

## 合规

- 只抓公开可访问的数据，遵守目标站点的 `robots.txt` 与服务条款
- 控制频率，不要对站点造成压力
- 不绕过付费墙、不抓取需登录的私有数据
- 不在脚本和仓库里写死账号、Cookie、代理凭据；用环境变量或本地配置

## 文件

| 路径 | 用途 |
| --- | --- |
| `scripts/ra_session.py` | Playwright 持久化会话 + 并发 suggest 查询模板 |
| `scripts/validate_matches.py` | 匹配结果验真：car_code 规则、同车型判定、年份校验 |
| `references/rockauto-api.md` | RockAuto 接口字段、响应结构、市场标记含义 |
| `references/pitfalls.md` | 实战踩坑记录与量化数据 |
