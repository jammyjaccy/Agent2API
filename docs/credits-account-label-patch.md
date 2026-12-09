# 积分账号名补丁 -- 落盘位置, 重建方法, 升级影响

日期: 2026-12-09
上游基线: tag `v3.6.6` (commit `10d1a1d2d330d1df16a01b2992ccb4dd830640f2`), 与线上镜像
`ghcr.io/aimod-cc/agent2api:3.6.6` (image id `3950b38c48b5`) 同一份源码.
诊断与方案原文见同目录 `credits-account-label-root-cause.md`.

---

## 1. 补丁改了什么

只改两处取名逻辑, 不动数据层, 不动 key, 不动模型映射与路由.

| 文件 | 行 | 改动 |
|---|---|---|
| `desktop-tauri/src-tauri/server/src/server/request_stats.rs` | 154-199 (`account_names`) | 回退分支由 `serde_json::from_str::<Value>(&data)` 改为 `core::account_store::sql::decode_data(&data)` 解密, 名字由 `store_view::display_name_of` 统一派生 |
| `desktop-tauri/src-tauri/server/src/server/core/account_store/store_view.rs` | 918 | `fn display_name_of` -> `pub(crate) fn display_name_of` (仅可见性) |

补丁文件: `docs/patches/credits-account-label-v3.6.6.patch` (相对 `v3.6.6` 的 `git diff`, 53 行).

原因: `accounts.data` 自 v14 (2026-10-14, `9feb66f9`) 起是 `enc1:` AES-GCM 密文, 而该回退分支
2026-11-27 (`7deab830`) 才加, 按明文 JSON 写的, 对密文恒失败 -> 没有请求快照的账号 label 回落成原始 id.

---

## 2. 构建偏离说明 (本机无 buildx)

原 `Dockerfile` 的 builder 阶段写的是:

```dockerfile
FROM --platform=$BUILDPLATFORM rust:1-bookworm AS builder
```

本机 docker 是 29.1.3, **没有 buildx 插件** (`docker buildx` -> unknown command),
经典 builder 不认 `--platform=$BUILDPLATFORM`, 直接报:

```
failed to parse platform : "" is an invalid OS component of "": OSAndVersion specifier component must match ...
```

绕法: 用 `Dockerfile.credits-build` (本目录), 它与原 `Dockerfile` **只有第 21 行不同**:

```dockerfile
FROM rust:1-bookworm AS builder
```

并在命令行显式传 `BUILDARCH=amd64 TARGETARCH=amd64`. 依据: 本机 `uname -m` = `x86_64`,
所以 "经典 builder 在本机原生构建 + 显式 amd64" 与 "buildx 的 `$BUILDPLATFORM`" 在这台机器上等价;
脚本里那条 `case "$BUILDARCH/$TARGETARCH"` 校验也能正常通过 (`amd64/amd64`).

**原 `Dockerfile` 未改动** (git status 干净). `Dockerfile.credits-build` 是临时构建入口, 不进镜像
(它在 `.dockerignore` 之外但只是构建时用 `-f` 指定, 不会被 COPY).

同步: `Dockerfile.credits-build` 必须与原 `Dockerfile` 保持一致 (只差第 21 行). 原 Dockerfile 后续升级后,
先 `diff Dockerfile Dockerfile.credits-build` 确认, 再按新版本重新生成这份.

---

## 3. 怎么重建

在**打过补丁的源码树**里执行 (构建上下文需要 `desktop-tauri/` 与 `.dockerignore`, 所以必须在仓库根):

```bash
cd /home/workspace/Agent2API-src          # 或任意已打补丁的 worktree 根目录
# 1) 确认补丁在位
git diff --stat        # 应显示上面两个文件
# 2) 构建 (首次要拉 rust:1-bookworm 并全量编译 server crate, 10-20 分钟)
#    必须用代理配方: 本机 GitHub 只能走 Windows 代理 192.168.1.100:7897,
#    crates 走 rsproxy 直连. 纯官方源/无代理的两次失败见第 2.1 节.
docker build -f Dockerfile.credits-build-proxy \
  --build-arg BUILDARCH=amd64 --build-arg TARGETARCH=amd64 \
  --build-arg HTTP_PROXY=http://192.168.1.100:7897 \
  --build-arg HTTPS_PROXY=http://192.168.1.100:7897 \
  --build-arg NO_PROXY=localhost,127.0.0.1,rsproxy.cn \
  -t agent2api:3.6.6-credits-20261209 .
# 3) 确认产物
docker images | grep 3.6.6-credits-20261209
```

### 2.1 构建配方四个文件的关系

