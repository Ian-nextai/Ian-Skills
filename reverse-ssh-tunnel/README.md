# reverse-ssh-tunnel

公网 Linux 反向隧道连接局域网 SSH 的可复用 playbook。

- `SKILL.md` — 入口：原理、八个必踩的坑、分阶段流程、持久化选型、自检、交付物要求
- `references/topology.md` — 先判定谁是公网机、谁是目标（最容易搞反）
- `references/setup.md` — 分步命令 + 排错对照表
- `references/recovery-playbook.md` — 给用户的恢复手册模板（断线 / 登录拒 / 容器重建三条路径）
- `references/keepalive.md` — 保活：防平台回收、心跳验证、自启幂等、B 侧巡检
- `references/hardening.md` — 公网机加固（关密码登录、nftables 封禁爆破、隧道密钥最小权限）
- `references/troubleshooting.md` — 分段排错（四段判据与决策树）+ 维护期自伤事故（`pkill` 自杀、`flock` 假成功、粘贴污染）
- `scripts/tunnel.sh` — A 侧无 systemd 时的 flock 守护循环
- `scripts/a-side-tunnel-multi.sh` — A 侧多目标机版守护（变量集中在顶部，锁/日志按 B 地址+端口分离）
- `scripts/b-side-onboard.sh` — B 侧给新目标机开户（生成登录密钥、检查前置、打印 A 侧待办）
- `scripts/keepalive.sh` — A 侧心跳保活（CPU/网络/IO 三维活动，防沙箱被回收）
- `scripts/check-tunnels.sh` — B 侧巡检（区分隧道断 / 认证失败 / 容器重建）
- `scripts/tunnel-watchdog.sh` — B 侧定时巡检（cron 用，三档状态 + 防抖告警 + 状态记录）
- `scripts/reverse-tunnel-supervisor.conf` — supervisord program 配置（隧道 + 保活，容器重启自启）
- `scripts/migrate-to-supervisor.sh` — 把手动守护迁移到 supervisord 托管（detach 安全）
- `scripts/a-rebuild-selfcontained.sh` — A 侧一键重建（sshd + 隧道 + 保活 + 自愈引导，自动 detach 避免自断）
- `scripts/reverse-tunnel.conf` — A 侧有 supervisord 时的 program 配置
- `scripts/supervisor-reload.py` — 无 supervisorctl 时用 XML-RPC 热加载
- `scripts/target-tunnel.service` — A 侧有 systemd 时的 unit
- `scripts/a-side-rebuild.sh` — A 侧容器重建后的一键恢复（装在 sshd、密钥、supervisord、隧道；**要存在 B 上**）
- `examples/case-cloudstudio-container.md` — 实战案例（含第二轮：从"能跑"到"能自己活过来"）

适用与不适用：适合"目标机只能出站、公网机可被出站访问"的场景。
目标机完全无出站能力时，反向隧道不成立，需换中间跳板。

## 五条最省时间的原则

1. **公钥一律复制、落地必须比指纹**（`ssh-keygen -lf`）。手打 base64 是本 playbook 里最高频的失败原因，而且不会有任何显式报错。
2. **判定卡点看客户端 `-vv`，不看转述**：`kex: host key algorithm:` → `Server host key:` → `Authentications that can continue:`。后两行出现即 KEX 已成功。
3. **动 `authorized_keys` 之前先挂自动回滚**（150 秒未确认就还原）。唯一入口写错等于把自己锁在门外。
4. **清理进程前先 `pgrep -af`，永远不要在 `-f` 里用 IP/端口匹配**。一次 `pkill -f` 就可能把隧道和唯一的登录入口同时抹掉。
5. **前台 `ssh -N -R` 不算部署完成**：必须 `setsid nohup ... & disown`，并且**启动日志里要能看到 pid**——没有这行日志就是从未启动。
6. **「脚本存在」不等于「脚本在跑」**：容器会被平台回收，必须有独立的保活心跳；验证时要看心跳**时间戳在变**，不是只看进程。
7. **重建脚本必须自动 detach**：通过 SSH 会话执行、又要重启隧道的脚本，会掐断自己的控制通道；先 `setsid` 转后台副本再干活。
8. **判断进程别用 `pgrep -f`**：它会匹配到执行它的那条命令行，永远返回真。用 pidfile + `kill -0`，或用 `ps`+`awk` 并排除自身。
9. **`flock` 的锁会被子进程继承**：父进程死后，仍在跑的 `curl`/`ssh` 会继续持有 fd，导致新实例起不来。带重试等锁（15 秒）或给子进程 `9>&-`。
10. **心跳证明不了隧道通**：心跳只能证明容器活着。必须在 B 上装定时巡检，真实登录一次才算数——实测有过隧道断了 10 小时无人知的情况。
11. **手动 `setsid` 的守护不算自启**：容器重启后进程全没但 `/root` 保留，需要有人再跑 bootstrap。交给 supervisord 托管（PPID 变成 supervisord 的 pid）才是真自启——实测 WB1 因此断过 8 小时。
12. **配置要放进持久的 include 目录**：supervisord 的 include 行可能有两个目录，平台那个（%ENV 展开）重建时会被清空。看目录里有没有 mtime 早于容器启动的文件来判持久性——实测 WB1 因放错目录断了 39 小时。
