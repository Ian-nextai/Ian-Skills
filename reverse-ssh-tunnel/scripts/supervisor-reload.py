#!/usr/bin/env python3
"""通过 unix socket 用 XML-RPC 让 supervisord 热加载配置（无需重启 supervisord）。

用法: python3 supervisor-reload.py <socket路径> [program名称]

为什么不用 supervisorctl: 精简镜像里常常只有 supervisord 二进制，没有 supervisorctl；
而重启 supervisord 通常会带走整个容器（它常是 PID1 的后代）。
"""
import socket, sys, xmlrpc.client

def rpc(sock, method, *params):
    body = xmlrpc.client.dumps(params, method)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock)
    s.sendall((
        "POST /RPC2 HTTP/1.0\r\nHost: localhost\r\nContent-Type: text/xml\r\n"
        "Content-Length: %d\r\n\r\n%s" % (len(body), body)
    ).encode())
    buf = b""
    while True:
        d = s.recv(65536)
        if not d:
            break
        buf += d
    s.close()
    head, _, data = buf.partition(b"\r\n\r\n")
    return xmlrpc.client.loads(data)[0][0]

if __name__ == "__main__":
    sock = sys.argv[1]
    prog = sys.argv[2] if len(sys.argv) > 2 else "reverse-tunnel"
    print("reloadConfig:", rpc(sock, "supervisor.reloadConfig"))
    print("addProcessGroup:", rpc(sock, "supervisor.addProcessGroup", prog))
    i = rpc(sock, "supervisor.getProcessInfo", prog)
    print("state=%s pid=%s spawnerr=%r" % (i.get("statename"), i.get("pid"), i.get("spawnerr")))
