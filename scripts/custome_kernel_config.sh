#!/bin/bash
# =====================================================================
# FriendlyWrt 内核参数自定义脚本
#
# 用法（在 GitHub Actions 中，project 目录下执行，位于编译内核之前）：
#   cd project && source ../scripts/custome_kernel_config.sh
#
# 按需编辑下方 CONFIGS 数组即可，例：
#   CONFIGS=(
#     "CONFIG_NET_ACT_CT=m"
#     "CONFIG_TCP_CONG_BBR=y"
#   )
# =====================================================================

CONFIGS=(
  # "CONFIG_NET_ACT_CT=m"
  # "CONFIG_NET_ACT_CTINFO=m"
)

# ===== rtw88 兼容补丁（自动注入，勿手改本段） =====
# 背景：build-kernel.sh 会无条件 git clone lwfinger/rtw88 并用 6.1 内核编译，
#       但上游 master 有两处不兼容 6.1：
#
#   修补 1（FIELD_PREP_CONST，run #2 报错）
#     rtw8723b.c 用了 Linux v6.7 才加入 include/linux/bitfield.h 的宏
#     FIELD_PREP_CONST，6.1 内核没有，报
#       error: implicit declaration of function 'FIELD_PREP_CONST'
#     处理：对没有自带兼容宏定义的文件，把 FIELD_PREP_CONST 换成 FIELD_PREP。
#     注意 rtw8703b.c 自带 `#define FIELD_PREP_CONST` 兜底，必须跳过不动。
#
#   修补 2（SDIO_*_REALTEK 未声明，run #6 报错）
#     rtw8723bs.c 写的是
#       #include <linux/mmc/sdio_ids.h>
#     但内核 sdio_ids.h 直到 v6.7 才加入 SDIO_VENDOR_ID_REALTEK 等宏，
#     6.1 里没有，报
#       error: 'SDIO_VENDOR_ID_REALTEK' undeclared
#     而 rtw88 仓库根目录自带 sdio_ids.h（含全部 REALTEK 宏）。
#     同目录其它 5 个 SDIO 驱动（rtw8723cs/rtw8723ds/rtw8821cs/rtw8822bs/
#     rtw8822cs）都正确写成 `#include "sdio_ids.h"`，只有 rtw8723bs.c 写错。
#     处理：改成仓库自带的相对 include。
#     <linux/mmc/sdio_func.h> 必须保留——SDIO_DEVICE() 宏在里面。
#
# 做法：提前把 rtw88 克隆到 build-kernel.sh 期望的 out/rtw88 并就地修补，
#       这样 build-kernel.sh 里 `if [ ! -d rtw88 ]` 为假，直接复用修好的树。
patch_rtw88_for_kernel_6_1() {
  local outdir f left=0 fixed=0
  outdir=$(readlink -f scripts/sd-fuse/out 2>/dev/null) || outdir=""
  [ -n "${outdir}" ] || outdir="scripts/sd-fuse/out"
  # manifest 的 <linkfile dest="out" src="out"/> 可能指向软链，
  # 直接 mkdir -p 会因 File exists 失败，所以先解析真身再建目录。
  mkdir -p "${outdir}" || return 0

  if [ ! -d "${outdir}/rtw88" ]; then
    echo "[rtw88] 预置克隆 lwfinger/rtw88 ..."
    git clone --depth 1 -b master https://github.com/lwfinger/rtw88 "${outdir}/rtw88" \
      || { echo "[rtw88][WARN] 克隆失败，交回上游脚本处理"; return 0; }
  fi

  # ---------- 修补 1：FIELD_PREP_CONST -> FIELD_PREP ----------
  for f in "${outdir}"/rtw88/*.c; do
    if [ ! -f "$f" ]; then
      continue
    fi
    # 已有自带兼容宏的文件不动，避免破坏其 #if 兜底逻辑
    if grep -q 'define FIELD_PREP_CONST' "$f"; then
      continue
    fi
    if ! grep -q 'FIELD_PREP_CONST' "$f"; then
      continue
    fi
    sed -i 's/\bFIELD_PREP_CONST\b/FIELD_PREP/g' "$f"
    echo "[rtw88] 已修补 $(basename "$f"): FIELD_PREP_CONST -> FIELD_PREP"
  done

  # ---------- 修补 2：SDIO_*_REALTEK 未声明 ----------
  for f in "${outdir}"/rtw88/*.c; do
    if [ ! -f "$f" ]; then
      continue
    fi
    # 只处理错误地 include 了内核 sdio_ids.h 的文件；
    # 仓库自带 sdio_ids.h 存在才修，否则不改（避免制造新的缺失）。
    if ! grep -q '^[[:space:]]*#[[:space:]]*include[[:space:]]*<linux/mmc/sdio_ids\.h>' "$f"; then
      continue
    fi
    if [ ! -f "${outdir}/rtw88/sdio_ids.h" ]; then
      echo "[rtw88][WARN] $(basename "$f") 需要 sdio_ids.h 但仓库无此文件，跳过"
      continue
    fi
    sed -i -E 's@^([[:space:]]*)#[[:space:]]*include[[:space:]]*<linux/mmc/sdio_ids\.h>.*@\1#include "sdio_ids.h"@' "$f"
    echo "[rtw88] 已修补 $(basename "$f"): <linux/mmc/sdio_ids.h> -> \"sdio_ids.h\""
    fixed=$((fixed + 1))
  done

  # ---------- 校验 ----------
  for f in "${outdir}"/rtw88/*.c; do
    if [ ! -f "$f" ]; then
      continue
    fi
    if grep -q 'define FIELD_PREP_CONST' "$f"; then
      continue
    fi
    cnt=$(grep -c 'FIELD_PREP_CONST' "$f" 2>/dev/null) || cnt=0
    cnt=${cnt:-0}
    left=$((left + cnt))
  done
  if [ "${left}" -ne 0 ]; then
    echo "[rtw88][ERROR] 仍有 ${left} 处 FIELD_PREP_CONST 未替换"
    return 1
  fi
  if grep -rq '<linux/mmc/sdio_ids\.h>' "${outdir}/rtw88"/*.c 2>/dev/null; then
    echo "[rtw88][ERROR] 仍有文件 include 内核 sdio_ids.h"
    return 1
  fi
  echo "[rtw88] 修补完成（sdio 修正 ${fixed} 个文件），rtw88 $(git -C "${outdir}/rtw88" rev-parse --short HEAD 2>/dev/null || echo '?')"
  return 0
}
patch_rtw88_for_kernel_6_1 || exit 1

# ===== 内核 cmdline 注入（NVMe APST / PCIe 省电 全关） =====
# 三个参数都不是 defconfig 的 CONFIG_*，而是内核启动命令行，只能写在 dts 的
# /chosen/bootargs 里。rk3568-nanopi5-rev01..rev07 全部 include 本 common 文件，
# 改一处即可覆盖 R5S / R5S LTS / R5S C1 / R5C 全部型号。
#
#   nvme_core.default_ps_max_latency_us=0
#     drivers/nvme/host/core.c 里是 module_param(default_ps_max_latency_us)，
#     默认 100000；设为 0 = 彻底禁用 NVMe APST，盘永不自休眠。
#     nvme 是内建（CONFIG_BLK_DEV_NVME=y），所以必须带 nvme_core. 前缀，
#     裸写 default_ps_max_latency_us=0 不会被识别。
#   pcie_aspm=off
#     drivers/pci/pcie/aspm.c __setup("pcie_aspm=")，关 PCIe 链路省电。
#   pcie_port_pm=off
#     drivers/pci/pci.c __setup("pcie_port_pm=")，关端口电源管理。
patch_kernel_cmdline() {
  local dts="kernel/arch/arm64/boot/dts/rockchip/rk3568-nanopi5-common.dtsi"
  local extra="nvme_core.default_ps_max_latency_us=0 pcie_aspm=off pcie_port_pm=off"

  if [ ! -f "${dts}" ]; then
    echo "[cmdline][ERROR] 找不到 ${dts}（kernel 是否已 repo sync？）"
    return 1
  fi

  if grep -q 'nvme_core\.default_ps_max_latency_us' "${dts}"; then
    echo "[cmdline] ${dts} 已含目标参数，跳过（幂等）"
    return 0
  fi

  if ! grep -q 'bootargs[[:space:]]*=[[:space:]]*"earlycon' "${dts}"; then
    echo "[cmdline][ERROR] ${dts} 中未找到预期的 bootargs 行，拒绝盲目修改"
    return 1
  fi

  sed -i "s@\(bootargs[[:space:]]*=[[:space:]]*\"earlycon[^\"]*coherent_pool=1m\)\"@\1 ${extra}\"@" "${dts}"

  if ! grep -q 'nvme_core\.default_ps_max_latency_us=0' "${dts}" \
     || ! grep -q 'pcie_aspm=off' "${dts}" \
     || ! grep -q 'pcie_port_pm=off' "${dts}"; then
    echo "[cmdline][ERROR] 注入后校验失败，当前内容："
    grep -n 'bootargs' "${dts}"
    return 1
  fi

  echo "[cmdline] 已注入 ${extra}"
  grep -n 'bootargs' "${dts}"
  return 0
}
patch_kernel_cmdline || exit 1

if [ ${#CONFIGS[@]} -eq 0 ]; then
  echo "[INFO] 未配置内核自定义参数，跳过（编辑 scripts/custome_kernel_config.sh 的 CONFIGS 数组启用）"
  return 0 2>/dev/null || exit 0
fi

source .current_config.mk
KCFG=kernel/arch/arm64/configs/$(awk '{print $1}' <<< "$TARGET_KERNEL_CONFIG")

for CFG in "${CONFIGS[@]}"; do
  KEY=${CFG%%=*}
  if grep -q "^#\?${KEY}=" "${KCFG}"; then
    sed -i "s@^#\?${KEY}=.*@${CFG}@g" "${KCFG}"
  else
    echo "$CFG" >> "${KCFG}"
  fi
done

echo "[INFO] 内核参数已写入 ${KCFG}: ${CONFIGS[*]}"
