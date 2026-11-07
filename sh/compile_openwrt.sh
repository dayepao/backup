#!/usr/bin/env bash
set -euo pipefail

#### 输出颜色
red="\033[31m"
green="\033[32m"
yellow="\033[33m"
plain="\033[0m"

#### 输出函数
print_color() {
    local color_code="$1"
    local message="$2"
    local color_var="${!color_code:-$plain}"
    printf "%b%s%b\n" "$color_var" "$message" "$plain"
}

info() { print_color green "信息：$*"; }
warn() { print_color yellow "警告：$*"; }
error() { print_color red "错误：$*"; }

#### 下载文件，失败或文件为空时重试一次
download_file() {
    local target="$1"
    local url="$2"
    local temp_file="${target}.part"
    local attempt

    for attempt in 1 2; do
        if wget -O "$temp_file" "$url"; then
            if [[ -f "$temp_file" && -s "$temp_file" ]]; then
                mv -f -- "$temp_file" "$target"
                return 0
            fi
        fi

        rm -f -- "$temp_file"
        if [[ "$attempt" == "1" ]]; then
            warn "下载失败或文件为空，正在重试：$target"
        fi
    done

    error "下载失败或文件为空：$target"
    exit 1
}

get_latest_openwrt_ver() {
    local latest_ver

    case "${openwrt_git}" in
    "https://github.com/openwrt/openwrt" | "https://github.com/openwrt/openwrt.git" | "git@github.com:openwrt/openwrt.git" | "ssh://git@github.com/openwrt/openwrt.git")
        if latest_ver="$(
            curl -fsSL "https://api.github.com/repos/openwrt/openwrt/releases/latest" |
                sed -nE 's/^[[:space:]]*"tag_name":[[:space:]]*"v?([0-9]+(\.[0-9]+){2})".*/\1/p' |
                head -n 1
        )" && [[ -n "${latest_ver}" ]]; then
            printf "%s\n" "${latest_ver}"
            return 0
        fi
        ;;
    esac

    # 对于其他 Git 仓库，或GitHub API 请求失败的情况，使用 git ls-remote 获取 tags 列表并解析版本号
    if latest_ver="$(
        git ls-remote --tags --refs "${openwrt_git}" 'refs/tags/v*' |
            awk '{sub(/^refs\/tags\/v/, "", $2); print $2}' |
            grep -E '^[0-9]+(\.[0-9]+){2}$' |
            sort -V |
            tail -n 1
    )" && [[ -n "${latest_ver}" ]]; then
        printf "%s\n" "${latest_ver}"
        return 0
    fi

    return 1
}

#### 默认配置信息
openwrt_git="https://github.com/openwrt/openwrt.git"
openwrt_ver="latest"
dev_flag=0

#### 解析参数（顺序无关）
positional=()
while [[ $# -gt 0 ]]; do
    case "$1" in
    -v | --version) # 例如: -v 23.05.3  或 --version 23.05.3
        [[ $# -ge 2 ]] || {
            error "参数 $1 缺少版本号" >&2
            exit 2
        }
        openwrt_ver="$2"
        shift 2
        ;;
    --version=*) # 例如: --version=23.05.3
        openwrt_ver="${1#*=}"
        shift
        ;;
    -d | --dev | -dev) # 开启 dev 标志（不带值）
        dev_flag=1
        shift
        ;;
    --no-dev) # 显式关闭（可选）
        dev_flag=0
        shift
        ;;
    --)
        shift
        break
        ;; # 终止选项
    -*)
        warn "未知选项，已忽略：$1"
        shift
        ;;
    *)
        positional+=("$1")
        shift
        ;; # 其他位置参数（如将来扩展）
    esac
done
# 如需保留剩余参数给后续命令：
# set -- "${positional[@]}" "$@"

#### 相关链接
if [[ -n "${openwrt_ver}" ]]; then
    openwrt_ver="${openwrt_ver#v}"
