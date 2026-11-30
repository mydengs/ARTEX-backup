#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
server-guardian — 服务器入侵防护 + Telegram 即时通报守护脚本
=============================================================
功能:
  1. 实时监控 SSH 登录失败(暴力破解) -> 自动用 ufw 封禁攻击 IP -> TG 通报
  2. 检测到成功登录(尤其是 root / 新 IP)-> TG 即时通报
  3. 监控 sudo / su 提权行为 -> TG 通报
  4. 周期健康巡检: 负载 / 内存 / 磁盘 / 端口变化 / 敏感文件变动 -> 异常即通报
  5. 封禁与状态持久化, 重启后不丢失

用法:
  sudo systemctl start server-guardian
  或手动:  sudo python3 /usr/local/bin/server-guardian.py

配置:
  通过环境变量覆盖(见下方 CONFIG)。默认读取 Hermes 的 Telegram 凭据。

关键实现约束(踩过的坑):
  - 持久化状态里存用户列表用 list, 绝不能用 set —— set 无法 JSON 序列化,
    save_state 会静默失败, 导致"失败 N 次自动封禁"永远不触发。
  - 后台 tail 线程绝不要持有启动时的旧 state 对象反复整体写回 —— 它会覆盖
    主循环写入的字段(如端口列表), 造成每轮健康巡检都误报"端口变化"。
    tail 线程只维护 offset/inode 局部变量, 写回前 load_state() 取最新再合并。
