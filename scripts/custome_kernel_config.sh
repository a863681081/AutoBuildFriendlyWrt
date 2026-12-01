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
# 背景：build-kernel.sh 无条件 git clone lwfinger/rtw88 并用 6.1 内核编译，
#       但 rtw8723b.c 用了 6.7+ 才有的 FIELD_PREP_CONST，导致
#       error: implicit declaration of function 'FIELD_PREP_CONST'
# 做法：提前把 rtw88 克隆到 build-kernel.sh 期望的 out/rtw88 并修补源码，
#       这样 build-kernel.sh 里 `if [ ! -d rtw88 ]` 为假，直接用修好的树编译。
patch_rtw88_for_kernel_6_1() {
  local outdir f left=0
  outdir=$(readlink -f scripts/sd-fuse/out 2>/dev/null) || outdir=""
  [ -n "${outdir}" ] || outdir="scripts/sd-fuse/out"
  mkdir -p "${outdir}" || return 0

  if [ ! -d "${outdir}/rtw88" ]; then
    echo "[rtw88] 预置克隆 lwfinger/rtw88 ..."
    git clone --depth 1 -b master https://github.com/lwfinger/rtw88 "${outdir}/rtw88" \
      || { echo "[rtw88][WARN] 克隆失败，交回上游脚本处理"; return 0; }
  fi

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
  echo "[rtw88] 修补完成，rtw88 $(git -C "${outdir}/rtw88" rev-parse --short HEAD 2>/dev/null || echo '?')"
  return 0
}
patch_rtw88_for_kernel_6_1 || exit 1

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