fi
if [[ (-z "${openwrt_ver}" || "${openwrt_ver}" == "latest") && "${dev_flag}" != "1" ]]; then
    if ! openwrt_ver="$(get_latest_openwrt_ver)"; then
        error "无法从 ${openwrt_git} 获取最新的 OpenWrt 版本"
        exit 1
    fi
fi

manifest_url="https://downloads.openwrt.org/releases/${openwrt_ver}/targets/x86/64/openwrt-${openwrt_ver}-x86-64.manifest"
if [[ "$dev_flag" == "1" ]]; then
    diffconfig_url="https://downloads.openwrt.org/snapshots/targets/x86/64/config.buildinfo"
else
    diffconfig_url="https://downloads.openwrt.org/releases/${openwrt_ver}/targets/x86/64/config.buildinfo"
fi

#### 相关目录
BASE_DIR="${HOME}/compile_openwrt"
COMPILE_DIR="${BASE_DIR}/compile"
OUTPUT_DIR="${BASE_DIR}/output"

#### 创建相关目录
if [ -n "${BASE_DIR:-}" ] && [ -d "${BASE_DIR}" ]; then
    warn "删除已有目录：${BASE_DIR}"
    rm -rf -- "${BASE_DIR}"
fi
mkdir -p "${BASE_DIR}" || {
    error "创建目录失败：${BASE_DIR}"
    exit 1
}
mkdir -p "${OUTPUT_DIR}" || {
    error "创建目录失败：${OUTPUT_DIR}"
    exit 1
}
# 创建临时目录并确保退出时清理
TMP_DIR=$(mktemp -d -p $BASE_DIR) || {
    error "创建临时目录失败"
    exit 1
}
trap 'rm -rf -- "$TMP_DIR"' EXIT

if [[ "${dev_flag}" == "1" ]]; then
    info "编译 OpenWrt 版本：main（snapshot）"
else
    info "编译 OpenWrt 版本：${openwrt_ver}"
fi

#### WSL 环境变量
if grep -qEi "(Microsoft|WSL)" /proc/version; then
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    warn "检测到在 WSL 下运行，已设置 PATH 环境变量"
fi

#### 获取系统版本
os_id=$(awk -F= '$1=="ID" {print $2}' /etc/os-release | tr -d '"')
os_version_id=$(awk -F= '$1=="VERSION_ID" {print $2}' /etc/os-release | tr -d '"')

#### Debian 环境变量
# if [[ "${os_id}" == "debian" ]]; then
#     export CFLAGS="${CFLAGS:-} -Wno-error=restrict -Wno-error=maybe-uninitialized"
#     export CXXFLAGS="${CXXFLAGS:-} -Wno-error=restrict -Wno-error=maybe-uninitialized"
#     warn "检测到在 Debian 下运行，已设置 CFLAGS 和 CXXFLAGS 环境变量"
# fi

#### 下载 OpenWrt 源码
info "正在下载 OpenWrt 源码"

git clone "${openwrt_git}" "${COMPILE_DIR}"
cd -- "${COMPILE_DIR}"

# 切换到指定版本
if [[ "$dev_flag" == "1" ]]; then
    info "正在切换到分支：main"
    if ! git checkout main; then
        error "版本切换失败，退出脚本"
        exit 1
    fi
else
    # info "正在切换到分支：openwrt-${openwrt_ver%.*}"
    # git checkout openwrt-${openwrt_ver%.*}
    info "正在切换到标签：v${openwrt_ver}"
    if ! git checkout "v${openwrt_ver}"; then
        error "版本切换失败，退出脚本"
        exit 1
    fi
fi

