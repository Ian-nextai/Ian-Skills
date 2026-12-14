# 排错：把"连不上"拆成四段，逐段证伪

一场真实的 WB2 故障（2026-11，公网机 B = Debian/Ubuntu 云主机，目标机 A = 无 systemd 容器），
从「端口有监听但登录被拒」一路误判到「算法协商失败」，最终定位是**公钥在传递途中被抄错 3 个字符**。
下面这套顺序是从中提炼的，按顺序做，任何一步得出"不成立"就停在那一段。

## 0. 先确定"卡在哪一段"

把链路切成四段，每段都有**独立的判据**，不要混用：

| 段 | 判据 | 常用命令 |
|---|---|---|
| ① 隧道有没有建起来 | B 上 `127.0.0.1:端口` 有 LISTEN，且 `-R` 进程不退出 | `ss -lntH \| grep 端口` |
| ② KEX / host key 有没有过 | 客户端出现 `debug1: kex: host key algorithm:` 与 `Server host key:` | `ssh -vv ... 2>&1 \| grep -E 'kex: host key\|Server host key'` |
| ③ 认证有没有过 | 出现 `Authentications that can continue: publickey`（说明已进入认证），再出现 `Accepted` / `Server accepts key` | 同上，看 `Offering public key` 之后是否被接受 |
| ④ 命令能不能执行 | 远端返回 stdout 且退出码 0 | `ssh ... 'hostname; id'; echo $?` |

**只看 B 的 `ss` 或只看 A 的 `/var/log/auth.log` 都会误判**——两端的日志各自只能证明一段。

## 1. 最高频真凶：公钥在跨机器传递时被抄错

base64 里极易混淆的三组字符：`0`/`O`、`I`/`l`/`1`、`H`/`h`。
**改一个字符就是另一把钥匙**，指纹随之完全改变，而 sshd 只会平静地回 `Permission denied (publickey)`。

实测那一例：把 B 的公钥手打进 A 的 `authorized_keys`，三处被打错

```
B 实际拥有 : AAAAC3NzaC1lZDI1NTE5AAAAIN47y7aPwdqawT5CXP0JOYSX4u2J9N7MkjIZVdKzH0vZ
A 写进去的 : AAAAC3NzaC1lZDI1NTE5AAAAIN47y7aPwdqawT5CXPOJOYSX4u2J9N7MkjlZVdKzh0vZ
                                     位置 43: 0→O   59: I→l        65: H→h
```

结果 A 上 `ssh-keygen -lf` 算出 `SHA256:e81+2N…`，而 B 的钥匙是 `SHA256:zvOAp…（完整值省略）`。
两边各自"验证通过"（A 说自己有授权行、B 说自己有私钥），链路却永远不通。

**规矩：公钥/指纹一律复制，禁止手打；落地后必须用指纹自证。**

```bash
# 发送侧：从正在被 -i 使用的私钥导出，确保拿的就是跑的那把
ssh-keygen -y -f /root/tunnel/target_login | tee /tmp/t.pub | ssh-keygen -lf -

# 接收侧：写入后必须看到同一个指纹，否则就是抄错了，别继续往下调
ssh-keygen -lf /root/.ssh/authorized_keys
```

指纹对不上时，不要怀疑 sshd 配置，不要怀疑算法，**先怀疑字节**。

## 2. 判断"谁拒了谁"，要看客户端 debug，而不是猜

```bash
ssh -vv -p 10023 -i /root/tunnel/target_login 127.0.0.1 'hostname' 2>&1 | \
  grep -E 'Remote software version|kex: host key|Server host key|Authentications that can continue|Offering public key|Server accepts key|Permission denied'
```

三种典型输出对应的结论完全不同：

| 输出 | 结论 | 下一步 |
|---|---|---|
| `Unable to negotiate ... no matching host key type found` | 卡在 ②，算法集无交集 | 查 `ssh -G` 的 `hostkeyalgorithms`、查 sshd 的 `HostKeyAlgorithms` |
| 有 `Server host key:` + `Authentications that can continue: publickey`，随后 `Permission denied` | 卡在 ③，**KEX 早就成功了** | 查 authorized_keys 里的字节、`from=`、权限 |
| `Server accepts key:` 之后失败 | 卡在 ③ 之后（`command=`、`permitopen`、shell 启动失败） | 查授权行里的强制选项 |

## 3. 别用"自己造的样本"解释别人的故障

本次最贵的一次误判：为了演示"算法协商失败长什么样"，在 A 上跑了
`ssh -o HostKeyAlgorithms=sk-ssh-ed25519@openssh.com root@127.0.0.1`，
于是 A 的 sshd 日志里留下 `Their offer: sk-ssh-ed25519@openssh.com [preauth]`。
十分钟后有人拿这条日志断言"B 的客户端只会 sk-*"，方向被带偏两轮。