| 文件 | 用途 |
|---|---|
| `Dockerfile` | 官方原版, **未改动** |
| `Dockerfile.credits-build` | 只去掉 `FROM --platform=$BUILDPLATFORM` 的 `--platform` (第 21 行), 补 `--build-arg BUILDARCH/TARGETARCH=amd64`; 用官方 crates 源, 无代理 |
| `Dockerfile.credits-build-mirror` | 再加三条 cargo 网络参数与 rsproxy 稀疏索引 (见下) |
| `Dockerfile.credits-build-proxy` | **实际使用的配方**: 在 mirror 之上加 `ARG NO_PROXY` 与 `git config http.version=HTTP/1.1`; 代理由 `--build-arg` 传入 |

两次失败与对策 (2026-12-09 夜间实测):

1. 纯官方源 + 无代理, 跑 91 分钟停在 `Updating crates.io index`, 10 条
   `spurious network error [92] Stream error in the HTTP/2 framing layer`, 下载完成的 crate 数 0.
2. 换 rsproxy + `CARGO_NET_GIT_FETCH_WITH_CLI=true` 后 crates 阶段通过, 卡在下一环:
   `error: RPC failed; curl 16 Error in the HTTP2 framing layer` /
   `git fetch failed for https://github.com/ProvidersPlugin/Agent2Providers`.
   容器内单独 `git clone` 同样报 `GnuTLS recv error (-110)`.
3. 对策: GitHub 走 Windows 代理 `http://192.168.1.100:7897` (实测宿主与构建容器内均 200,
   容器内 `git clone --branch v3.4.0` 成功), rsproxy 走直连 (实测 0.11s, 加入 NO_PROXY);
   并把 git 的 HTTP/2 关掉 (`http.version=HTTP/1.1`).
   代理**只在 builder 阶段生效** (ARG/ENV 都在 builder 内, runtime 阶段无任何代理变量).

`Dockerfile.credits-build-mirror` 相对 `Dockerfile.credits-build` 多的一段 (插在 `ARG HTTPS_PROXY` 之后):

```dockerfile
ENV CARGO_HTTP_MULTIPLEXING=false \
    CARGO_NET_GIT_FETCH_WITH_CLI=true \
    CARGO_NET_RETRY=10
RUN printf '%s\n' \
      '[source.crates-io]' \
      'replace-with = "rsproxy-sparse"' \
      '[source.rsproxy-sparse]' \
      'registry = "sparse+https://rsproxy.cn/index/"' \
      > /usr/local/cargo/config.toml \
    && cat /usr/local/cargo/config.toml
```

`Dockerfile.credits-build-proxy` 再在 mirror 基础上加:

```dockerfile
ARG NO_PROXY="localhost,127.0.0.1,rsproxy.cn"      # 紧跟 ARG HTTPS_PROXY
RUN git config --global http.version HTTP/1.1 \
    && git config --global http.postBuffer 524288000
```

为什么加: 2026-12-09 首次构建 (纯官方源) 跑了 91 分钟仍停在
`Updating crates.io index`, 日志里 10 条 `spurious network error [92] Stream error in the HTTP/2 framing layer`,
registry 缓存 48M 但下载完成的 crate 数为 0 -- 每条 HTTP/2 流被上游重置后重试再被重置, 速率上永远走不完.
关多路复用 + 换 rsproxy (实测宿主与构建容器内均 200, 延迟 0.1-0.16s) 是对症的.
这些参数**只影响依赖下载方式**, 不改变编译产物: `Cargo.lock` 不变, rsproxy 索引的 crate 校验和与官方一致.

切换 (只有确认构建成功后):

```bash
# 备份已在做, 若还没做:
#   docker tag ghcr.io/aimod-cc/agent2api:3.6.6 agent2api:backup-20261209
#   cp -p docker-compose.yml docker-compose.yml.bak-20261209-credits
cd /home/software/agent2api
sed -i 's|image: ghcr.io/aimod-cc/agent2api:3.6.6|image: agent2api:3.6.6-credits-20261209|' docker-compose.yml
docker compose up -d agent2api
```

验证三样 (缺一不可):

```bash
TOKEN=$(python3 -I -c "import json;print(json.load(open('$HOME/.claude/settings.json'))['env']['ANTHROPIC_AUTH_TOKEN'])")
curl -s -o /dev/null -w 'models=%{http_code}\n' http://127.0.0.1:3065/v1/models
curl -s -H "x-api-key: $TOKEN" http://127.0.0.1:3067/api/accounts | python3 -I -c "import sys,json;d=json.load(sys.stdin)['data']['accounts'];print('accounts',len(d),'withDisplayName',sum(1 for a in d if a.get('displayName')))"
curl -s -H "x-api-key: $TOKEN" 'http://127.0.0.1:3067/api/stats/credits?range=today' | python3 -I -c "import sys,json;d=json.load(sys.stdin)['data']['accounts'];bad=[a['id'] for a in d if a['label']==a['id']];print('rows',len(d),'rawid',len(bad),bad)"
```