#### 添加自定义文件
info "正在添加自定义文件"
###### 添加 WIFI 相关脚本
mkdir -p files/etc
download_file files/etc/openwrt_TJDORMWIFI.sh https://raw.githubusercontent.com/dayepao/backup/refs/heads/main/sh/openwrt_TJDORMWIFI.sh
download_file files/etc/openwrt_wifi_init.sh https://raw.githubusercontent.com/dayepao/backup/refs/heads/main/sh/openwrt_wifi_init.sh
download_file files/etc/auto_channel_tplink.sh https://raw.githubusercontent.com/dayepao/backup/refs/heads/main/sh/auto_channel_tplink.sh
chmod 0755 files/etc/openwrt_TJDORMWIFI.sh
chmod 0755 files/etc/openwrt_wifi_init.sh
chmod 0755 files/etc/auto_channel_tplink.sh
###### 添加 OpenClash 规则数据库
mkdir -p files/etc/openclash
download_file files/etc/openclash/Country.mmdb https://github.com/alecthw/mmdb_china_ip_list/releases/latest/download/Country-lite.mmdb
download_file files/etc/openclash/GeoIP.dat https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat
download_file files/etc/openclash/GeoSite.dat https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat
download_file files/etc/openclash/ASN.mmdb https://github.com/xishang0128/geoip/releases/latest/download/GeoLite2-ASN.mmdb
###### 添加 OpenClash 内核
mkdir -p files/etc/openclash/core
mkdir -p "${TMP_DIR}/openclash_core"
download_file "${TMP_DIR}/openclash_core/clash-linux-amd64-v1.tar.gz" https://raw.githubusercontent.com/vernesong/OpenClash/core/master/meta/clash-linux-amd64-v1.tar.gz
tar -xzf "${TMP_DIR}/openclash_core/clash-linux-amd64-v1.tar.gz" -C "${TMP_DIR}/openclash_core"
if [[ -f "${TMP_DIR}/openclash_core/clash" && -s "${TMP_DIR}/openclash_core/clash" ]]; then
    cp -f "${TMP_DIR}/openclash_core/clash" files/etc/openclash/core/clash_meta
else
    error "解压后的 Clash 内核文件不存在或为空，退出脚本"
    exit 1
fi

#### 添加第三方软件包
info "正在添加第三方软件包"

# luci-app-turboacc
# curl -sSL https://raw.githubusercontent.com/chenmozhijin/turboacc/luci/add_turboacc.sh -o add_turboacc.sh && bash add_turboacc.sh --no-sfe

cd -- "${COMPILE_DIR}/package"

# luci-theme-argon
git clone --depth=1 https://github.com/jerrykuku/luci-theme-argon.git

# luci-app-passwall
git clone --depth=1 https://github.com/Openwrt-Passwall/openwrt-passwall.git

# luci-app-passwall-packages
git clone --depth=1 https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git

# luci-app-openclash
git clone --depth=1 --branch dev https://github.com/vernesong/OpenClash.git "${TMP_DIR}/openclash"
cp -r "${TMP_DIR}/openclash/luci-app-openclash" "${COMPILE_DIR}/package/luci-app-openclash"

cd -- "${COMPILE_DIR}"

#### 添加 feeds 源
# passwall
# echo "src-git passwall https://github.com/Openwrt-Passwall/openwrt-passwall.git;main" >>feeds.conf.default
# echo "src-git passwall_packages https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git;main" >>feeds.conf.default

#### 修补 feeds 源
# sed -i "s#\(src-git telephony https://git.openwrt.org/feed/telephony.git\)\^.*#\1^11e9c73bff6be34ff2fdcd4bc0e81a4723d78652#" feeds.conf.default

#### 将feeds源替换为GitHub镜像
sed -i -e 's|https://git.openwrt.org/feed/|https://github.com/openwrt/|g' \
    -e 's|https://git.openwrt.org/project/|https://github.com/openwrt/|g' \
    feeds.conf.default

#### 更新 feeds 软件包
info "正在更新 feeds 软件源"
./scripts/feeds clean

for attempt in 1 2; do
    if ./scripts/feeds update -a; then
        break
    fi
    if [[ "$attempt" == "2" ]]; then
        error "feeds 软件源更新失败，退出脚本"
        exit 1
    fi
    warn "feeds 软件源更新失败，正在重试"
done

