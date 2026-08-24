#!/bin/sh
L=/root/captive.log

echo "===== 1. 状态转变时间线（只显示状态变化点，最近60条）====="
awk '
/^操作时间/{t=$0}
/^网络状态/{
  s=$0
  if (s!=prev) {print t" | "s; prev=s}
}
/^响应详情/{
  if (s ~ /失败|错误|无响应/) print "      " $0
}
' $L | tail -n 60

echo
echo "===== 2. 最近3次认证事件完整上下文 ====="
for ln in $(grep -n '认证成功\|认证失败' $L | grep '网络状态' | tail -n 3 | cut -d: -f1); do
  echo "--- 第 $ln 行附近 ---"
  sed -n "$((ln-3)),$((ln+1))p" $L
done

echo
echo "===== 3. 每天日志条数（看哪天断过）====="
grep '^操作时间' $L | awk '{print $2}' | uniq -c | tail -n 20

echo
echo "===== 4. 重启原因线索 ====="
ls -la /sys/kernel/debug/crashlog 2>/dev/null && cat /sys/kernel/debug/crashlog 2>/dev/null | head -n 30
logread 2>/dev/null | grep -iE 'deauth|disassoc|phy1-sta0|watchdog|reboot' | head -n 20

echo
echo "===== 5. 当前真实连通性验证 ====="
echo -n "generate_204 状态码: "
curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 http://www.gstatic.com/generate_204
echo
echo -n "baidu 状态码: "
curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 http://www.baidu.com
echo
echo -n "ping 网关: "
ping -c 1 -W 3 10.104.128.1 >/dev/null 2>&1 && echo OK || echo FAIL
echo -n "ping 外网: "
ping -c 1 -W 3 114.114.114.114 >/dev/null 2>&1 && echo OK || echo FAIL