回滚 (任何一样不过):

```bash
cp -p /home/software/agent2api/docker-compose.yml.bak-20261209-credits /home/software/agent2api/docker-compose.yml
cd /home/software/agent2api && docker compose up -d --force-recreate agent2api
```

回滚说明同时放在 `/home/software/agent2api/.backup-20261209/rollback.txt` (跟 compose 在一起,
worker workspace 被清也不丢).

---

## 4. 下次升级官方镜像时会不会被覆盖

**会.** 这个补丁只存在于本地源码树与本地镜像 `agent2api:3.6.6-credits-20261209`, 上游
`aimod-cc/Agent2API` 的 `v3.6.6` / `main` / `beta` 三处该段代码**完全一样** (已比对), 上游还没有修.
所以:

- 把 compose 改回 `ghcr.io/aimod-cc/agent2api:<新版本>` 那一刻, 补丁即失效, 积分报表会重新显示原始 id.
- 除非上游新版本自己修好了这一段. 升级前先核对新版本源码里 `account_names` 的回退分支:

```bash
# 在拉下来的新版本源码里
grep -n "SELECT id, data FROM accounts" -A 12 desktop-tauri/src-tauri/server/src/server/request_stats.rs
# 看到 serde_json::from_str -> 上游仍未修, 补丁需要重新打
# 看到 decode_data / display_name_of -> 上游已修, 不要再打
```

- 重新打的方式 (补丁通常能直接应用, 因为这段代码上游一直没动):

```bash
cd <新版本源码>
git apply --check docs/patches/credits-account-label-v3.6.6.patch   # 先试
git apply        docs/patches/credits-account-label-v3.6.6.patch
# 若冲突 (上游改过这一段), 按本文件第 1 节的两处改动手工重做, 改完重新导出补丁:
git diff > docs/patches/credits-account-label-<新版本>.patch
```

- 打完后按第 3 节重建, 并把镜像 tag 换成与新版本一致的名字 (例: `agent2api:3.7.0-credits-name`),
  不要复用旧 tag, 否则分不清是哪个版本编出来的.
- 数据库 schema 无变更, 补丁与官方版本可随时互相切换, 无迁移风险.

---

## 5. 已知边界

- 只影响 `GET /api/stats/credits` 的 `label` 字段 (报表页 "积分消耗" 卡片的账号名). 请求报表
  (`/api/stats/summary` 的 `accounts`) 走 `request_daily` 快照名, 本来就不受影响.
- 已删除的账号在 `accounts` 表里查不到, label 仍回落成 id -- 这是有意保留的行为 (名字快照只在
  `request_daily` 里有, 账号删了就该显示可追溯的 id).
- 解密走 `core::crypto::open` (读 `account.key`, 不碰数据库). 若 `account.key` 缺失/不匹配,
  该行解密失败并按原逻辑跳过, label 回落成 id, 不会报错, 也不会崩.

---

## 6. 上线记录 (2026-12-10 00:33)

- 新镜像: `agent2api:3.6.6-credits-20261209` = `sha256:21b2e79efa1c...` (244MB).
- 旧镜像未覆盖: `ghcr.io/aimod-cc/agent2api:3.6.6` 与 `agent2api:backup-20261209`
  仍是 `3950b38c48b5`, 所以回滚 = 恢复 compose 备份 (真回滚).
- compose: `/home/software/agent2api/docker-compose.yml` 第 3 行 image 改为新 tag;
  备份 `docker-compose.yml.bak-20261209-credits`.
- 容器 `agent2api`: image=21b2e79efa1c, status=running, health=healthy.
- 验收 (脚本 `/home/software/agent2api/.backup-20261209/switch-verify-report.sh` 输出,
  归档在 `docs/patches/switch-verify-report.sh`):
  1. `GET /v1/models` 200
  2. `GET /api/accounts` 200, 19 个账号, displayName 缺失 0
  3. `GET /api/stats/credits` `range=today` 11 行 rawid=0, `range=all` 14 行 rawid=0
     (修复前 today 有 5 行, all 有 4 行是 `workbuddy-account-...` 原始 id)
- 切换方式: 独立脚本 (setsid + nohup) 执行, 因为该网关也是本机模型流量入口, 重启会打断
  发起切换的会话; 脚本自带失败自动回滚与 orca 上报. 日志 `/tmp/a2a-switch.log`.

### 本次新增的两个账号

`/api/accounts` 从 17 个变成 19 个 (Jimmy 当晚在面板新增), 不是补丁造成:
`workbuddy-account-6f2257..` (李丹) 与另一个新增账号; 二者在 credits 报表里都正常显示名字.