**规矩：**

- 日志里的每条记录都要能对上**时间戳 + 源端口**，对不上就不是这次连接产生的；
- 自己制造的复现样本，要么用完立刻删日志/换端口，要么明确标注"这是我造的"；
- 客户端 `-vv` 的 `Already have host key` / `Server host key:` 是硬证据，优先于对面转述。

另外，`LogLevel INFO` 下 sshd **不会**为"公钥不匹配"写 `Failed publickey`，只写
`Connection closed by authenticating user root ... [preauth]`。**"日志里没有 Failed" 不能证明任何事。**

## 4. 改授权行前先挂自动回滚

`authorized_keys` 写错 = 立刻把自己锁在门外，而这时你已经没有别的通道进去了。
凡是**唯一入口**的机器，改授权行都用这个模式（实测有效）：

```bash
f=/root/.ssh/authorized_keys
cp -a "$f" "$f.pre-from"
rm -f /root/.ssh/.keep_from
# 150 秒内若没落下 KEEP 标记，自动回滚
setsid nohup sh -c 'sleep 150; [ -f /root/.ssh/.keep_from ] \
  || cp -a /root/.ssh/authorized_keys.pre-from /root/.ssh/authorized_keys' \
  >/dev/null 2>&1 </dev/null &
# ... 改文件 ...
```

然后**用一条全新连接**验证（不是复用当前会话）：

```bash
ssh ... 127.0.0.1 'hostname' && ssh ... 127.0.0.1 'touch /root/.ssh/.keep_from'
```

验证通过才落标记；没通过就等 150 秒自动恢复，再查原因。

## 5. 方向性陷阱：A 的 `AllowTcpForwarding no` 不影响 `-R`

`AllowTcpForwarding` 管的是**本地转发**（`-L`，从 sshd 往外连）。
`-R` 是客户端请求 sshd 开监听，受 `GatewayPorts` 与 `PermitListen` 约束，与 `AllowTcpForwarding` 无关。
所以 A 侧写出 `AllowTcpForwarding no`（收紧）完全不会阻断隧道，别顺手把它当成故障原因。

## 6. 容器/沙箱特有的两个坑

1. **`supervisord.conf` 的 include 目录与 socket 路径可能带 `%(ENV_XXX)s` 展开式**，而且 `ENV_XXX`
   常常只存在于 PID1 的环境里，普通 shell 里是空的。别硬编码路径：

   ```bash
   SCONF=$(ps -eo args | sed -n 's#.*supervisord -c \([^ ]*\).*#\1#p' | head -1)
   INCDIR=$(sed -n 's/^files *= *//p' "$SCONF" | tr ' ' '\n' | grep -v '^$' | sed 's#/[^/]*$##' | tail -1)
   [ -d "${INCDIR:-}" ] || INCDIR=/usr/local/share/supervisor
   SOCK=$(grep -m1 '^serverurl=unix://' "$SCONF" | sed 's#^serverurl=unix://##; s# *;.*##')
   case "$SOCK" in *'%('*) SOCK=$(find / -maxdepth 5 -name '*supervisor*.sock' 2>/dev/null | grep -v '/\.oldroot/' | head -1) ;; esac
   ```

   本环境实测解析结果：`INCDIR=/usr/local/share/supervisor`、`SOCK=/.PlnPyKFp4CRfFtgC1_run/cs-supervisor.sock`。

2. **重建会连脚本一起抹掉**。放在 A 上的"一键重建脚本"在容器重建后并不存在，
   所以重建脚本必须存在 **B** 上，需要时再贴进新容器。模板见 `scripts/a-side-rebuild.sh`。
   重建后 A 的出站密钥也换了，B 侧要重新追加一行授权（`permitlisten` 不变）。

## 7. 一次成型的最小验证链

```bash
# ① 监听（必须只绑回环，pid 属 sshd，不是 docker-proxy）
ss -lntH | grep ":10023 "
ss -lntpe | grep 10023

# ② 对端 host key 能取到（说明隧道真通到 A 的 sshd）
ssh-keyscan -p 10023 -t ed25519 127.0.0.1 2>/dev/null | ssh-keygen -lf -

# ③ 认证 + 执行 + 退出码，一条拿到
ssh -p 10023 -i /root/tunnel/target_login -o BatchMode=yes \
    -o UserKnownHostsFile=/root/tunnel/known_hosts_tunnel 127.0.0.1 \
    'hostname; uname -a; id'; echo "exit=$?"
```