if [ "$dev_flag" != "1" ]; then
    # 下载 ${TMP_DIR}/packages
    info "正在下载 packages 仓库到：${TMP_DIR}/packages"

    TMP_PKG_DIR="${TMP_DIR}/packages"
    if [[ -d "${TMP_PKG_DIR}" ]]; then
        warn "删除已有目录：${TMP_PKG_DIR}"
        rm -rf -- "${TMP_PKG_DIR}"
    fi

    for attempt in 1 2; do
        if git clone https://github.com/openwrt/packages "${TMP_PKG_DIR}"; then
            break
        fi
        if [[ "$attempt" == "2" ]]; then
            error "packages 仓库下载失败，退出脚本"
            exit 1
        fi
        warn "packages 仓库下载失败，正在重试"
        rm -rf -- "${TMP_PKG_DIR}"
    done

    # 进入临时 packages 目录
    cd -- "${TMP_PKG_DIR}"

    # 更新 golang 包
    TMP_SOURCE_DIR="${TMP_PKG_DIR}/lang/golang"
    TMP_TARGET_DIR="${COMPILE_DIR}/feeds/packages/lang/golang"
    info "正在切换到分支：master"
    if ! git checkout master; then
        error "版本切换失败，退出脚本"
        exit 1
    fi
    info "正在更新：${TMP_TARGET_DIR}"
    if [[ -d "${TMP_TARGET_DIR}" ]]; then
        warn "删除已有目录：${TMP_TARGET_DIR}"
        rm -rf -- "${TMP_TARGET_DIR}"
    fi
    cp -r "${TMP_SOURCE_DIR}" "${TMP_TARGET_DIR}"

    # 更新 rust 包
    TMP_SOURCE_DIR="${TMP_PKG_DIR}/lang/rust"
    TMP_TARGET_DIR="${COMPILE_DIR}/feeds/packages/lang/rust"
    info "正在切换到分支：master"
    if ! git checkout master; then
        error "版本切换失败，退出脚本"
        exit 1
    fi
    info "正在更新：${TMP_TARGET_DIR}"
    if [[ -d "${TMP_TARGET_DIR}" ]]; then
        warn "删除已有目录：${TMP_TARGET_DIR}"
        rm -rf -- "${TMP_TARGET_DIR}"
    fi
    cp -r "${TMP_SOURCE_DIR}" "${TMP_TARGET_DIR}"

    # 返回编译目录
    cd -- "${COMPILE_DIR}"
fi

# # 修复 rust 编译问题，禁用cillvm
# sed -i -E 's/(--set=llvm\.download-ci-llvm=)true/\1false/' feeds/packages/lang/rust/Makefile

# 重建 feeds 索引，确保替换后的包生效
info "正在重建 feeds 索引"
./scripts/feeds update -i -a

#### 安装 feeds 软件包
info "正在安装 feeds 软件包"
./scripts/feeds install -a

if [[ "$dev_flag" != "1" ]]; then
    #### 修正 vermagic
    info "正在修正 vermagic"
    curl -s "${manifest_url}" | grep "kernel" | awk -F "-" '
    {
        match($0, /[0-9a-f]{32,}/, hash);
        if (hash[0] != "") print hash[0];
    }' >.vermagic
    sed -i -e 's/^\(.\).*vermagic$/\1cp $(TOPDIR)\/.vermagic $(LINUX_DIR)\/.vermagic/' include/kernel-defaults.mk
    cat .vermagic
fi

#### 修改默认 IP 为 192.168.1.100
# sed -i 's/ipaddr:-"192.168.1.1"/ipaddr:-"192.168.1.100"/' package/base-files/files/bin/config_generate

#### 修改默认密码 openwrt/package/base-files/files/etc/shadow

#### 设置默认时区为 CST-8
# CONFIG_PACKAGE_zoneinfo-asia=y
#
sed -i "/set system.@system\[-1\].timezone=/c\		set system.@system[-1].timezone='CST-8'" package/base-files/files/bin/config_generate
sed -i "/set system.@system\[-1\].zonename=/d" package/base-files/files/bin/config_generate
sed -i "/set system.@system\[-1\].timezone='CST-8'/a\		set system.@system[-1].zonename='Asia/Shanghai'" package/base-files/files/bin/config_generate

