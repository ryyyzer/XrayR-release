#!/bin/bash

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

cur_dir=$(pwd)

# check root
[[ $EUID -ne 0 ]] && echo -e "${red}错误：${plain} 必须使用root用户运行此脚本！\n" && exit 1

# check os
if [[ -f /etc/redhat-release ]]; then
    release="centos"
elif [[ -f /etc/alpine-release ]]; then
    release="alpine"
elif cat /etc/issue | grep -Eqi "debian"; then
    release="debian"
elif cat /etc/issue | grep -Eqi "ubuntu"; then
    release="ubuntu"
elif cat /etc/issue | grep -Eqi "centos|red hat|redhat"; then
    release="centos"
elif cat /proc/version | grep -Eqi "debian"; then
    release="debian"
elif cat /proc/version | grep -Eqi "ubuntu"; then
    release="ubuntu"
elif cat /proc/version | grep -Eqi "centos|red hat|redhat"; then
    release="centos"
elif cat /proc/version | grep -Eqi "alpine"; then
    release="alpine"
elif cat /etc/issue | grep -Eqi "alpine"; then
    release="alpine"
else
    echo -e "${red}未检测到系统版本，请联系脚本作者！${plain}\n" && exit 1
fi

arch=$(arch)

if [[ $arch == "x86_64" || $arch == "x64" || $arch == "amd64" ]]; then
    arch="64"
elif [[ $arch == "aarch64" || $arch == "arm64" ]]; then
    arch="arm64-v8a"
elif [[ $arch == "s390x" ]]; then
    arch="s390x"
elif [[ $release == alpine && $arch == i[3-6]86 ]]; then
    arch="32"
elif [[ $release == alpine ]]; then
    echo -e "${red}不支持的 Alpine 架构：${arch}${plain}" >&2
    exit 2
else
    arch="64"
    echo -e "${red}检测架构失败，使用默认架构: ${arch}${plain}"
fi

echo "架构: ${arch}"

if [[ $release != alpine && "$(getconf WORD_BIT)" != 32 && "$(getconf LONG_BIT)" != 64 ]]; then
    echo "本软件不支持 32 位系统(x86)，请使用 64 位系统(x86_64)，如果检测有误，请联系作者"
    exit 2
fi

os_version=""

# os version
if [[ -f /etc/os-release ]]; then
    os_version=$(awk -F'[= ."]' '/VERSION_ID/{print $3}' /etc/os-release)
fi
if [[ -z "$os_version" && -f /etc/lsb-release ]]; then
    os_version=$(awk -F'[= ."]+' '/DISTRIB_RELEASE/{print $2}' /etc/lsb-release)
fi

if [[ x"${release}" == x"centos" ]]; then
    if [[ ${os_version} -le 6 ]]; then
        echo -e "${red}请使用 CentOS 7 或更高版本的系统！${plain}\n" && exit 1
    fi
elif [[ x"${release}" == x"ubuntu" ]]; then
    if [[ ${os_version} -lt 16 ]]; then
        echo -e "${red}请使用 Ubuntu 16.04 或更高版本的系统！${plain}\n" && exit 1
    fi
elif [[ x"${release}" == x"debian" ]]; then
    if [[ ${os_version} -lt 8 ]]; then
        echo -e "${red}请使用 Debian 8 或更高版本的系统！${plain}\n" && exit 1
    fi
elif [[ x"${release}" == x"alpine" ]]; then
    if ! command -v rc-service >/dev/null || ! command -v rc-update >/dev/null; then
        echo -e "${red}安装 XrayR 需要使用 OpenRC 的 Alpine Linux。${plain}" >&2
        exit 1
    fi
fi

install_base() {
    if [[ x"${release}" == x"centos" ]]; then
        yum install epel-release -y
        yum install wget curl unzip tar crontabs socat -y
    elif [[ x"${release}" == x"alpine" ]]; then
        apk add --no-cache ca-certificates curl unzip
    else
        apt update -y
        apt install wget curl unzip tar cron socat -y
    fi
}

# 0: running, 1: not running, 2: not installed
check_status() {
    if [[ ! -f /etc/systemd/system/XrayR.service ]]; then
        return 2
    fi
    temp=$(systemctl status XrayR | grep Active | awk '{print $3}' | cut -d "(" -f2 | cut -d ")" -f1)
    [[ $temp == running ]]
}

install_acme() {
    curl https://get.acme.sh | sh
}