`hostname` 必须是**对端**的名字（本项目：A=`35ae38d8c280`，B=`VM-OjQObp5kQQ9l`），
这是"真的穿过去了"而不是"连到了自己"的唯一判据。

## 8. 维护期的三类自伤事故（2026-12 实测，全部在正常运维中发生）

前面 1–7 都在讲"初次搭建为什么不通"。但真正让服务长时间中断的，往往是**已经通了之后的操作失误**。
以下三条按发生概率排序。

### 8.1 `pkill -f` 杀掉了自己 → 隧道与入口同时消失

**事故现场**：在 B 上通过隧道登录 A（`ssh -p 10022 127.0.0.1`），准备把前台隧道换成后台守护，
执行：

```bash
pkill -f "ssh -N -T.*<B_IP>"     # ❌
```

结果两条隧道全断，且**当前这条 `ssh -p 10022` 会话也断了**——它的命令行里虽然写的是 `127.0.0.1`，
但目标端口 `10022` 的转发链路上确有 `<B_IP>`，更关键的是**在 A 上执行时，被杀的正是那条 `ssh ... root@<B_IP>`**，
而操作者又把清理命令和验证命令串在同一条 shell 里，于是一起消失。

**为什么特别危险**：此刻 B 侧 10022/10023 全部消失，**没有任何备用入口**（A 在 NAT 后，
香港机上的同款隧道也被同类操作波及）。恢复必须靠人工回容器终端。

**正确做法**：

```bash
pgrep -af tunnel-aliyun               # 先看 PID 和完整命令行
kill 65364                            # 只杀明确的那个 PID
# 或按脚本精确匹配（脚本名要能唯一识别）
pkill -f '^/bin/bash /root/tunnel-aliyun\.sh$'
```

**规矩**：清理进程前先 `pgrep -af` 看一遍完整命令行；**永远不要**在 `-f` 里用 IP 或端口做匹配键。
`[s]sh` 括号技巧只防"匹配到自己这条 grep"，防不了"自己这条 ssh 命令行本来就有该 IP"。

### 8.2 `flock -n ... || exit 0` 静默假成功

同一份守护脚本被复制给第二台 A 时，如果**锁文件路径没改**，第二台的实例会：

```bash
exec 9>"$LOCK"
flock -n 9 || exit 0        # 拿不到锁，直接 exit 0
```

退出码 **0**，屏幕上**没有任何输出**，`nohup ... &` 的 job control 显示"已启动"。
现象是：`pgrep` 查不到进程、B 上该端口没有监听，但操作者坚信"我已经起过了"。

**判据**：脚本启动后必须有一条带 `pid` 的日志，例如

```bash
echo "[$(date '+%F %T')] supervisor started pid=$$" >>"$LOG"
```

日志里没有这一行 = 从未真正启动。多台部署时锁文件按实例命名：`/var/run/ssh-tunnel-<A别名>.lock`。

### 8.3 前台起隧道 → 关窗即断

`ssh -N -R` 是前台进程，终端一关收到 `SIGHUP` 就退出，B 上监听随之消失。
用户以为"配好了"，第二天发现连不上。

**正确做法**（缺一不可）：

```bash
setsid nohup /root/tunnel.sh >/dev/null 2>&1 </dev/null &
disown
```

`setsid` 脱离控制终端（杜绝 SIGHUP）、`nohup` 忽略 HUP、`</dev/null` 断开 stdin、
`&` 后台、`disown` 从 job table 移除。只用其中一部分仍然会被终端带走。

## 9. 粘贴型故障：zsh bracketed paste

把多行脚本粘贴进 zsh 时，终端会插入 `^[[200~` / `200~` 标记，命令被拆成多段：

```
➜ ~ ^[[200~setsid nohup /root/tunnel.sh & 
200~setsid ...200~setsid[1] 850724
zsh: bad pattern: ^[[200~setsid
```

看起来"执行了"，其实前几段是垃圾、真正的命令没跑。
**给用户的命令一律要求逐条手敲**，或在文档里提示先 `unset zle_bracketed_paste`。
这也是"多行 `cat > file <<'EOF'` 块粘贴失败"的常见原因。

## 10. 安全边界的负向验证（用户常提需求："只让 B 控制 A，别让 A 碰 B"）

配置看起来对不算数，必须跑负向测试：