#### 修改默认主题
# sed -i 's/luci-theme-bootstrap/luci-theme-argon/g' feeds/luci/collections/luci-light/Makefile

#### 下载 diffconfig
# ./scripts/diffconfig.sh > diffconfig
info "正在下载 diffconfig"

if [[ -f .config ]]; then
    warn "删除已有文件：.config"
    rm -f -- .config
fi
if [[ -f .config.old ]]; then
    warn "删除已有文件：.config.old"
    rm -f -- .config.old
fi

download_file .config "$diffconfig_url"

#### 修改 .config
info "正在修改 .config"

# skip kmod-pf-ring
# echo "CONFIG_PACKAGE_kmod-pf-ring=n" >>.config

# Target Images
echo "CONFIG_TARGET_KERNEL_PARTSIZE=512" >>.config
echo "CONFIG_TARGET_ROOTFS_PARTSIZE=1024" >>.config

# AX411 Driver
## Firmware -> iwlwifi-firmware-ax411
echo "CONFIG_PACKAGE_iwlwifi-firmware-ax411=y" >>.config
## Kernel modules -> Wireless Drivers -> kmod-iwlwifi
echo "CONFIG_PACKAGE_kmod-iwlwifi=y" >>.config

# RTL8922AE Driver
## Firmware -> rtl8922ae-firmware
echo "CONFIG_PACKAGE_rtl8922ae-firmware=y" >>.config
## Kernel modules -> Wireless Drivers -> kmod-rtw89-8922ae
echo "CONFIG_PACKAGE_kmod-rtw89-8922ae=y" >>.config

# MT7921U Driver
## Kernel modules -> Wireless Drivers -> kmod-mt7921u
echo "CONFIG_PACKAGE_kmod-mt7921u=y" >>.config

# Network -> WirelessAPD -> wpad
echo "CONFIG_PACKAGE_wpad-openssl=y" >>.config

# Base system -> dnsmasq-full
echo "CONFIG_PACKAGE_dnsmasq=m" >>.config
echo "CONFIG_PACKAGE_dnsmasq-full=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_dhcp=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_dhcpv6=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_dnssec=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_auth=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_ipset=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_nftset=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_conntrack=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_noid=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_broken_rtc=y" >>.config
echo "CONFIG_PACKAGE_dnsmasq_full_tftp=y" >>.config

# Utilities -> Virtualization -> qemu-ga
echo "CONFIG_PACKAGE_qemu-ga=y" >>.config

# Utilities -> Shells -> bash
echo "CONFIG_PACKAGE_bash=y" >>.config

# Luci -> Modules -> Translations -> zh_Hans
echo "CONFIG_LUCI_LANG_zh_Hans=y" >>.config

# Luci -> Themes -> luci-theme-argon
echo "CONFIG_PACKAGE_luci-theme-argon=y" >>.config

# Luci -> Applications -> luci-app-nft-qos
# echo "CONFIG_PACKAGE_luci-app-nft-qos=y" >>.config

# Luci -> Applications -> luci-app-passwall
echo "CONFIG_PACKAGE_luci-app-passwall=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_Iptables_Transparent_Proxy=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_Nftables_Transparent_Proxy=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Geoview=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_SmartDNS=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Haproxy=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Hysteria=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_NaiveProxy=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_Client=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_Server=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_ShadowsocksR_Libev_Client=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_ShadowsocksR_Libev_Server=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadow_TLS=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Simple_Obfs=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_SingBox=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_V2ray_Geodata=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_V2ray_Plugin=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Xray=y" >>.config
echo "CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Xray_Plugin=y" >>.config

# Luci -> Applications -> luci-app-openclash
echo "CONFIG_PACKAGE_luci-app-openclash=y" >>.config

# Luci -> Applications -> luci-app-ttyd
echo "CONFIG_PACKAGE_luci-app-ttyd=y" >>.config

# Luci -> Applications -> luci-app-turboacc
# echo "CONFIG_PACKAGE_luci-app-turboacc=y" >>.config
# echo "CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_OFFLOADING=y" >>.config
# echo "CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_BBR_CCA=y" >>.config
# echo "CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_NFT_FULLCONE=y" >>.config

