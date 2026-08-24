#!/bin/sh
#=================================================
# HTU_Student 校园网自动认证脚本（修复版 2026-08-24）
#
# 相对原版的修复：
#   1. 所有 curl 请求都加超时（原版抓取 Portal 页面无超时，Portal 异常时
#      进程永久挂死，cron 每分钟堆积一个实例，最终耗尽内存整机卡死）
#   2. flock 单实例锁，杜绝脚本实例堆积
#   3. 连通性判定只用 generate_204（实测本网络认证后仍阻断 ICMP，
#      原版 ping 回退必然误判离线，导致已认证状态下反复重认证）
#   4. 增加 WiFi 掉线/无IP 自愈（wifi reassociate / ifup wwan）
#   5. 日志超过 512KB 自动截断（原版每月才清，且每次运行 cat 全量输出）
#   6. 认证参数完整 URL 编码
#=================================================

#---------------- 配置区 ----------------
log="/root/captive.log"
portalServer="http://10.101.2.194:6060"
userid=250408****
password="Myhtu****"
operatorSuffix="@htu"
wanInterface="phy1-sta0"
#----------------------------------------

portalURL=""
macAddress=""
hostname=""
wanIP=""
wlanacname=""
wlanacIp=""
vlan=""
portalpageid=""
timestamp=""
uuid=""
version=""
authResult=""
connection="0"

LOCK_FILE="/tmp/loader.lock"
FAIL_COUNT_FILE="/tmp/loader_failcount"
LOG_MAX_KB=512
USER_AGENT='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36'

# 单实例锁：上一实例未退出则直接退出，防止实例堆积拖垮路由器
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
	echo "上一个实例仍在运行，本次退出"
	exit 0
fi

if ! command -v curl >/dev/null 2>&1; then
	echo "错误: 未找到 curl！请安装: opkg update && opkg install curl"
	exit 1
fi

touch "$log"
timemark=$(date +"%Y年%m月%d日 %H:%M:%S")

# 完整URL编码（%必须最先替换）
urlencode() {
	echo "$1" | sed -e 's/%/%25/g' \
		-e 's/ /%20/g' \
		-e 's/@/%40/g' \
		-e 's/:/%3A/g' \
		-e 's/&/%26/g' \
		-e 's/+/%2B/g' \
		-e 's/=/%3D/g' \
		-e 's/#/%23/g' \
		-e 's/?/%3F/g' \
		-e 's,/,%2F,g'
}

# 从URL中提取参数值
getUrlParam() {
	echo "$2" | sed -n "s/.*[?&]$1=\([^&]*\).*/\1/p" | sed 's/%40/@/g'
}

# 获取重定向后的最终URL
http_redirect_url() {
	curl -Ls --interface "$wanInterface" -o /dev/null -w '%{url_effective}' \
		--connect-timeout 5 --max-time 8 "$1" 2>/dev/null || echo "$1"
}

# 连通性检查：只有 generate_204 返回 204 才算真正在线
# （本网络认证后仍阻断 ICMP，不能用 ping 判断；baidu 未认证时会被302劫持，
#   只有 204 无歧义。重试一次防止瞬时丢包误判）
CheckOnline() {
	local code i=1
	while [ $i -le 2 ]; do
		code=$(curl -s --interface "$wanInterface" -o /dev/null -w '%{http_code}' \
			--connect-timeout 5 --max-time 8 \
			"http://www.gstatic.com/generate_204" 2>/dev/null)
		if [ "$code" = "204" ]; then
			return 0
		fi
		[ $i -eq 1 ] && sleep 3
		i=$((i+1))
	done
	return 1
}