"""

import os
import re
import json
import time
import subprocess
import socket
import sys
import threading

# ----------------------------------------------------------------------------
# 配置(可用环境变量覆盖)
# ----------------------------------------------------------------------------
CONFIG_DIR = "/var/lib/server-guardian"
STATE_FILE = os.path.join(CONFIG_DIR, "state.json")
AUTH_LOG = "/var/log/auth.log"
TG_API = "https://api.telegram.org/bot{token}/sendMessage"


def _read_hermes_env():
    env_file = "/root/.hermes/.env"
    vals = {}
    try:
        with open(env_file, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if line.startswith("TELEGRAM_BOT_TOKEN="):
                    vals["token"] = line.split("=", 1)[1].strip()
                elif line.startswith("TELEGRAM_ALLOWED_USERS="):
                    vals["allowed"] = line.split("=", 1)[1].strip()
    except Exception:
        pass
    return vals


_hermes = _read_hermes_env()

TG_TOKEN = os.environ.get("GUARDIAN_TG_TOKEN") or _hermes.get("token", "")
# 通知目标 chat_id(逗号分隔)。默认用当前会话的 chat_id; 可加更多。
_default_chat = "8421955847"
TG_CHAT_IDS = [
    c.strip() for c in
    (os.environ.get("GUARDIAN_CHAT_IDS") or _default_chat).split(",")
    if c.strip()
]

# 暴力破解阈值: 同一 IP 在观察窗口内失败次数达到该值即封禁
FAIL_THRESHOLD = int(os.environ.get("GUARDIAN_FAIL_THRESHOLD", "5"))
FAIL_WINDOW = int(os.environ.get("GUARDIAN_FAIL_WINDOW", "600"))   # 秒
BAN_FOREVER = os.environ.get("GUARDIAN_BAN_FOREVER", "1") == "1"   # 封禁是否永久
UNBAN_HOURS = int(os.environ.get("GUARDIAN_UNBAN_HOURS", "0"))     # BAN_FOREVER=0 时解封小时数

# 通知去重(避免刷屏): 同类事件最小间隔(秒)
DEDUP = {
    "bruteforce": 60,
    "ban": 300,
    "login": 300,
    "sudo": 120,
    "health": 900,
}

HEALTH_INTERVAL = int(os.environ.get("GUARDIAN_HEALTH_INTERVAL", "300"))

# 忽略的 IP(自身/内网), 不封禁不告警
IGNORE_IPS = {"127.0.0.1", "::1", "localhost"}


# ----------------------------------------------------------------------------
# 状态持久化
# ----------------------------------------------------------------------------
def load_state():
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {"fails": {}, "banned": {}, "last_notify": {}, "ports": [], "offset": 0, "inode": None}


def save_state(state):
    try:
        os.makedirs(CONFIG_DIR, exist_ok=True)
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f)
        os.replace(tmp, STATE_FILE)
    except Exception as e:
        log(f"save_state 失败: {e}")


# ----------------------------------------------------------------------------
# 基础工具
# ----------------------------------------------------------------------------
def log(msg):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}", flush=True)


def hostname():
    return socket.gethostname()


def run(cmd, timeout=10):
    try:
        return subprocess.run(cmd, shell=True, capture_output=True,
                              text=True, timeout=timeout).stdout.strip()
    except Exception as e:
        return f"(error: {e})"


def tg_send(text):
    """发送 Telegram 通知, 失败重试 3 次。"""
    if not TG_TOKEN or not TG_CHAT_IDS:
        log("TG 凭据未配置, 跳过通知")
        return False
    ok = False
    for cid in TG_CHAT_IDS:
        for attempt in range(3):
            try:
                r = subprocess.run(
                    ["curl", "-s", "--max-time", "15",
                     "-X", "POST", TG_API.format(token=TG_TOKEN),
                     "-d", f"chat_id={cid}",
                     "--data-urlencode", f"text={text}"],
                    capture_output=True, text=True, timeout=20)
                resp = json.loads(r.stdout or "{}")
                if resp.get("ok"):
                    ok = True
                    break
                time.sleep(1.5 * (attempt + 1))
            except Exception as e:
                log(f"TG 发送异常: {e}")
                time.sleep(2)
    return ok


def notify(event_type, text):
    """带去重的通知。"""
    state = load_state()
    last = state.setdefault("last_notify", {})
    now = time.time()
    window = DEDUP.get(event_type, 300)
    if event_type in last and (now - last[event_type]) < window:
        return  # 去重跳过
    last[event_type] = now
    save_state(state)
    prefix = "🛡️ server-guardian"
    full = f"{prefix} [{hostname()}]\n{text}"
    if tg_send(full):
        log(f"已通报: {text.splitlines()[0] if text else ''}")
    else:
        log("TG 通报失败")


# ----------------------------------------------------------------------------
# 封禁管理
# ----------------------------------------------------------------------------
def ban_ip(ip, reason):
    state = load_state()
    if ip in state.get("banned", {}):
        return
    if ip in IGNORE_IPS:
        return
    r = run(f"ufw insert 1 deny from {ip} to any comment 'server-guardian-auto' 2>&1")
    log(f"封禁 {ip} ({reason}) -> {r}")
    state.setdefault("banned", {})[ip] = {
        "time": time.time(),
        "reason": reason,
        "unban_hours": UNBAN_HOURS if not BAN_FOREVER else 0,
    }
    # 封禁后清零该 IP 计数
    state.setdefault("fails", {}).pop(ip, None)
    save_state(state)
    notify("ban", f"🚫 已封禁攻击 IP\nIP: `{ip}`\n原因: {reason}\n累计拦截暴力破解攻击")


def maybe_unban():
    """按需解封(仅当 BAN_FOREVER=0)。"""
    if BAN_FOREVER or UNBAN_HOURS <= 0:
        return
    state = load_state()
    now = time.time()
    to_remove = []
    for ip, info in state.get("banned", {}).items():
        if (now - info["time"]) >= info["unban_hours"] * 3600:
            run(f"ufw delete deny from {ip} to any 2>&1")
            to_remove.append(ip)
            log(f"解封 {ip}")
    for ip in to_remove:
        state["banned"].pop(ip, None)
        save_state(state)


# ----------------------------------------------------------------------------
# 日志解析
# ----------------------------------------------------------------------------
IP_RE = re.compile(r"from\s+(\d{1,3}(?:\.\d{1,3}){3})")


def handle_auth_line(line):
    state = load_state()
    now = time.time()

    # 1) 登录失败(暴力破解)
    if "Failed password" in line or "authentication failure" in line or "Failed publickey" in line:
        m = IP_RE.search(line)
        if not m:
            return
        ip = m.group(1)
        if ip in IGNORE_IPS:
            return
        # 用户名提取
        user = "unknown"
        um = re.search(r"for (?:invalid user )?([\w.-]+)", line)
        if um:
            user = um.group(1)
        fails = state.setdefault("fails", {})
        entry = fails.setdefault(ip, {"count": 0, "first": now, "last": now, "users": []})
        entry["count"] += 1
        entry["last"] = now
        if user not in entry["users"]:
            entry["users"].append(user)
        # 窗口过期则重置
        if now - entry["first"] > FAIL_WINDOW:
            fails[ip] = {"count": 1, "first": now, "last": now, "users": [user]}
            entry = fails[ip]
        save_state(state)

        if entry["count"] >= FAIL_THRESHOLD:
            users = ", ".join(sorted(entry["users"]))
            ban_ip(ip, f"SSH 暴力破解({entry['count']}次/用户:{users})")
        elif entry["count"] >= 3:
            notify("bruteforce",
                   f"⚠️ 检测到 SSH 暴力破解尝试\nIP: `{ip}`\n已失败 {entry['count']} 次\n尝试用户: {', '.join(sorted(entry['users']))}")

    # 2) 登录成功
    elif "Accepted password" in line or "Accepted publickey" in line:
        m = IP_RE.search(line)
        user = re.search(r"for (\w+)", line)
        user = user.group(1) if user else "unknown"
        ip = m.group(1) if m else "unknown"
        notify("login", f"✅ SSH 登录成功\n用户: `{user}`\n来源 IP: `{ip}`\n时间: {time.strftime('%H:%M:%S')}")

    # 3) 提权
    elif "sudo:" in line and "COMMAND=" in line:
        m = re.search(r"sudo:\s+(\w+).*COMMAND=(.+)", line)
        if m:
            notify("sudo", f"🔐 sudo 提权\n用户: `{m.group(1)}`\n命令: `{m.group(2).strip()}`")

    elif "session opened" in line and "su" in line:
        notify("sudo", f"🔐 su 切换用户\n{line.strip()[:120]}")


# ----------------------------------------------------------------------------
# 健康巡检
# ----------------------------------------------------------------------------
def get_ports():
    out = run("ss -tulpn 2>/dev/null")
    ports = set()
    for line in out.splitlines():
        m = re.search(r":(\d+)\s", line)
        if m:
            ports.add(m.group(1))
    return sorted(ports, key=int)


def health_check():
    state = load_state()

    # 负载
    la = run("cat /proc/loadavg | awk '{print $1,$2,$3}'")
    try:
        load1 = float(la.split()[0])
    except Exception:
        load1 = 0.0
    nproc = int(run("nproc") or "1")
    if load1 > nproc * 1.5:
        notify("health", f"📈 负载过高\nload: {la}\nCPU 核数: {nproc}")

    # 内存
    mem = run("free -m | awk '/Mem:/{printf \"%.0f%%\", $3/$2*100}'")
    try:
        mem_pct = int(mem.rstrip("%"))
    except Exception:
        mem_pct = 0
    if mem_pct > 90:
        notify("health", f"🧠 内存使用过高: {mem}")

    # 磁盘
    disk = run("df -h / | awk 'NR==2{print $5}'")
    try:
        disk_pct = int(disk.rstrip("%"))
    except Exception:
        disk_pct = 0
    if disk_pct > 90:
        notify("health", f"💾 磁盘使用过高: {disk}")

    # 端口变化
    ports = get_ports()
    old = set(state.get("ports", []))
    new = set(ports)
    added = new - old
    removed = old - new
    if added or removed:
        msg = "🔌 监听端口发生变化\n"
        if added:
            msg += "新增: " + ", ".join(sorted(added, key=int)) + "\n"
        if removed:
            msg += "关闭: " + ", ".join(sorted(removed, key=int)) + "\n"
        notify("health", msg)
        state["ports"] = ports
        save_state(state)
    elif not old:
        state["ports"] = ports
        save_state(state)

    # 敏感文件变动(简版: 记录 crontab / authorized_keys mtime)
    sensitive = ["/etc/crontab", "/root/.ssh/authorized_keys", "/etc/passwd", "/etc/shadow"]
    sig = {}
    for p in sensitive:
        try:
            sig[p] = os.stat(p).st_mtime
        except Exception:
            sig[p] = None
    old_sig = state.get("files", {})
    changed = []
    for p, mt in sig.items():
        if p in old_sig and old_sig[p] is not None and mt is not None and abs(mt - old_sig[p]) > 0.01:
            changed.append(p)
    if changed:
        notify("health", "🗂️ 敏感文件被修改: " + ", ".join(changed))
    state["files"] = sig
    save_state(state)


# ----------------------------------------------------------------------------
# 日志跟踪(带位置持久化, 重启续读)
# ----------------------------------------------------------------------------
def tail_auth_log(state):
    log(f"开始监控 {AUTH_LOG}")
    # offset/inode 用局部变量维护, 只在保存时写回最新 state, 避免覆盖主循环的数据
    pos = state.get("offset", 0)
    inode = state.get("inode", None)
    try:
        st = os.stat(AUTH_LOG)
        if inode is None:
            pos = st.st_size
            inode = st.st_ino
    except Exception as e:
        log(f"读取 {AUTH_LOG} 失败: {e}")

    while True:
        try:
            st = os.stat(AUTH_LOG)
            # 轮转检测: inode 变化 -> 从头读新文件
            if inode is not None and st.st_ino != inode:
                inode = st.st_ino
                pos = 0
            if inode is None:
                inode = st.st_ino
            with open(AUTH_LOG, "r", encoding="utf-8", errors="ignore") as f:
                f.seek(pos)
                for line in f:
                    line = line.rstrip("\n")
                    handle_auth_line(line)
                pos = f.tell()
            # 仅更新 offset/inode 到最新 state, 保留主循环写入的其他字段
            latest = load_state()
            latest["offset"] = pos
            latest["inode"] = inode
            save_state(latest)
        except FileNotFoundError:
            time.sleep(5)
            continue
        except Exception as e:
            log(f"日志读取异常: {e}")
        time.sleep(1.5)


# ----------------------------------------------------------------------------
# 主入口
# ----------------------------------------------------------------------------
def main():
    os.makedirs(CONFIG_DIR, exist_ok=True)
    state = load_state()
    if not TG_TOKEN:
        log("⚠️ 未找到 Telegram token, 通知功能禁用")
    log(f"server-guardian 启动 | 通知目标: {TG_CHAT_IDS} | 封禁阈值: {FAIL_THRESHOLD} 次/{FAIL_WINDOW}s")
    log(f"当前封禁列表: {list(state.get('banned', {}).keys()) or '无'}")

    # 启动时主动上报一次当前状态
    try:
        tg_send(f"🟢 server-guardian 已上线\n主机: `{hostname()}`\n开始实时防护与监控")
    except Exception:
        pass

    # 后台线程: 日志跟踪
    t = threading.Thread(target=tail_auth_log, args=(state,), daemon=True)
    t.start()

    # 主循环: 健康巡检
    last_health = 0
    while True:
        now = time.time()
        if now - last_health >= HEALTH_INTERVAL:
            try:
                health_check()
                maybe_unban()
            except Exception as e:
                log(f"健康巡检异常: {e}")
            last_health = now
        time.sleep(10)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("收到中断, 退出", flush=True)
        sys.exit(0)
