#!/bin/bash
#
# OpenWrt DIY script part 2 (After Update feeds)
# v3（纯官方源码 v25.12.6，不编 dae）：
#   1. package/luci-app-sing-box  lauyv/luci-app-sing-box（含从官方 ipk 提取的 zashboard）
#   2. package/mesh11sd           immortalwrt/packages 的 mesh11sd（有线回程 mesh）
#   3. 把 filogic 默认 wpad 换成 wpad-mesh-mbedtls（802.11s 必需）
set -euo pipefail

LSB_VER="0.4.7"

msg() { echo -e "\033[36m[diy-part2] $*\033[0m"; }

msg "工作目录: $(pwd)"

################ 0. 仓库根的 package/ 拷进构建树 ################
# workflow 只把 files/ 与 .config 搬进 openwrt/，仓库自带的 package/ 不会自动进去
if [ -n "${GITHUB_WORKSPACE:-}" ] && [ -d "$GITHUB_WORKSPACE/package" ]; then
  msg "拷贝仓库根 package/ -> openwrt/package/"
  cp -a "$GITHUB_WORKSPACE/package/." package/
fi

################ 0.5 sing-box 配置 + 规则集（密码走 Secrets，不入库）################
msg "渲染 sing-box 配置"
[ -n "${AWS_HY2_PW:-}" ] || { echo "FATAL: secrets.AWS_HY2_PW 未设置"; exit 1; }
mkdir -p files/etc/sing-box/ruleset
sed -e "s|__AWS_PW__|${AWS_HY2_PW}|g" \
    -e "s|__CLASH_SECRET__|${CLASH_SECRET:-h3switch}|g" \
    "$GITHUB_WORKSPACE/singbox-config.json.tpl" > files/etc/sing-box/config.json
chmod 600 files/etc/sing-box/config.json
grep -q '__AWS_PW__' files/etc/sing-box/config.json && { echo "FATAL: 模板未被替换"; exit 1; }