install_alpine() (
    set -e
    local url=$1 stage sum file i path pid process_path running rollback_failed
    local bin=/usr/local/XrayR/XrayR init=/etc/init.d/XrayR
    local self=/usr/bin/XrayR alias=/usr/bin/xrayr
    local was_running=0 switching=0 init_changed=0 added_runlevel=0
    local targets=("$bin" "$init" "$self" "$alias")
    local added_configs=()

    umask 077
    exec 9>/run/xrayr-install.lock
    if ! flock -n 9; then
        echo -e "${red}已有其他 XrayR 安装或更新任务在运行。${plain}" >&2
        exit 1
    fi
    mkdir -p /usr/local
    stage=$(mktemp -d /usr/local/.xrayr-install.XXXXXX)
    finish_alpine_install() {
        local status=$?
        set +e
        if ((status != 0 && switching)); then
            echo -e "${red}Alpine 安装或更新失败，正在恢复原来的安装。${plain}" >&2
            rollback_failed=0
            if ((init_changed)) && rc-service XrayR status >/dev/null 2>&1; then
                rc-service XrayR stop || rollback_failed=1
            fi
            if ((added_runlevel)); then
                rc-update del XrayR default || rollback_failed=1
            fi
            for i in "${!targets[@]}"; do
                path=${targets[i]}
                if [[ -e "$stage/previous.$i" || -L "$stage/previous.$i" ]]; then
                    mv -fT "$stage/previous.$i" "$path" || rollback_failed=1
                else
                    rm -f -- "$path" || rollback_failed=1
                fi
            done
            for path in "${added_configs[@]}"; do
                rm -f -- "$path" || rollback_failed=1
            done
            if ((was_running)); then
                rc-service XrayR start 9>&- || rollback_failed=1
            fi
            if ((rollback_failed)); then
                echo -e "${red}恢复未完成，安装文件保留在 $stage。${plain}" >&2
                exit "$status"
            fi
        fi
        rm -rf -- "$stage"
        exit "$status"
    }
    trap finish_alpine_install EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    curl -fLsS "$url" -o "$stage/release.zip"
    curl -fLsS "$url.dgst" -o "$stage/release.dgst"
    sum=$(awk -F= 'toupper($1) ~ /^SHA(2-)?256[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' "$stage/release.dgst")
    if [[ ! $sum =~ ^[[:xdigit:]]{64}$ ]]; then
        echo -e "${red}发布文件缺少有效的 SHA-256 校验值。${plain}" >&2
        exit 1
    fi
    printf '%s  %s\n' "${sum,,}" "$stage/release.zip" | sha256sum -c -
    unzip -q "$stage/release.zip" -d "$stage/package"
    chmod 755 "$stage/package/XrayR"
    "$stage/package/XrayR" version
    curl -fLsS https://raw.githubusercontent.com/ryyyzer/XrayR-release/master/XrayR -o "$stage/init"
    curl -fLsS https://raw.githubusercontent.com/ryyyzer/XrayR-release/master/XrayR.sh -o "$stage/manager"
    sh -n "$stage/init"
    bash -n "$stage/manager"
    chmod 755 "$stage/init" "$stage/manager"
    ln -s XrayR "$stage/alias"

    mkdir -p /etc/XrayR /usr/local/XrayR
    for i in "${!targets[@]}"; do
        path=${targets[i]}
        if [[ -d "$path" && ! -L "$path" ]]; then
            echo -e "${red}预期为文件的路径已被目录占用：$path${plain}" >&2
            exit 1
        fi
        if [[ -e "$path" || -L "$path" ]]; then
            cp -a -- "$path" "$stage/previous.$i"
        fi
    done
    if [[ -f "$init" ]] && rc-service XrayR status >/dev/null 2>&1; then
        rc-service XrayR stop
        was_running=1
    fi

    switching=1
    for file in config.yml dns.json route.json custom_outbound.json custom_inbound.json rulelist geoip.dat geosite.dat; do
        path="/etc/XrayR/$file"
        if [[ ! -e "$path" && ! -L "$path" ]]; then
            added_configs+=("$path")
            cp -- "$stage/package/$file" "$path"
        fi
    done
    mv -fT "$stage/package/XrayR" "$bin"
    mv -fT "$stage/init" "$init"
    init_changed=1
    if [[ ! -e "$stage/previous.1" && ! -L /etc/runlevels/default/XrayR ]]; then
        rc-update add XrayR default
        added_runlevel=1
    fi
    if ((was_running)); then
        rc-service XrayR start 9>&-
        sleep 2
        rc-service XrayR status
        running=0
        for pid in $(pidof XrayR || :); do
            if IFS= read -r -d '' process_path 2>/dev/null < "/proc/$pid/cmdline" && [[ $process_path == "$bin" ]]; then
                running=1
                break
            fi
        done
        if ((!running)); then
            echo -e "${red}OpenRC 未启动新的 XrayR 进程。${plain}" >&2
            exit 1
        fi
    fi
    mv -fT "$stage/manager" "$self"
    mv -fT "$stage/alias" "$alias"

    if [[ ! -e "$stage/previous.1" ]]; then
        echo -e "${green}安装完成。请先配置 /etc/XrayR/config.yml，再运行 XrayR start。${plain}"
    else
        echo -e "${green}更新完成。现有配置、证书和规则已保留。${plain}"
    fi
)