# tailscale
# echo "CONFIG_PACKAGE_tailscale=y" >>.config

if [[ "$dev_flag" == "1" ]]; then
    # 编译相关组件
    echo "CONFIG_IMAGEOPT=y" >>.config
    echo "CONFIG_PACKAGE_cgi-io=y" >>.config
    echo "CONFIG_PACKAGE_libiwinfo=y" >>.config
    echo "CONFIG_PACKAGE_libiwinfo-data=y" >>.config
    echo "CONFIG_PACKAGE_liblucihttp=y" >>.config
    echo "CONFIG_PACKAGE_liblucihttp-ucode=y" >>.config
    echo "CONFIG_PACKAGE_luci=y" >>.config
    echo "CONFIG_PACKAGE_luci-app-firewall=y" >>.config
    echo "CONFIG_PACKAGE_luci-app-package-manager=y" >>.config
    echo "CONFIG_PACKAGE_luci-base=y" >>.config
    echo "CONFIG_PACKAGE_luci-light=y" >>.config
    echo "CONFIG_PACKAGE_luci-mod-admin-full=y" >>.config
    echo "CONFIG_PACKAGE_luci-mod-network=y" >>.config
    echo "CONFIG_PACKAGE_luci-mod-status=y" >>.config
    echo "CONFIG_PACKAGE_luci-mod-system=y" >>.config
    echo "CONFIG_PACKAGE_luci-proto-ipv6=y" >>.config
    echo "CONFIG_PACKAGE_luci-proto-ppp=y" >>.config
    echo "CONFIG_PACKAGE_luci-ssl=y" >>.config
    echo "CONFIG_PACKAGE_luci-theme-bootstrap=y" >>.config
    echo "CONFIG_PACKAGE_px5g-mbedtls=y" >>.config
    echo "CONFIG_PACKAGE_rpcd=y" >>.config
    echo "CONFIG_PACKAGE_rpcd-mod-file=y" >>.config
    echo "CONFIG_PACKAGE_rpcd-mod-iwinfo=y" >>.config
    echo "CONFIG_PACKAGE_rpcd-mod-luci=y" >>.config
    echo "CONFIG_PACKAGE_rpcd-mod-rrdns=y" >>.config
    echo "CONFIG_PACKAGE_rpcd-mod-ucode=y" >>.config
    echo "CONFIG_PACKAGE_ucode-mod-html=y" >>.config
    echo "CONFIG_PACKAGE_ucode-mod-math=y" >>.config
    echo "CONFIG_PACKAGE_uhttpd=y" >>.config
    echo "CONFIG_PACKAGE_uhttpd-mod-ubus=y" >>.config
fi

make defconfig
make defconfig

#### 编译
info "正在下载编译所需源码"
mkdir -p dl
download_args=(-j8)
for attempt in 1 2; do
    if make download "${download_args[@]}"; then
        download_status=0
    else
        download_status=$?
    fi
    output=$(find dl -type f -size -1024c -exec ls -l {} \;)
    if [[ $download_status -eq 0 && -z "$output" ]]; then
        break
    fi
    if [[ "$attempt" == "2" ]]; then
        error "源码下载检查未通过，退出脚本"
        exit 1
    fi
    warn "源码下载失败或发现小于 1 KiB 的文件，正在重试"
    find dl -type f -size -1024c -exec rm -f {} \;
    download_args=(-j8 V=s)
done

info "开始编译"
build_args=("-j$(nproc)")
for attempt in 1 2; do
    if make "${build_args[@]}"; then
        break
    fi
    if [[ "$attempt" == "2" ]]; then
        error "编译失败，退出脚本"
        exit 1
    fi
    warn "编译失败，正在使用单线程重试"
    build_args=(-j1 V=s)
done

rsync -a "${COMPILE_DIR}/bin/targets/x86/64/" "${OUTPUT_DIR}/"
info "编译成功，固件文件位于：${OUTPUT_DIR}"