msg "下载 geo rule-set（MetaCubeX meta-rules-dat @sing，jsdelivr）"
for n in geosite-cn:geo/geosite/cn.srs geoip-cn:geo/geoip/cn.srs \
         'geosite-geolocation-!cn:geo/geosite/geolocation-!cn.srs'; do
  tag=${n%%:*}; path=${n#*:}
  curl -4 -fsSL --retry 3 --retry-delay 2 -o "files/etc/sing-box/ruleset/$tag.srs" \
    "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/$path"
  [ -s "files/etc/sing-box/ruleset/$tag.srs" ] || { echo "FATAL: $tag.srs 下载失败"; exit 1; }
done

msg "预置广告规则集：oisd big + 国区 ads-cn（构建机 compile 成 .srs）"
SB_VER=1.13.21
curl -4 -fsSL --retry 3 -o /tmp/sb.tgz \
  "https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-linux-amd64.tar.gz"
rm -rf /tmp/sbx && mkdir -p /tmp/sbx
tar -xzf /tmp/sb.tgz -C /tmp/sbx
SB_BIN="/tmp/sbx/sing-box-${SB_VER}-linux-amd64/sing-box"
[ -x "$SB_BIN" ] || { echo "FATAL: sing-box amd64 解包失败"; ls -R /tmp/sbx | head; exit 1; }
curl -4 -fsSL --retry 3 --max-time 180 -o /tmp/oisd.raw https://big.oisd.nl/domainswild
grep -v '^#' /tmp/oisd.raw | sed 's/^\*\.//' | grep -E '^[A-Za-z0-9._-]+$' | sort -u > /tmp/oisd.doms
awk 'BEGIN{printf "{\"version\":3,\"rules\":[{\"domain_suffix\":["} {printf "%s\"%s\"", (NR>1?",":""), $0} END{printf "]}]}"}' /tmp/oisd.doms > /tmp/oisd-big.json
"$SB_BIN" rule-set compile /tmp/oisd-big.json -o files/etc/sing-box/ruleset/oisd-big.srs
"$SB_BIN" rule-set compile "$GITHUB_WORKSPACE/ads-cn.json" -o files/etc/sing-box/ruleset/ads-cn.srs
[ -s files/etc/sing-box/ruleset/oisd-big.srs ] || { echo "FATAL: oisd-big.srs 生成失败"; exit 1; }
[ -s files/etc/sing-box/ruleset/ads-cn.srs ] || { echo "FATAL: ads-cn.srs 生成失败"; exit 1; }
ls -l files/etc/sing-box/ruleset/
chmod 755 files/etc/rc.local 2>/dev/null || true
chmod 755 files/etc/uci-defaults/99-custom 2>/dev/null || true
chmod 755 files/etc/update-ruleset.sh 2>/dev/null || true

################ 0.8 修复 airoha PPE debugfs 编译错误（上游 6.18 的 bug）################
# 现象：Build Firmware 阶段
#   airoha_ppe_debugfs.c:172: error: implicit declaration of function 'airoha_ppe_flow_stats_available'
#   airoha_ppe_debugfs.c:234: error: conflicting types for 'airoha_ppe_flow_stats_available'
# 原因：该函数在文件后半段才定义，前面没有声明；gcc 14（C23 默认）把 implicit declaration 当硬错误。
# 解决：先 prepare 内核拿到打完补丁的源码，再补一行前向声明（比维护 patch 文件更抗上游改动）。
msg "预解压内核并修补 airoha PPE debugfs"
make -j"$(nproc)" target/linux/prepare >/dev/null 2>&1 || { echo "FATAL: kernel prepare 失败"; exit 1; }
DBGSRC=$(find build_dir -path '*linux-6.18*/drivers/net/ethernet/airoha/airoha_ppe_debugfs.c' 2>/dev/null | head -1)
[ -n "$DBGSRC" ] || { echo "FATAL: 找不到 airoha_ppe_debugfs.c"; exit 1; }
if ! grep -q 'airoha_ppe_flow_stats_available(struct airoha_ppe \*ppe);' "$DBGSRC"; then
  # 注意定义处是 `static bool`（234 行），前向声明必须带 static，否则 conflicting types
  sed -i '0,/#include "airoha_eth.h"/s//#include "airoha_eth.h"\n\nstatic bool airoha_ppe_flow_stats_available(struct airoha_ppe *ppe);/' "$DBGSRC"
fi
grep -n 'airoha_ppe_flow_stats_available' "$DBGSRC" | head -3
echo "  patched: $DBGSRC"

################ 1. luci-app-sing-box（lauyv）################
msg "拉取 lauyv/luci-app-sing-box v${LSB_VER}"
rm -rf /tmp/lsb package/luci-app-sing-box
git clone --depth 1 https://github.com/lauyv/luci-app-sing-box.git /tmp/lsb
cp -a /tmp/lsb package/luci-app-sing-box
rm -rf package/luci-app-sing-box/.git package/luci-app-sing-box/.github
# 25.12 官方源没有独立的 flock 包，脚本本身有 flock_missing 降级
sed -i 's# +flock##' package/luci-app-sing-box/Makefile
# 上游 Makefile 未定义版本号，显式补上
sed -i "1i PKG_VERSION:=${LSB_VER}" package/luci-app-sing-box/Makefile

msg "从官方 ipk 提取 zashboard 静态资源（仓库不存构建产物）"
rm -rf /tmp/lsbx && mkdir -p /tmp/lsbx
curl -fsSL --retry 3 --retry-delay 2 -o /tmp/lsb.ipk \
  "https://github.com/lauyv/luci-app-sing-box/releases/download/v${LSB_VER}/luci-app-sing-box_${LSB_VER}-r1_all.ipk"
ar p /tmp/lsb.ipk data.tar.gz | tar -xz -C /tmp/lsbx ./www/luci-static/sing-box
mkdir -p package/luci-app-sing-box/htdocs/luci-static
cp -a /tmp/lsbx/www/luci-static/sing-box package/luci-app-sing-box/htdocs/luci-static/
test -s package/luci-app-sing-box/htdocs/luci-static/sing-box/dashboard/index.html \
  || { echo "FATAL: dashboard index.html missing"; exit 1; }
du -sh package/luci-app-sing-box/htdocs

################ 2. 有线 mesh：mesh11sd + wpad-mesh ################
msg "vendor immortalwrt/packages 的 net/mesh11sd"
rm -rf /tmp/iwmm package/mesh11sd
git clone --depth 1 --filter=blob:none --sparse \
  https://github.com/immortalwrt/packages.git /tmp/iwmm
git -C /tmp/iwmm sparse-checkout set net/mesh11sd
cp -a /tmp/iwmm/net/mesh11sd package/mesh11sd
grep -nE 'PKG_VERSION:=|^include|DEPENDS' package/mesh11sd/Makefile | head -5

# filogic 的 DEFAULT_PACKAGES 写死 wpad-basic-mbedtls，802.11s 建不了 mesh 接口，
# 必须换成 wpad-mesh-mbedtls（不能只靠 .config 关，DEFAULT_PACKAGES 是强制的）
msg "替换 filogic 默认 wpad 为 wpad-mesh-mbedtls"
sed -i 's/wpad-basic-mbedtls/wpad-mesh-mbedtls/' target/linux/mediatek/filogic/target.mk
grep -n 'wpad' target/linux/mediatek/filogic/target.mk

msg "最终 package/ 目录："
ls -d package/luci-app-sing-box package/mesh11sd
