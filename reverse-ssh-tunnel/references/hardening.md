# 公网机加固（B 侧）

反向隧道把内网 SSH 引到了公网机，所以公网机的安全水位就是内网机器的水位。以下命令都在 B 上执行，且都保留备份 + 可回滚。

## 1. 关闭密码登录（前提：你自己的公钥已可用）

先确认现有公钥能登，再改。**确认不了就别改，会把自己锁在外面。**

```bash
grep -nE '^\s*(PasswordAuthentication|PermitRootLogin|PubkeyAuthentication)' /etc/ssh/sshd_config
# 先备份
cp -a /etc/ssh/sshd_config /root/sshd_config.bak.$(date +%Y%m%d-%H%M%S)
# 改两项
sed -i -E \
  -e 's/^[[:space:]]*PermitRootLogin[[:space:]]+.*/PermitRootLogin prohibit-password/' \
  -e 's/^[[:space:]]*PasswordAuthentication[[:space:]]+.*/PasswordAuthentication no/' \
  /etc/ssh/sshd_config
sshd -t && systemctl reload ssh          # reload 不断现有会话
sshd -T | grep -E '^(passwordauthentication|permitrootlogin)'
```

注意 `Include /etc/ssh/sshd_config.d/*.conf`：如果 drop-in 里也设了同名项，**先出现的生效**，要一起核对：

```bash
grep -rnE 'PasswordAuthentication|PermitRootLogin' /etc/ssh/sshd_config.d/ 2>/dev/null
```

云主机上的 cloud-init drop-in 可能在重启后重写配置，改完复查一次。

回滚：

```bash
cp -a /root/sshd_config.bak.<时间戳> /etc/ssh/sshd_config && sshd -t && systemctl reload ssh
```

## 2. 封禁爆破来源（nftables）

多数公网机的 22 端口每天有几百到几千次失败登录。先分清"自己人"和"攻击者"：

```bash
journalctl -u ssh --since "-24h" --no-pager \
 | grep -E 'Failed password|Invalid user|authentication failure' \
 | grep -oE 'from [0-9.]+' | awk '{print $2}' | sort | uniq -c | sort -rn | head -15
# 同时看成功登录，排除自家 IP
journalctl -u ssh --since "-24h" --no-pager | grep Accepted \
 | sed -E 's/.*Accepted ([a-z]+) for ([^ ]+) from ([0-9.]+).*/\1 \2 \3/' | sort | uniq -c
```

**同一 IP 既有大量失败又有成功登录，几乎一定是自己人**（NAT 后的同事、你自己的跳板），不要封。

规则集（`/etc/nftables.conf`）。要点：`policy accept` + 只加一条 drop，只做减法，不会误伤隧道与自己的登录：

```nft
#!/usr/sbin/nft -f
flush ruleset

table inet filter {
	set banned_v4 {
		type ipv4_addr
		flags interval
		elements = { 203.0.113.7, 198.51.100.23 }
	}
	chain input {
		type filter hook input priority filter; policy accept;
		ct state invalid drop
		ip saddr @banned_v4 drop
		iif lo accept
		ct state established,related accept
	}
	chain forward { type filter hook forward priority filter; policy accept; }
	chain output  { type filter hook output  priority filter; policy accept; }
}
```

```bash
nft -c -f /etc/nftables.conf     # 必须先校验，写错会导致防火墙加载失败
systemctl enable --now nftables  # Debian/Ubuntu 默认是 disabled，规则重启即丢
nft list set inet filter banned_v4
```

坑：**同一个 set 不要声明两次**，第二次声明会报 `Error: set definition does not specify key`；要加元素就在第一次声明里用 `elements = { ... }`，或用 `nft add element inet filter banned_v4 { <ip> }`。

验证封禁是否真的生效（比只看规则更可靠）：挑一个正在高频打的 IP，比较封禁前后的日志条数：

```bash
journalctl -u ssh --since "-1 min" --no-pager | grep -c '<被封IP>'   # 期望 0
```

## 3. 隧道密钥的最小权限

见 `setup.md` 第 3 节。核心是 `command="/bin/false"` + `permitlisten` 白名单，让它**只能转发、不能开 shell**。用负向测试确认：

```bash
# 应该失败（exit=1，且无 stdout）
ssh -i tunnel_key -o BatchMode=yes root@<B_IP> 'echo SHOULD-NOT-PRINT'
# 应该报 remote port forwarding failed
ssh -N -o ExitOnForwardFailure=yes -i tunnel_key -R 127.0.0.1:10099:127.0.0.1:22 root@<B_IP>
# -L/-D 要看真实数据通路，本地监听能起来是假象
```