# WiFi/网络自愈：确认离线后调用
NetRecovery() {
	local assoc ip n
	assoc=$(iw dev "$wanInterface" link 2>/dev/null | grep -c 'Connected to')
	ip=$(ip addr show "$wanInterface" 2>/dev/null | grep 'inet ' | head -1 | awk '{print $2}' | cut -d'/' -f1)

	if [ "$assoc" != "1" ]; then
		# STA 未关联：连续3次才重连，避免抖动期反复重启无线
		n=$(cat "$FAIL_COUNT_FILE" 2>/dev/null || echo 0)
		n=$((n+1))
		echo "$n" > "$FAIL_COUNT_FILE"
		echo "WiFi未关联（连续${n}次）"
		if [ "$n" -ge 3 ]; then
			echo "执行 wifi reassociate 尝试重新关联..."
			wifi reassociate >/dev/null 2>&1
			echo 0 > "$FAIL_COUNT_FILE"
			sleep 15
		fi
	else
		echo 0 > "$FAIL_COUNT_FILE"
		if [ -z "$ip" ]; then
			echo "已关联但无IP，执行 ifup wwan 重新获取..."
			ifup wwan >/dev/null 2>&1
			sleep 10
		fi
	fi
}

# 从服务器获取Portal配置（JSON格式）
getPortalConfig() {
	local queryParams=""
	if echo "${portalURL}" | grep -q '?'; then
		queryParams=$(echo "${portalURL}" | sed 's/.*?//')
	fi

	local configUrl="${portalServer}/PortalJsonAction.do"
	if [ -n "${queryParams}" ]; then
		configUrl="${configUrl}?${queryParams}&viewStatus=1"
	else
		configUrl="${configUrl}?viewStatus=1"
	fi

	echo "从服务器获取Portal配置: ${configUrl}"

	local jsonResponse
	jsonResponse=$(curl -s -L --interface "$wanInterface" "$configUrl" \
		-H 'Accept: application/json, text/javascript, */*; q=0.01' \
		-H "User-Agent: $USER_AGENT" \
		--connect-timeout 5 \
		--max-time 10 \
		2>/dev/null)

	if [ -n "${jsonResponse}" ]; then
		echo "获取到Portal配置响应"

		local jsonFlat
		jsonFlat=$(echo "${jsonResponse}" | tr -d '\n\r' | sed 's/[[:space:]]*//g')

		# 提取portalpageid
		local extractedPageid
		extractedPageid=$(echo "${jsonFlat}" | grep -o '"portalconfig"[^}]*"id"[^"]*"[^"]*"' | grep -o '"id"[^"]*"[^"]*"' | grep -o '"[^"]*"[^"]*"' | head -1 | cut -d'"' -f4)
		if [ -z "${extractedPageid}" ]; then
			extractedPageid=$(echo "${jsonResponse}" | grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | grep -o '"[^"]*"' | tail -1 | sed 's/"//g')
		fi
		if [ -n "${extractedPageid}" ] && [ "${extractedPageid}" != "null" ]; then
			portalpageid="${extractedPageid}"
			echo "从配置获取到portalpageid: ${portalpageid}"
		fi

		# 提取timestamp
		local extractedTimestamp
		extractedTimestamp=$(echo "${jsonFlat}" | grep -o '"portalconfig"[^}]*"timestamp"[^"]*"[^"]*"' | grep -o '"timestamp"[^"]*"[^"]*"' | grep -o '"[^"]*"[^"]*"' | head -1 | cut -d'"' -f4)
		if [ -z "${extractedTimestamp}" ]; then
			extractedTimestamp=$(echo "${jsonResponse}" | grep -o '"timestamp"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | grep -o '"[^"]*"' | tail -1 | sed 's/"//g')
		fi
		if [ -n "${extractedTimestamp}" ] && [ "${extractedTimestamp}" != "null" ]; then
			timestamp="${extractedTimestamp}"
			echo "从配置获取到timestamp: ${timestamp}"
		fi

		# 提取uuid
		local extractedUuid
		extractedUuid=$(echo "${jsonFlat}" | grep -o '"portalconfig"[^}]*"uuid"[^"]*"[^"]*"' | grep -o '"uuid"[^"]*"[^"]*"' | grep -o '"[^"]*"[^"]*"' | head -1 | cut -d'"' -f4)
		if [ -z "${extractedUuid}" ]; then
			extractedUuid=$(echo "${jsonResponse}" | grep -o '"uuid"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | grep -o '"[^"]*"' | tail -1 | sed 's/"//g')
		fi
		if [ -n "${extractedUuid}" ] && [ "${extractedUuid}" != "null" ]; then
			uuid="${extractedUuid}"
			echo "从配置获取到uuid: ${uuid}"
		fi

		# 提取version
		local extractedVersion
		extractedVersion=$(echo "${jsonFlat}" | grep -o '"serverForm"[^}]*"portalVer"[^"]*"[^"]*"' | grep -o '"portalVer"[^"]*"[^"]*"' | grep -o '"[^"]*"[^"]*"' | head -1 | cut -d'"' -f4)
		if [ -z "${extractedVersion}" ]; then
			extractedVersion=$(echo "${jsonResponse}" | grep -o '"portalVer"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | grep -o '"[^"]*"' | tail -1 | sed 's/"//g')
		fi
		if [ -n "${extractedVersion}" ] && [ "${extractedVersion}" != "null" ]; then
			version="${extractedVersion}"
			echo "从配置获取到version: ${version}"
		fi
	else
		echo "警告: 无法从服务器获取Portal配置，将使用默认值"
	fi
}