```bash
# 在 B 上，用本该只用于 -R 的那把私钥尝试开 shell
ssh -i ~/.ssh/target_login -o BatchMode=yes 127.0.0.1 'echo SHOULD-NOT-PRINT'
# 期望：Permission denied (publickey,password)
# 若输出了 SHOULD-NOT-PRINT，说明授权行缺 command="/bin/false"

grep -c 'command="/bin/false"' ~/.ssh/authorized_keys    # 应等于隧道密钥条数
grep -E 'permitlisten="127\.0\.0\.1:[0-9]+"' ~/.ssh/authorized_keys
```

三条限制齐备才算实现隔离：`command="/bin/false"`、`permitlisten="127.0.0.1:<单端口>"`、
`permitopen="127.0.0.1:1"`（把 `-L` 占位封死），再加 `no-pty`/`no-agent-forwarding`/`no-X11-forwarding`/`no-user-rc`。

## 11. 容器里做"重建测试"的正确姿势

想验证重建脚本能不能用，就得模拟容器重建。直接删文件会**连自己一起搞没**，
下面这套顺序实测安全（2026-12）。

### 先分清"重建什么"

| 想模拟的 | 要清掉 | 不要清 |
|---|---|---|
| 隧道断了 | 守护进程 | 密钥、脚本 |
| 容器重启（`/root` 保住） | 进程 + pid 文件 + 心跳 | 密钥、脚本、bootstrap |
| 容器重建（`/root` 清空） | 以上全部 + 脚本 + known_hosts | 密钥（若不换密钥） |

**`tunnel_key` 通常不用删**：只有真正重建到换盘的场景才会变，
平时测试删了反而要重新去 B 加授权，事倍功半。

### 安全地清空

```bash
# 用 unlink 而不是 rm -rf（很多环境的审计策略会拦 rm -rf）
unlink /root/.keepalive-heartbeat 2>/dev/null
unlink /var/run/keepalive.lock   2>/dev/null
unlink /var/run/tunnel-$LABEL.pid 2>/dev/null

# 脚本先改名而不是删，测完能恢复
mv /root/keepalive.sh    /root/keepalive.hidden
mv /root/tunnel-remote.sh /root/tunnel-remote.hidden
```

### 关键：不要在会话里 kill 承载这条会话的隧道

调用链是这样：

```
你的 ssh 客户端 ──> B 的 127.0.0.1:10022 ──> A 的 sshd
                        ^ 这个监听口由 A 上的 `ssh -R` 进程提供
```

**杀掉那个 `ssh -R` = 掐断你自己**。实测会立刻 `Connection closed by remote host`。

安全做法有两条：

1. **重建脚本自带 detach**（`scripts/a-rebuild-selfcontained.sh` 已实现），
   它会 fork 后台副本，PPID=1，清理隧道不影响控制通道。
2. 手工测试时，用 `-f` 让脚本从 detach 副本里清理，而不是在交互 shell 里直接 kill。

### 测完怎么确认真的恢复了

不要只看"进程在"：

```bash
# ① 进程与父子关系
ps -eo pid,ppid,args | grep -E '[b]ash /root/(tunnel-remote|keepalive)'
# 期望：两个都是 PPID=1；ssh -R 的 PPID 指向守护（不是 1）

# ② 心跳在推进（间隔 30 秒看两次）
cat /root/.keepalive-heartbeat

# ③ B 侧端口 + 真实登录
ss -lnt | grep :10022
ssh -p 10022 -i target_login_1 127.0.0.1 'hostname'   # 必须是容器名
```

三项全过才算恢复。只过 ① 可能陷入"启动了但连不上"（例如孤儿进程占着端口）。

## 12. 多任务并发时会话被占用

用 Netcatty 这类多会话工具时，同一个标签页可能被另一个任务占着
（例如同时有 `docker build` 在跑），表现为：

```
Error: Session already has another command in progress.
```

**不要**去中断别人的任务。开一个新标签页即可：

```
host_open(hostId, newTab=true)
```

这也是为什么本 skill 的脚本都强调"幂等"——多个人/多个会话同时跑同一个
脚本时，`flock` + pidfile 能保证不会互相破坏。

## 13. 容器里同时跑编译任务时的注意点

反向隧道容器常被顺手当作编译机。两者会抢资源，注意：

- **内存**：`nproc`/`free` 显示的是**宿主机**数字，真实配额看 cgroup
  （`/sys/fs/cgroup/memory.max`、`cpu.max`）。实测 32 核 126G 的显示对应
  实际 4 核 8G。
- **并行度**：`make -j$(nproc)` 会开出 32 个进程而配额只有 4，直接打爆。
  写死 `-j4`，或从 `cpu.max` 算出并发数。
- **页缓存别误判**：`memory.current` 含可回收页缓存，用 `anon`
  （`grep '^anon ' /sys/fs/cgroup/memory.stat`）判断真实占用。
