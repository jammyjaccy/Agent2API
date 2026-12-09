# 积分消耗显示原始账号 ID -- 定位, 根因与修法

日期: 2026-12-09
代码基线: worktree `credits-name`, HEAD = `10d1a1d2` = tag `v3.6.6` (与线上容器 `ghcr.io/aimod-cc/agent2api:3.6.6` 同一份源码)
线上: `/home/software/agent2api/docker-compose.yml`, 容器 `agent2api`, 面板 `127.0.0.1:3067 -> 容器 3066`, 网关 `3065`
本文件只做调查与方案, 未改任何代码, 未动容器, 未动数据库.

---

## 1. 界面在哪

面板 (https://agent2api.ebuzz.cn -> 127.0.0.1:3067 -> 容器 3066) 的 **报表页 (overview, 面包屑名 "报表")** 里的
**"积分消耗" 卡片**, 默认视图 "按天查看", 另一视图 "账号排行". 不是我们自己写的统计.

- 卡片组件: `desktop-tauri/ui-islands/src/islands/report/credit-panel.tsx:79` (`id=report-credit-panel`, `CardTitle` = 积分消耗)
- 账号名列: `credit-panel.tsx:22`, 取 `row.label`, 当 `label === id` 时前端会截成 `...末6位` (`credit-data.ts:15 creditAccountShortLabel`);
  悬停 title 与 "按天查看" 图表头部的 scope 文案 (`credit-daily-chart.tsx:20`) 给的是完整原值, 所以看到的是原始 ID.
- 数据请求: `report-page.tsx:265-284 loadCredits` -> 桌面桥 `desktop-tauri/src-tauri/src/bridge.rs:1036 getStatsCredits`
  (Web 形态走 `desktop-tauri/src-tauri/server/src/web_shim.rs:2585`), 后端 `GET /api/stats/credits`.

线上 UI 包已确认包含该卡片: 容器内 `/app/ui/islands/ui.js` 命中 `report-credit-panel` 与 `slice(-6)` 截断逻辑.

---

## 2. 数据从哪来

链路:

```
余额查询成功 (usage_records::write_result)
  -> core::credit_snapshots 写 account_credit_snapshots (account_id, wallet_type, ts, credit_used ...)
GET /api/stats/credits
  -> api::stats_api::stats_credits            stats_api.rs:248
  -> RequestStats::credit_report              request_stats.rs:796
       1) credit_range(...)                   区间边界
       2) account_names(conn, start, end)     request_stats.rs:154   <- 账号 id -> 展示名 的唯一来源
       3) credit_snapshots::load_report(&names, ...)
            -> build_report(...)               credit_snapshots.rs:736
                 let label = names.get(account_id).filter(非空).unwrap_or(account_id);   credit_snapshots.rs:753
```

`account_names` 有两条来源:

1. **主来源**: 区间内每天 `request_daily.account_stats` 里留下的 `accountId/accountName` 快照
   (写入点 `request_stats/aggregate.rs:398 fold_into_daily -> push_account_accum`). 也就是说
   **只有在本区间内真的发过网关请求的账号, 才在这里留下名字**.
2. **回退来源** (`request_stats.rs:176-201`): 对第 1 条没覆盖到的账号, 直接
   `SELECT id, data FROM accounts`, 然后把 `data` 当**明文 JSON** 解析 (`request_stats.rs:188`), 取
   `displayName -> name -> nickname -> email`.

---

## 3. 为什么显示 ID -- 根因

**回退分支把密文当明文 JSON 解析, 必然失败, 于是所有 "本区间内没有请求快照" 的账号都回落到 id.**

证据链 (全部只读):

1. `accounts.data` 自 **2026-10-14** (`9feb66f9`, "账号凭证与网关 Key 加密落库") 起整列是
   `enc1:` AES-256-GCM 信封 (`core/account_store/sql.rs:124-150 decode_value/decode_data`,
   `core/crypto.rs`), 不再是 JSON 文本.
   实测: 17 行账号 `data` **全部** 以 `enc1:` 开头, 0 行明文.
2. 上述回退分支是 **2026-11-27** (`7deab830`, CodeRabbit 审查那一轮) 才加进来的, 比加密落地晚五周;
   它按明文写的, 上线即失效: `serde_json::from_str::<Value>("enc1:...")` 恒 Err, 分支静默 `continue`.
3. 所以 `names` 只可能来自 `request_daily`, 其余账号 `label` 只能等于 `id` (`credit_snapshots.rs:753`).
4. 名字数据本身是齐的: `GET /api/accounts` 17 个账号**全部**带 `displayName`
   (由 `store_view.rs:683-692` 注入, 实现 `store_view.rs:918 display_name_of`, 与账号页同一口径);
   `accounts.data` 解密后也确有 `name/nickname` (例: `...ed96a1` = 马玉辉, `...a12082` = 天天开心).

实测对照 (`GET http://127.0.0.1:3067/api/stats/credits`):

| range | 原始 ID 行数 | 说明 |
|---|---|---|
| `all` (2026-12-06..12-09) | 4 | workbuddy `ab31..`(416) / `44e6..`(326) / `1e82..`(320) / `eccd..`(143); `7661..` 因 12-06 有 2 条请求而显示 "花落无痕" |
| `today` (12-09) | 5 | 上面 4 个 + `7661..`(556) -- 它今天没有网关请求, 又变回 ID |
| `7` / `30` | 4 | 同 `all` |

补充: 这些 workbuddy 账号的积分消耗来自**其他客户端直接用上游**, 本网关没有转发记录,
所以 `request_daily` 永远不会有它们的名字快照 -- 回退分支本是专为这种情况写的, 却正好是坏的.

其它旁证: `checkin_records.account_name` 里同一批账号是明文 "马玉辉 / 天天开心 / 小马 / 一片云 / 花落无痕",
说明 "账号 -> 名字" 映射在库里有的是, 缺的只是积分报表这条读链上的解密/查表.

---

## 4. 有几种修法, 各自代价

前提: 名字是**读时**从 `names` 映射算出来的 (`credit_snapshots.rs:753`), 而 `names` 的两个来源
一个受请求记录约束 (数据层补不出来), 一个被加密挡住 (代码层). 所以
**不存在 "只改数据, 不重建镜像" 的修法**. 理由逐条:

- 直接往 `request_daily.account_stats` 里塞名字: 该列是聚合产物, 下次 `rebuild_day`/`fold_into_daily`
  会按明细整行重写; 且没有请求的账号本来就不该出现在里面. 塞了也会被冲掉, 且污染报表.
- 直接把 `accounts.data` 改回明文 JSON: 启动时 `store_admin.rs:905 encrypt_legacy_accounts`
  -> `sql.rs:644 encrypt_legacy_rows` 会把所有非 `enc1:` 行重新加密 (幂等, 无 kv 标记),
  改一次白改; 而且等于主动破坏 "单独拷走库文件看不到凭证" 这条特性.
- 前端自己查 `/api/accounts` 再映射: 前端代码同样打进镜像 (`Dockerfile:136 COPY desktop-tauri/ui /app/ui`),
  一样要重建, 而且把一个后端该做的 join 推给前端, 会与 "账号页/日志/报表同一份展示名" 的既有约定分叉.

下面是三种可行修法.

### 修法 A (备用): 在 `stats_api::stats_credits` 用账号存储的 displayName 补齐

位置: `desktop-tauri/src-tauri/server/src/server/api/stats_api.rs:274-281`

```rust
let stats = state.request_stats();
let store = state.store().clone();               // AccountStore: Clone (Arc)
let result = tokio::task::spawn_blocking(move || {
    stats.credit_report(&requested, custom).map(|mut value| {
        fill_credit_labels(&store, &mut value);
        value
    })
}).await;
```

新增一个纯函数 (同文件底部):

```rust
/// 积分报表里 label 仍等于 id 的行 (本区间没有请求快照, 或快照名为空) 用账号页同一份
/// displayName 补上; 已删除的账号保持 id. 只有确实存在缺名行时才读一次账号表.
fn fill_credit_labels(store: &crate::server::core::account_store::AccountStore, value: &mut Value) {
    let Some(accounts) = value.get_mut("accounts").and_then(Value::as_array_mut) else { return };
    let missing = accounts.iter().any(|row| {
        row.get("id").and_then(Value::as_str) == row.get("label").and_then(Value::as_str)
    });
    if !missing { return }
    let snapshot = store.list_accounts();        // 与 /api/accounts 同一份公开形态
    let names: HashMap<String, String> = snapshot.get("accounts").and_then(Value::as_array)
        .into_iter().flatten()
        .filter_map(|account| Some((
            account.get("id")?.as_str()?.to_string(),
            account.get("displayName")?.as_str()?.to_string(),
        )))
        .collect();
    for row in accounts {
        let (Some(id), Some(label)) = (row.get("id").and_then(Value::as_str),
                                       row.get("label").and_then(Value::as_str)) else { continue };
        if label != id { continue }
        if let Some(name) = names.get(id).filter(|name| !name.is_empty() && name.as_str() != id) {
            row["label"] = json!(name);
        }
    }
}
```

- 优点: 走账号页同一份展示名 (备注名 / 邮箱优先 / 昵称 / 标识 / id 全部一致), 插件家账号也覆盖;
  不碰 `request_daily` 那条 DB 锁内的路径; 只有存在缺名行才多读一次账号表 (管理接口, 用户点一下级别).
- 缺点: 多一次账号表读取 (17 行, 解密成本可忽略); `request_stats::account_names` 里那段死代码仍在.

### 修法 B (根治, 最小 diff): 让 `account_names` 的回退分支解密

位置: `desktop-tauri/src-tauri/server/src/server/request_stats.rs:176-201`
外加 `core/account_store/store_view.rs:918` 把 `display_name_of` 改成 `pub(crate) fn`.

```rust
// 回退: 对 request_daily 里没出现过的账号, 从 accounts 表读出展示名.
// data 列自 v14 起是 enc1: 密文 (见 core::account_store::sql 模块头), 必须走 decode_data,
// 直接 serde_json::from_str 只会得到 Err 并静默放弃.
let mut fallback = conn.prepare("SELECT id, data FROM accounts")?;
let rows = fallback.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?;
for row in rows {
    let (id, data) = row?;
    if names.contains_key(&id) { continue }
    if let Ok(record) = crate::server::core::account_store::sql::decode_data(&data) {
        // display_name_of 读 name / nickname / email / nameCustom / provider 五个键,
        // 记录字段里都有 (只少了公开形态注入的 displayName, 本函数不需要它)
        let name = crate::server::core::account_store::store_view::display_name_of(record.fields(), &id);
        if !name.is_empty() && name != id { names.insert(id, name); }
    }
}
```

- 优点: 只改两处, 根因所在, 输出与账号页同一口径 (复用 `display_name_of`), 不多读账号表.
- 缺点: 解密发生在 `request_stats` 的 `Db::with` 闭包内, 会走 `core::crypto::open` (读 `account.key`,
  不碰数据库). 唯一需要留意的是 `core::crypto` 里那条 `logging::verbose` (仅在 `AGENT2API_ACCOUNT_KEY`
  设了但格式非法, 且开了 verbose 时才触发): 它要写 `logs` 表, 属于同线程重入 DB 锁. 该重入由
  `db/mod.rs:120-152` 的 `ThreadLockGuard` 拦下并降级返回 None, **不会死锁**, 只丢那一行 debug 日志;
  本机该 env 未设 (走密钥文件), 这条路径实际不触发.
- 若评审要求"闭包内绝不碰 DB 相关调用", 就把回退读出的 `(id, data)` 带出闭包再解密 -- 但那需要把
  `names` 的补齐拆到 `credit_report` 的第二个阶段, 改动比 A 还大, 此时不如直接用 A.

### 修法 C (不自己改, 交给上游)

同样的问题在上游 `aimod-cc/Agent2API` 的 `v3.6.6` / `main` / `beta` 三处代码里**一模一样**
(已比对: `git diff HEAD upstream/main|upstream/beta -- request_stats.rs` 该段无差异), 上游也没有更新版本.
可以提 issue (附本文件第 3 节的证据), 等后续版本修好后按正常升级流程换 tag.
代价: 最省事但不可控; 时间上等不起.

### 三种修法都要重建镜像

A 和 B 都只改 Rust (server crate), 前端不用动; 但 `agent2api-server` 二进制与 `ui/` 都打在镜像里
(`Dockerfile:130-138`), compose 写死 `image: ghcr.io/aimod-cc/agent2api:3.6.6`, 所以:

- 正式路径: 本机 `docker build -t agent2api:3.6.6-credits-name .` (多阶段, 需要拉 `rust:1-bookworm`,
  首次全量编译 server crate, 估计 10-20 分钟, 磁盘约 +2GB), 然后改 compose 的 image 行并 `up -d`.
  这属于升级动作, 需要 Jimmy 点头.
- 临时验证路径 (可选, 同样要点头): 用一次性 rust 容器编出 `agent2api-server`, 先把容器里原二进制
  `docker cp` 到宿主机备份, 再把新二进制 `docker cp` 进容器并 `docker restart agent2api`.
  容器重建 (`up --force-recreate`) 后会回到原二进制, 可回滚. 适合 "先看一眼名字对不对" 再决定要不要正式重建.
- 本机没有 Rust 工具链 (`cargo` 不存在), 不能直接在宿主机编译.

---

## 5. 推荐

**先 B, 需要时补 A.** 理由: B 是根因且只有两处改动, 复用 `display_name_of` 保证与账号页/日志/签到
同一份展示名; 它把 `account_names` 那段从 "写死必然失败" 的死代码修成真正能用的回退,
以后任何走 `credit_report` 的场景都受益. A 作为备用方案 -- 如果评审不愿意在 `Db::with` 闭包里解密,
就改用 A, 效果相同, 只是多读一次账号表.

落地顺序 (每一步等确认):

1. 在 worktree 打 B 的补丁 (2 文件, 约 8 行), 附单元测试:
   `request_stats/tests.rs` 里加一条 -- 造一条 `enc1:` 的账号行 (用 `crypto::seal`) + 一条空 `request_daily`,
   断言 `credit_report` 的 `label` 是名字而不是 id.
2. 本机 `docker build`, 起一个**隔离**实例验证 (`AGENT2API_PROXY_HOME` 指向临时空目录,
   `AGENT2API_PROXY_PORT=13065`, `AGENT2API_HOST=127.0.0.1`, 见 AGENTS.md 的隔离要求), 用临时库跑一遍.
3. 验证通过后再改 compose 换 image, 这一步单独批准.

回滚: 保留旧镜像 tag (`ghcr.io/aimod-cc/agent2api:3.6.6`) 不动, compose 改回即可;
数据库 schema 无变更, 无迁移风险.

---

## 6. 附: 本次调查用到的只读命令

```bash
# 1. 积分报表里哪些行的 label 还是原始 id
TOKEN=$(python3 -I -c "import json;print(json.load(open('$HOME/.claude/settings.json'))['env']['ANTHROPIC_AUTH_TOKEN'])")
curl -s -H "x-api-key: $TOKEN" 'http://127.0.0.1:3067/api/stats/credits?range=all'
curl -s -H "x-api-key: $TOKEN" 'http://127.0.0.1:3067/api/stats/credits?range=today'

# 2. 名字数据是齐的
curl -s -H "x-api-key: $TOKEN" 'http://127.0.0.1:3067/api/accounts'

# 3. 账号行是不是密文 (只读副本, 不碰线上库)
docker cp agent2api:/data/agent2api.db /tmp/a2a-read.db
python3 -I -c "import sqlite3;c=sqlite3.connect('file:/tmp/a2a-read.db?mode=ro',uri=True);print(c.execute('select id,substr(data,1,5) from accounts').fetchall())"

# 4. request_daily 里留下了哪些名字快照
python3 -I -c "import sqlite3,json;c=sqlite3.connect('file:/tmp/a2a-read.db?mode=ro',uri=True);print(c.execute('select date,account_stats from request_daily order by date desc limit 1').fetchone())"
```

注: 库文件是 root 属主, 但 `agent2api.db` 本身是 `jimmy-phanteks` 可读 (容器内 `/data` 挂载),
`docker cp` 到 `/tmp` 后按普通文件只读打开即可, 不需要 root, 也不需要 sqlite3 CLI (用 python3 标准库).