# 获取设备信息（动态获取IP、MAC和主机名）
GetDeviceInfo() {
	echo "开始获取设备信息..."
	echo "尝试从接口 ${wanInterface} 获取IP和MAC地址..."

	if command -v iw >/dev/null 2>&1; then
		macAddress=$(iw dev ${wanInterface} info 2>/dev/null | grep "addr" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')
		[ -n "${macAddress}" ] && echo "从 iw dev 获取到MAC地址: ${macAddress}"
	fi

	if [ -z "${macAddress}" ] && command -v ip >/dev/null 2>&1; then
		macAddress=$(ip link show ${wanInterface} 2>/dev/null | grep "ether" | awk '{print $2}' | tr '[:upper:]' '[:lower:]')
		[ -n "${macAddress}" ] && echo "从 ip link 获取到MAC地址: ${macAddress}"
	fi

	if [ -z "${macAddress}" ]; then
		macAddress=$(ifconfig ${wanInterface} 2>/dev/null | grep "HWaddr\|ether" | awk '{print $NF}' | tr '[:upper:]' '[:lower:]')
		[ -n "${macAddress}" ] && echo "从 ifconfig 获取到MAC地址: ${macAddress}"
	fi

	if command -v ip >/dev/null 2>&1; then
		wanIP=$(ip addr show ${wanInterface} 2>/dev/null | grep "inet " | head -1 | awk '{print $2}' | cut -d'/' -f1)
		[ -n "${wanIP}" ] && echo "从 ${wanInterface} 获取到IP: ${wanIP}"
	fi

	if [ -z "${wanIP}" ]; then
		wanIP=$(ifconfig ${wanInterface} 2>/dev/null | grep "inet addr" | cut -d: -f2 | cut -d' ' -f1)
		[ -n "${wanIP}" ] && echo "从 ifconfig 获取到IP: ${wanIP}"
	fi

	# 接口没有IP时等待DHCP分配（最多10秒）
	if [ -z "${wanIP}" ]; then
		echo "接口 ${wanInterface} 当前没有IP地址，等待DHCP分配..."
		local waitCount=0
		local maxWait=10
		while [ ${waitCount} -lt ${maxWait} ] && [ -z "${wanIP}" ]; do
			sleep 1
			waitCount=$((waitCount + 1))
			if command -v ip >/dev/null 2>&1; then
				wanIP=$(ip addr show ${wanInterface} 2>/dev/null | grep "inet " | head -1 | awk '{print $2}' | cut -d'/' -f1)
			fi
			if [ -z "${wanIP}" ]; then
				wanIP=$(ifconfig ${wanInterface} 2>/dev/null | grep "inet addr" | cut -d: -f2 | cut -d' ' -f1)
			fi
			if [ -n "${wanIP}" ]; then
				echo "等待 ${waitCount} 秒后获取到IP: ${wanIP}"
				break
			fi
		done

		if [ -z "${wanIP}" ]; then
			echo "提示: ${wanInterface} 等待 ${maxWait} 秒后仍无IP（可能未认证，属正常）"
		fi
	fi

	hostname=$(uci get system.@system[0].hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || echo 'OpenWrt')

	echo "========================================"
	echo "设备信息获取结果:"
	echo "  MAC地址: ${macAddress:-未获取}"
	echo "  IP地址: ${wanIP:-未获取（可能未认证）}"
	echo "  主机名: ${hostname}"
	echo "  使用接口: ${wanInterface}"
	echo "========================================"
}

# 获取Portal页面并解析参数
GetPortalPage() {
	echo "尝试获取Portal页面..."
	local redirectURL
	redirectURL=$(http_redirect_url "http://www.gstatic.com/generate_204")

	case "${redirectURL}" in
		http://10.101.2.194:6060/portal*)
			portalURL="${redirectURL}"
			echo "获取到Portal URL: ${portalURL}"

			local portalIP
			portalIP=$(getUrlParam "wlanuserip" "${portalURL}")
			if [ -n "${portalIP}" ]; then
				echo "从Portal URL提取到IP: ${portalIP}"
				wanIP="${portalIP}"
			fi

			wlanacname=$(getUrlParam "wlanacname" "${portalURL}")
			wlanacIp=$(getUrlParam "wlanacIp" "${portalURL}")
			vlan=$(getUrlParam "vlan" "${portalURL}")

			# URL中参数不完整时，访问Portal页面提取（已加超时，防止挂死）
			if [ -z "${wlanacname}" ] || [ -z "${wlanacIp}" ] || [ -z "${vlan}" ]; then
				echo "从Portal URL提取参数不完整，尝试访问Portal页面..."
				local portalContent
				portalContent=$(curl -s -L --interface "$wanInterface" "${portalURL}" \
					-H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' \
					-H "User-Agent: $USER_AGENT" \
					--connect-timeout 5 \
					--max-time 10 \
					2>/dev/null)

				if [ -z "${wlanacname}" ]; then
					wlanacname=$(echo "${portalContent}" | grep -o 'wlanacname[=:][^"& ]*' | cut -d'=' -f2 | cut -d'"' -f1 | head -1)
				fi
				if [ -z "${wlanacIp}" ]; then
					wlanacIp=$(echo "${portalContent}" | grep -o 'wlanacIp[=:][^"& ]*' | cut -d'=' -f2 | cut -d'"' -f1 | head -1)
				fi
				if [ -z "${vlan}" ]; then
					vlan=$(getUrlParam "vlan" "${portalURL}")
				fi
			fi

			[ -z "${wlanacname}" ] && wlanacname="HSD-BRAS-2"
			[ -z "${wlanacIp}" ] && wlanacIp="10.101.2.36"
			if [ -z "${vlan}" ]; then
				vlan=$(getUrlParam "vlan" "${portalURL}")
				[ -z "${vlan}" ] && vlan="19953614"
			fi

			getPortalConfig

			[ -z "${portalpageid}" ] && portalpageid="81"
			[ -z "${version}" ] && version="0"

			echo "解析的参数: wlanacname=${wlanacname}, wlanacIp=${wlanacIp}, vlan=${vlan}, portalpageid=${portalpageid}, version=${version}"
			return 0
			;;
		*)
			# 未获取到重定向：直接访问Portal服务器尝试
			echo "无法通过generate_204获取重定向，尝试直接访问Portal服务器..."
			if [ -n "${macAddress}" ] && [ -n "${hostname}" ]; then
				local tempPortalURL="${portalServer}/portal.do?wlanuserip=${wanIP}&wlanacname=HSD-BRAS-2&mac=${macAddress}&vlan=19953614&hostname=${hostname}"
				echo "尝试访问: ${tempPortalURL}"

				local newRedirectURL
				newRedirectURL=$(http_redirect_url "${tempPortalURL}")
				newRedirectURL=$(echo "${newRedirectURL}" | sed 's/http:\/\/[^ ]*http:\/\//http:\/\//' | head -1)

				if echo "${newRedirectURL}" | grep -q "10.101.2.194:6060/portal"; then
					portalURL="${newRedirectURL}"
					echo "通过直接访问获取到Portal URL: ${portalURL}"

					local portalIP
					portalIP=$(getUrlParam "wlanuserip" "${portalURL}")
					if [ -n "${portalIP}" ]; then
						echo "从Portal URL提取到IP: ${portalIP}"
						wanIP="${portalIP}"
					fi

					wlanacname=$(getUrlParam "wlanacname" "${portalURL}")
					wlanacIp=$(getUrlParam "wlanacIp" "${portalURL}")
					vlan=$(getUrlParam "vlan" "${portalURL}")
				else
					portalURL="${tempPortalURL}"
					echo "无法获取Portal重定向，使用默认参数构造URL"
				fi
			else
				portalURL="${portalServer}/portal.do?wlanuserip=${wanIP}&wlanacname=HSD-BRAS-2&mac=${macAddress}&vlan=19953614&hostname=${hostname}"
				echo "使用构造的Portal URL和默认参数: ${portalURL}"
			fi

			[ -z "${wlanacname}" ] && wlanacname="HSD-BRAS-2"
			[ -z "${wlanacIp}" ] && wlanacIp="10.101.2.36"
			[ -z "${vlan}" ] && vlan="19953614"

			getPortalConfig

			[ -z "${portalpageid}" ] && portalpageid="81"
			[ -z "${version}" ] && version="0"

			echo "解析的参数: wlanacname=${wlanacname}, wlanacIp=${wlanacIp}, vlan=${vlan}, portalpageid=${portalpageid}, version=${version}"
			return 1
			;;
	esac
}

# 生成UUID（兼容BusyBox）
generateUUID() {
	if [ -c /dev/urandom ]; then
		local hex
		hex=$(od -A n -t x1 -N 16 /dev/urandom 2>/dev/null | tr -d ' \n')
		if [ -n "${hex}" ]; then
			local part1 part2 part3 part4 part5
			part1=$(echo "${hex}" | cut -c1-8)
			part2=$(echo "${hex}" | cut -c9-12)
			part3=$(echo "${hex}" | cut -c13-16)
			part4=$(echo "${hex}" | cut -c17-20)
			part5=$(echo "${hex}" | cut -c21-32)
			if [ -n "${part1}" ] && [ -n "${part5}" ]; then
				echo "${part1}-${part2}-${part3}-${part4}-${part5}"
				return 0
			fi
		fi
	fi

	local ts_hex r1 r2 r3 r4 r5 r6
	ts_hex=$(printf "%08x" $(( $(date +%s) % 4294967296 )))
	r1=$(awk 'BEGIN{srand();printf("%04x",int(rand()*65535))}')
	r2=$(awk 'BEGIN{srand();printf("%04x",int(rand()*65535))}')
	r3=$(awk 'BEGIN{srand();printf("%04x",int(rand()*65535))}')
	r4=$(awk 'BEGIN{srand();printf("%04x",int(rand()*65535))}')
	r5=$(awk 'BEGIN{srand();printf("%04x",int(rand()*65535))}')
	r6=$(awk 'BEGIN{srand();printf("%04x",int(rand()*65535))}')
	echo "${ts_hex}-${r1}-${r2}-${r3}-${r4}${r5}${r6}"
}

# 认证请求（模拟浏览器行为，使用quickauth.do）
Auth() {
	echo "步骤1: 准备认证参数..."

	if [ -z "${wanIP}" ]; then
		echo "警告: IP地址为空，仍将尝试认证（服务器可能返回正确IP）"
	fi
	if [ -z "${macAddress}" ]; then
		echo "警告: MAC地址为空，可能影响认证"
	fi

	if [ -z "${timestamp}" ]; then
		echo "警告: timestamp为空，生成时间戳..."
		timestamp="$(date +%s)000"
	fi

	if [ -z "${uuid}" ]; then
		echo "警告: uuid为空，生成UUID..."
		uuid=$(generateUUID)
	fi

	[ -z "${version}" ] && version="0"

	local encodedUserid encodedPassword encodedMac encodedHostname
	encodedUserid=$(urlencode "${userid}${operatorSuffix}")
	encodedPassword=$(urlencode "${password}")
	encodedMac=$(urlencode "${macAddress}")
	encodedHostname=$(urlencode "${hostname}")

	local authUrl="${portalServer}/quickauth.do?userid=${encodedUserid}&passwd=${encodedPassword}&wlanuserip=${wanIP}&wlanuseripv6=&wlanacname=${wlanacname}&wlanacIp=${wlanacIp}&ssid=&vlan=${vlan}&mac=${encodedMac}&version=${version}&portalpageid=${portalpageid}&timestamp=${timestamp}&uuid=${uuid}&portaltype=0&hostname=${encodedHostname}&bindCtrlId="

	echo "步骤2: 发送认证请求..."
	echo "使用的参数:"
	echo "  IP地址: ${wanIP}"
	echo "  MAC地址: ${macAddress}"
	echo "  主机名: ${hostname}"
	echo "  AC名称: ${wlanacname}"
	echo "  AC IP: ${wlanacIp}"
	echo "  VLAN: ${vlan}"

	local responseBody httpCode
	responseBody=$(curl -s -L --interface "$wanInterface" "${authUrl}" \
		-H 'Accept: application/json, text/javascript, */*; q=0.01' \
		-H 'Accept-Encoding: gzip, deflate' \
		-H 'Accept-Language: zh-CN,zh;q=0.9,en;q=0.8,en-GB;q=0.7,en-US;q=0.6' \
		-H 'Connection: keep-alive' \
		-H "Host: 10.101.2.194:6060" \
		-H "Referer: ${portalURL:-${portalServer}/portal.do}" \
		-H "User-Agent: ${USER_AGENT} Edg/141.0.0.0" \
		-H 'X-Requested-With: XMLHttpRequest' \
		-H "Cookie: macAuth=${macAddress}" \
		--connect-timeout 10 \
		--max-time 30 \
		--compressed \
		-w "\nHTTP_CODE:%{http_code}" \
		2>/dev/null)

	httpCode=$(echo "${responseBody}" | grep "HTTP_CODE:" | cut -d: -f2)
	responseBody=$(echo "${responseBody}" | grep -v "HTTP_CODE:")

	if [ -z "${responseBody}" ]; then
		echo "警告: 未收到响应，尝试获取详细错误信息..."
		local errorInfo
		errorInfo=$(curl -s -L --interface "$wanInterface" "${authUrl}" \
			-H 'Accept: application/json, text/javascript, */*; q=0.01' \
			-H "Referer: ${portalURL:-${portalServer}/portal.do}" \
			-H "User-Agent: ${USER_AGENT} Edg/141.0.0.0" \
			--connect-timeout 10 \
			--max-time 30 \
			-w "\nHTTP_CODE:%{http_code}\nERROR:%{errormsg}" \
			2>&1)
		responseBody=$(echo "${errorInfo}" | grep -v "HTTP_CODE:" | grep -v "ERROR:")
		httpCode=$(echo "${errorInfo}" | grep "HTTP_CODE:" | cut -d: -f2)
		if [ -z "${responseBody}" ]; then
			responseBody="请求失败: $(echo "${errorInfo}" | grep "ERROR:" | cut -d: -f2-)"
		fi
	fi

	echo "HTTP状态码: ${httpCode:-未知}"
	echo "认证响应: ${responseBody:-无响应}"
	authResult="${responseBody:-无响应}"

	# code="0" 表示认证成功（根据portalUtil.js）
	if echo "${responseBody}" | grep -qi '"code":"0"\|"code":0'; then
		echo "步骤3: 认证成功 (code=0)"
		local message
		message=$(echo "${responseBody}" | grep -o '"message":"[^"]*"' | cut -d'"' -f4)
		if [ -n "${message}" ] && [ "${message}" != "null" ]; then
			authResult="认证成功: ${message}"
		else
			authResult="认证成功: ${responseBody}"
		fi
	elif echo "${responseBody}" | grep -qi '"result":"success"\|"code":"1"\|"code":1\|success\|成功'; then
		echo "步骤3: 认证成功"
		authResult="认证成功: ${responseBody}"
	elif echo "${responseBody}" | grep -qi '"result":"fail"\|"code":"-1"\|"code":-1\|fail\|失败'; then
		echo "步骤3: 认证失败"
		authResult="认证失败: ${responseBody}"
	else
		echo "步骤3: 认证响应: ${responseBody}"
		authResult="认证响应: ${responseBody}"
	fi
}

# 日志记录
Logger() {
	local result
	if [ "${connection}" = "1" ]; then
		if [ "${authResult}" = "网络已连接，无需认证" ]; then
			result="网络已连接，无需认证"
		else
			result="网络正常"
		fi
	else
		case "${authResult}" in
			*"已经在线"*|*"已登录"*)
				result="当前设备已登录"
				;;
			*'"code":"1"'*|*'"code":1'*)
				result="认证检查成功"
				;;
			*'"code":"0"'*|*'"code":0'*|*"认证成功"*)
				result="认证成功"
				;;
			*'"code":"-1"'*|*'"code":-1'*)
				result="认证失败，服务器返回code=-1"
				;;
			*'result":"success'*)
				result="认证成功"
				;;
			*'用户数量上限'*|*'用户在线数'*)
				result="其他设备已登录"
				;;
			*'欠费'*)
				result="账户已欠费"
				;;
			*'密码'*|*'username'*)
				result="用户名或密码错误"
				;;
			*'msg'*)
				local msg
				msg=$(echo "${authResult}" | grep '"msg":"' | cut -d'"' -f4)
				if [ -n "${msg}" ]; then
					result="认证失败: ${msg}"
				else
					result="认证失败"
				fi
				;;
			*)
				if [ -z "${authResult}" ]; then
					result="认证失败：网络无响应"
				else
					result="认证失败，服务器返回: ${authResult}"
				fi
				;;
		esac
	fi
	printf "--------------------------------\n操作时间: %s\n网络状态: %s\n响应详情: %s\n\n" "${timemark}" "${result}" "${authResult}" >>"$log"
}

# 日志截断：超过 512KB 时只保留最后 1000 行（替代原版每月清空）
TrimLog() {
	local size
	size=$(wc -c < "$log" 2>/dev/null || echo 0)
	if [ "$size" -gt $((LOG_MAX_KB * 1024)) ]; then
		tail -n 1000 "$log" > /tmp/captive.trim && mv /tmp/captive.trim "$log"
		printf "---- 日志已于 %s 截断（超过%sKB）----\n\n" "${timemark}" "${LOG_MAX_KB}" >>"$log"
	fi
}

# 主运行函数
Run() {
	authResult=""

	echo "检查网络连接状态..."
	if CheckOnline; then
		connection="1"
		echo "网络连接正常，无需执行认证操作"
		authResult="网络已连接，无需认证"
		echo 0 > "$FAIL_COUNT_FILE"
		Logger
		TrimLog
		tail -n 4 "$log"
		exit 0
	fi

	connection="0"
	echo "网络未连接，开始认证流程..."

	GetDeviceInfo

	# WiFi掉线/无IP自愈
	NetRecovery

	GetPortalPage

	echo "执行认证..."
	Auth

	Logger
	TrimLog
	tail -n 4 "$log"
	exit 0
}

Run