- **别让编译把 sshd 拖死**：编译前检查余量，必要时 `ulimit -v` 限制子进程。

```bash
# 编译前预检
max=$(awk '{print $1}' /sys/fs/cgroup/memory.max)
cur=$(awk '{print $1}' /sys/fs/cgroup/memory.current)
anon=$(awk '/^anon /{print $2}' /sys/fs/cgroup/memory.stat)
echo "配额 $((max/1073741824))G, 当前 $((cur/1073741824))G, 真实占用 $((anon/1073741824))G"
[ $(( (cur) / 1048576 )) -gt 7000 ] && echo "内存吃紧，建议串行编译或用 -j2"
```

## 14. 跨机器复制脚本必须校验 md5

`scp` 偶尔会"静默失败"——返回 0 但文件是旧的或不完整（实测遇到过
`Connection closed` 与退出码 0 并存的情况）。

```bash
md5sum a-rebuild.sh                      # 源
ssh ... 'md5sum /root/a-rebuild.sh'      # 目标
# 两边不一致就重传，不要假设成功
```

配套习惯：`bash -n script.sh` 先验证语法，再执行。**语法错误 + 静默传输失败**
组合起来很难排查。

## 15. bootstrap 静默跳过（文件名不一致）

**症状**：容器重启后跑 `.rebuild-bootstrap.sh`，输出空白或只有一行，
隧道没起来但**没有任何报错**。

**根因**：生成的 bootstrap 里写死了 `/root/tunnel-remote-$LABEL.sh`，
而实际脚本名是 `/root/tunnel-remote.sh`（**没有** `-$LABEL` 后缀）。

```bash
[ -f "$script" ] || continue    # <- 文件不存在就静默 continue，一声不吭
```

**教训**：这类"路径写错但被 `[ -f ] || continue` 吞掉"的 bug 极难发现，
因为**没有任何输出**。

**修法**（`scripts/a-rebuild-selfcontained.sh` 已改）：

```bash
if [ ! -f "$script" ]; then
    echo "!! $name 脚本不存在: $script" >&2    # 必须报出来
    continue
fi
```

并在生成时直接用变量 `$TUNNEL` / `$KEEPALIVE`，不再手拼路径字符串。

**自检**：生成 bootstrap 后，立刻 grep 一遍确认路径：

```bash
grep -o 'tunnel-remote[^:]*' /root/.rebuild-bootstrap.sh
# 期望：tunnel-remote.sh  而不是 tunnel-remote-wb1.sh
```

## 16. flock 的 fd 被子进程继承 → 锁释放延迟

**症状**：杀掉 keepalive 守护后立刻重启，新实例报
`another instance holds /var/run/keepalive.lock`，但 `ps` 里**看不到任何**
keepalive 进程，`fuser` 也查不到持有者。

**根因**：`exec 9>"$LOCK"` 打开的 fd 会被**子进程继承**。
keepalive 每轮会起 `curl --max-time 8`，父进程被杀时那个 curl 还活着（最多 8 秒），
它仍持有 fd 9 → 锁没释放 → 新实例 `flock -n` 立刻失败。

```
父 keepalive (持有 fd9)
  └─ curl (继承 fd9，还在跑 8 秒)
        ↑ 父死后，锁要等它退出才释放
```

**这是 `flock -n` 的通用陷阱**，不只是本场景：任何"守护 + 子进程"结构都会中招。

**修法一：带重试等锁**（`scripts/keepalive.sh` 已改）

```bash
exec 9>"$LOCK"
acquired=0
for i in $(seq 1 15); do
    if flock -n 9; then acquired=1; break; fi
    sleep 1
done
[ "$acquired" != "1" ] && { log "lock held after 15s, exit"; exit 0; }
[ "$i" -gt 1 ] && log "lock acquired after ${i}s wait"
```

15 秒足够覆盖 `curl --max-time 8` 的最坏情况。

**修法二：启动子进程时关闭 fd 9**

```bash
curl ... 9>&-    # 让子进程不继承锁
```

两者都做最稳。修法一的优点是**不需要改每一处调用**。

**诊断技巧**：`fuser` 查不到持有者时，用 `lsof` 或直接看子进程：

```bash
ls -l /proc/*/fd/9 2>/dev/null | grep keepalive
# 会看到真正持有 fd9 的是那个 curl
```

**验证修复**：

```bash
kill <守护pid>
sleep 2
setsid nohup /root/keepalive.sh >/dev/null 2>&1 </dev/null &
sleep 5
ps -eo pid,args | grep '[b]ash /root/keepalive'
grep 'lock acquired after' /root/keepalive.log   # 若有等待会记一笔
```
