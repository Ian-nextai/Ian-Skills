# RockAuto 内部 API 参考

全部来自实测流量（2025-12 抓取 4,853 次查询验证）。RockAuto 未公开这些接口，字段可能随时变化——脚本失败时先重开 DevTools 重新对一遍。

## 通用约定

- 全部为 `POST`，`Content-Type: application/json`
- 响应是 JSON（个别情况返回整页 HTML，见下方"异常响应"）
- **需要有效会话 Cookie**，否则返回空字符串或验证码页
- `payload` 字段是**字符串化的 JSON**，不是对象

```js
fetch(url, {
  method: 'POST',
  headers: {'Content-Type': 'application/json'},
  body: JSON.stringify({ func: '<func name>', payload: JSON.stringify(payloadObject) })
})
```

---

## 1. `catalogtopbarsuggest` — 站点搜索建议

**端点**：`POST /catalog/searchapi.php`

**请求**

```json
{
  "func": "catalogtopbarsuggest",
  "payload": "{\"is_search\":0,\"tab\":\"catalog\",\"text\":\"2019 nissan qashqai\",\"selectedcarcode\":0,\"carcode\":0}"
}
```

| 字段 | 说明 |
| --- | --- |
| `is_search` | `0` = 自动补全模式（推荐）；`1` = 完整搜索 |
| `text` | 查询文本，格式 `年份 品牌 车型 [排量]` 效果最好 |
| `selectedcarcode` | 已选中车辆的 car code，无则 `0` |
| `carcode` | 同上，无则 `0` |

**响应**

```json
{
  "Suggestions": [
    {"Type": "GroupTitle", "Text": "<div>Vehicles</div>"},
    {
      "Type": "Car",
      "Year": "2019",
      "Make": "nissan",
      "Model": "qashqai",
      "Engine": "2.0l l4",
      "CarCode": "3441613",
      "VehicleClass": "us,ca,mx",
      "GroupName": "body & lamp assembly",
      "PartTypeDesc": "door lock actuator",
      "SelectedValue": "2019 nissan qashqai 2.0l l4 door lock actuator"
    }
  ]
}
```

**关键字段**

| 字段 | 可信度 | 说明 |
| --- | --- | --- |
| `CarCode` | 高 | 精确车型 ID。**为空 = 模糊命中，整条不可信** |
| `VehicleClass` | 高 | 市场标记，见下表 |
| `Year` / `Make` / `Model` / `Engine` | 高（CarCode 非空时） | 精确车型 |
| `Type` | — | `Car` / `Part` / `GroupTitle`，过滤只要 `Car` |

**为什么推荐这个接口**：它是唯一**直接返回 `CarCode` + `VehicleClass` + 精确车型**的入口。`navnode_fetch` 只能拿到市场列表，拿不到具体车款对应关系。

---

## 2. `navnode_fetch` — 车型树展开

**端点**：`POST /catalog/catalogapi.php`

**请求**

```json
{
  "func": "navnode_fetch",
  "payload": "{\"catalog\":\"honda\",\"year\":\"2018\",\"car\":\"\",\"make\":\"HONDA\",\"idepth\":\"2\",\"groupindex\":\"\",\"parentgroupindex\":\"\",\"tab\":\"catalog\",\"jsdata\":\"\"}"
}
```

**响应结构**

```json
{
  "html_fill_sections": { "navchildren[134]": "<div class=\"ranavnode\">...</div>..." },
  "jsn":       { "groupindex": "...", "tab": "catalog", "idepth": "...", "make": "...", "nodetype": "..." },
  "collected_javascript": "..."
}
```

`html_fill_sections` 的值是 HTML 字符串，每个车型节点里嵌一个隐藏 input，其 `value` 是 HTML 转义过的 JSON：

```
value="{&quot;groupindex&quot;:&quot;1&quot;,&quot;tab&quot;:&quot;catalog&quot;,
        &quot;idepth&quot;:1,&quot;make&quot;:&quot;HONDA&quot;,&quot;year&quot;:&quot;2026&quot;,
        &quot;nodetype&quot;:&quot;year&quot;,
        &quot;jsdata&quot;:{&quot;markets&quot;:[{&quot;c&quot;:&quot;US&quot;},{&quot;c&quot;:&quot;CA&quot;},{&quot;c&quot;:&quot;MX&quot;}],
                       &quot;mktlist&quot;:&quot;US,CA,MX&quot;,&quot;Show&quot;:1}}"
```

**解析方法**

```python
import html, json, re

def parse_navnodes(section_html: str):
    text = html.unescape(section_html)
    out = []
    for m in re.finditer(r'navnodeunique\[([^\]]+)\]', text):
        out.append(m.group(1))          # 例：catalog-honda-2026
    # markets 在 jsdata 里，按节点顺序对应
    for m in re.finditer(r'&quot;mktlist&quot;:&quot;([^&]*)&quot;', section_html):
        out_markets = m.group(1)        # 例：US,CA,MX
    return out
```

**注意**

- 一次返回**整个层级**（如某品牌全部年份），不是单个节点
- `mktlist` 与节点**按出现顺序对应**，要一起遍历，不要分开解析
- 实测某品牌 116 个节点里 `mktlist` 出现 58 次（每个年份节点各一次）

---

## 3. 市场标记 `VehicleClass` / `mktlist`

取值全集（实测）：

| 值 | 含义 |
| --- | --- |
| `us,ca,mx` | 三国都有 |
| `us,ca` | 美加 |
| `us` | 仅美国 |
| `ca` | 仅加拿大 |
| `mx` | 仅墨西哥 |
| `us,mx` / `ca,mx` / `mx,ca` / `mx,us` / `ca,us` / `ca,mx,us` 等 | 顺序不固定，**按集合处理，不要按字符串比较** |
| `other` | 美加墨之外的市场 |

```python
def markets(v):
    return {c.strip().lower() for c in str(v or '').split(',') if c.strip()}
```

`other` 只会与 `mx` 同时出现（实测无 `other,us` 组合）——南美/欧洲车型通常归入 `mx` 或 `other`。

---

## 4. 异常响应

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `status 200` + 空字符串 | 会话失效或被判定为机器人 | 重新建会话，或手动过验证码 |
| `status 200` + 整页 HTML | 接口名或 payload 错误，被重定向到页面 | 检查 `func` 拼写和 payload 二次编码 |
| HTML 里含 `input[name=captchacode]` | 被要求验证码 | 停手，人工处理 |
| `raw_count > 0`，`matched` 为空 | 搜到了但没解析出车型 | 当无结果处理 |

**检测验证码**

```python
blocked = page.evaluate("!!document.querySelector('input[name=captchacode]')")
```

---

## 5. 页面 URL（可绕过接口直接取 HTML）

部分数据可以直接抓页面，比调接口简单：

| 页面 | URL |
| --- | --- |
| 品牌目录 | `/en/catalog/<make>` |
| 品牌年份 | `/en/catalog/<make>,<year>` |
| 零件搜索 | `/en/partsearch/?partnum=<OE>` |

零件搜索页是 **JS 渲染**，`requests` 拿到的 HTML 里没有结果。必须用 Playwright 等渲染完成，或改走 `catalogtopbarsuggest`。

页面的 `jsdata` 里也有市场标记，结构和 `navnode_fetch` 一致。
