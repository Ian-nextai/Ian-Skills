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
