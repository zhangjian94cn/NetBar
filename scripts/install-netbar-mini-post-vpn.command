#!/bin/zsh
# Separate, explicit opt-in. No change to sudoers, Apple services, or the existing Guardian.
set -euo pipefail
label=com.zjah.NetBarMiniPostVPN
tool="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"
domain="system/$label"
source_bin="${0:A:h}/NetBarMiniPostVPN"
mode="${1:---install}"
[[ "$EUID" != 0 ]] || { print -u2 "请从 Mini 的普通管理员账号启动"; exit 1; }

if [[ "$mode" == --remove && "$#" == 1 ]]; then
    /usr/bin/sudo /bin/launchctl bootout "$domain" || {
        if /bin/launchctl print "$domain" >/dev/null 2>&1; then exit 1; fi
    }
    /usr/bin/sudo /bin/rm -f "$plist" "$tool"
    print "已移除 NetBar 退出后恢复模块，未改动当前网络。"
    exit 0
fi
[[ "$mode" == --install || "$mode" == --authorize ]] || exit 64
[[ -x "$source_bin" && ! -L "$source_bin" ]] || exit 66
hash="$(/usr/bin/shasum -a 256 "$source_bin" | /usr/bin/awk '{print $1}')"
[[ "$hash" != *[^0-9a-f]* && ${#hash} == 64 ]] || exit 65
if [[ "$#" == 2 ]]; then [[ "$2" == "$hash" ]] || exit 65; fi
print "仅当原来已开启的转发在 aTrust 退出时停止，并且共享仍开启、VPN 已退出且稳定至少 90 秒时，尝试恢复一次。"
print "本模块不会启动或关闭共享，不修改 VPN、DNS 或 sudoers。"
# Stage in a private root-owned directory and recheck the approved digest before
# execution. The administrator prompt authenticates this fixed installation only.
payload="$(/bin/cat <<'ROOT'
set -eu
umask 077
source_bin="$1"
hash="$2"
label=com.zjah.NetBarMiniPostVPN
tool="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"
domain="system/$label"
if [[ -e "$tool" || -L "$tool" || -e "$plist" || -L "$plist" ]] || /bin/launchctl print "$domain" >/dev/null 2>&1; then
    echo "已有安装，未覆盖。请先核对已安装的版本。" >&2
    exit 3
fi
dir="$(/usr/bin/mktemp -d /Library/PrivilegedHelperTools/.netbar-post-vpn.XXXXXXXX)"
created_tool=0
created_plist=0
success=0
cleanup() {
    if [[ "$success" != 1 ]]; then
        if [[ "$created_plist" == 1 ]]; then
            /bin/launchctl bootout "$domain" 2>/dev/null || true
            /bin/rm -f "$plist"
        fi
        if [[ "$created_tool" == 1 ]]; then /bin/rm -f "$tool"; fi
    fi
    /bin/rm -f "$dir/new" "$dir/service.plist"
    /bin/rmdir "$dir"
}
trap cleanup EXIT
/usr/bin/install -o root -g wheel -m 0755 "$source_bin" "$dir/new"
[[ "$(/usr/bin/shasum -a 256 "$dir/new" | /usr/bin/awk '{print $1}')" == "$hash" ]] || exit 65
"$dir/new" --check || { echo "未通过本机共享或 VPN 环境只读检查，未启用。" >&2; exit 4; }
/bin/cat > "$dir/service.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>$tool</string><string>--watch</string></array>
<key>KeepAlive</key><true/>
<key>ProcessType</key><string>Background</string>
<key>ThrottleInterval</key><integer>60</integer>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$dir/service.plist"
/bin/chmod 0644 "$dir/service.plist"
/bin/ln "$dir/new" "$tool"
created_tool=1
/bin/ln "$dir/service.plist" "$plist"
created_plist=1
/bin/launchctl bootstrap system "$plist"
/bin/sleep 3
/bin/launchctl print "$domain" | /usr/bin/grep -q 'state = running'
success=1
ROOT
)"
if [[ "$mode" == --authorize ]]; then
    /usr/bin/osascript - "$payload" "$source_bin" "$hash" <<'AUTH'
on run argv
  set cmd to "/bin/zsh -fc " & quoted form of (item 1 of argv) & " netbar-install " & quoted form of (item 2 of argv) & " " & quoted form of (item 3 of argv)
  do shell script cmd with prompt "NetBar 安装 Mini 共享恢复组件。只在确认公司 VPN 退出且稳定后，恢复原来已开启的转发一次。" with administrator privileges
end run
AUTH
else
    /usr/bin/sudo /bin/zsh -fc "$payload" netbar-install "$source_bin" "$hash"
fi
print "NetBar Mini 共享恢复模块已启用。"