install_XrayR() {
    if [[ -z ${1:-} ]]; then
        last_version=$(curl -Ls "https://api.github.com/repos/ryyyzer/XrayR/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')
        if [[ -n "$last_version" ]]; then
            echo -e "检测到 XrayR 最新版本：${last_version}，开始安装"
            url="https://github.com/ryyyzer/XrayR/releases/download/${last_version}/XrayR-linux-${arch}.zip"
        else
            last_version="latest"
            echo -e "无法通过 GitHub API 获取版本号，使用最新版下载地址"
            url="https://github.com/ryyyzer/XrayR/releases/latest/download/XrayR-linux-${arch}.zip"
        fi
    else
        last_version="v${1#v}"
        url="https://github.com/ryyyzer/XrayR/releases/download/${last_version}/XrayR-linux-${arch}.zip"
        echo -e "开始安装 XrayR ${last_version}"
    fi

    if [[ $release == alpine ]]; then
        install_alpine "$url"
        return $?
    fi

    if [[ -e /usr/local/XrayR/ ]]; then
        rm /usr/local/XrayR/ -rf
    fi
    mkdir /usr/local/XrayR/ -p
    cd /usr/local/XrayR/ || exit 1

    if ! wget -q -N --no-check-certificate -O /usr/local/XrayR/XrayR-linux.zip "$url"; then
        echo -e "${red}下载 XrayR ${last_version} 失败，请检查网络和版本。${plain}"
        exit 1
    fi

    unzip XrayR-linux.zip
    rm XrayR-linux.zip -f
    chmod +x XrayR
    mkdir /etc/XrayR/ -p
    rm /etc/systemd/system/XrayR.service -f
    file="https://github.com/ryyyzer/XrayR-release/raw/master/XrayR.service"
    wget -q -N --no-check-certificate -O /etc/systemd/system/XrayR.service ${file}
    systemctl daemon-reload
    systemctl stop XrayR
    systemctl enable XrayR

    echo -e "${green}XrayR ${last_version}${plain} 安装完成，已设置开机自启"
    cp geoip.dat /etc/XrayR/
    cp geosite.dat /etc/XrayR/ 

    if [[ ! -f /etc/XrayR/config.yml ]]; then
        cp config.yml /etc/XrayR/
        echo -e ""
        echo -e "全新安装，请先参看教程：https://github.com/ryyyzer/XrayR，配置必要的内容"
    else
        systemctl start XrayR
        sleep 2
        check_status
        echo -e ""
        if [[ $? == 0 ]]; then
            echo -e "${green}XrayR 重启成功${plain}"
        else
            echo -e "${red}XrayR 可能启动失败，请稍后使用 XrayR log 查看日志信息，若无法启动，则可能更改了配置格式，请前往 wiki 查看：https://github.com/ryyyzer/XrayR/wiki${plain}"
        fi
    fi

    if [[ ! -f /etc/XrayR/dns.json ]]; then
        cp dns.json /etc/XrayR/
    fi
    if [[ ! -f /etc/XrayR/route.json ]]; then
        cp route.json /etc/XrayR/
    fi
    if [[ ! -f /etc/XrayR/custom_outbound.json ]]; then
        cp custom_outbound.json /etc/XrayR/
    fi
    if [[ ! -f /etc/XrayR/custom_inbound.json ]]; then
        cp custom_inbound.json /etc/XrayR/
    fi
    if [[ ! -f /etc/XrayR/rulelist ]]; then
        cp rulelist /etc/XrayR/
    fi
    curl -o /usr/bin/XrayR -Ls https://raw.githubusercontent.com/ryyyzer/XrayR-release/master/XrayR.sh
    chmod +x /usr/bin/XrayR
    ln -s /usr/bin/XrayR /usr/bin/xrayr # 小写兼容
    chmod +x /usr/bin/xrayr
    cd $cur_dir
    rm -f install.sh
    echo -e ""
    echo "XrayR 管理脚本使用方法 (兼容使用xrayr执行，大小写不敏感): "
    echo "------------------------------------------"
    echo "XrayR                    - 显示管理菜单 (功能更多)"
    echo "XrayR start              - 启动 XrayR"
    echo "XrayR stop               - 停止 XrayR"
    echo "XrayR restart            - 重启 XrayR"
    echo "XrayR status             - 查看 XrayR 状态"
    echo "XrayR enable             - 设置 XrayR 开机自启"
    echo "XrayR disable            - 取消 XrayR 开机自启"
    echo "XrayR log                - 查看 XrayR 日志"
    echo "XrayR update             - 更新 XrayR"
    echo "XrayR update x.x.x       - 更新 XrayR 指定版本"
    echo "XrayR config             - 显示配置文件内容"
    echo "XrayR install            - 安装 XrayR"
    echo "XrayR uninstall          - 卸载 XrayR"
    echo "XrayR version            - 查看 XrayR 版本"
    echo "------------------------------------------"
}

echo -e "${green}开始安装${plain}"
if [[ $release == alpine ]]; then
    install_base || exit 1
else
    install_base
fi
install_XrayR "${1:-}"
