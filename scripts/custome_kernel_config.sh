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
#       但上游 master 有三处不兼容 6.1：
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
#   修补 3（guard() 作用域锁宏，尚无 run 报错——预防性修复）
#     sdio.c 用了 3 处 guard(mutex) / guard(spinlock_irqsave)：
#       :869  rtw_sdio_write_port_8723bs
#       :1269 rtw_sdio_8723bs_stop_tx_queue
#       :1290 rtw_sdio_8723bs_wake_tx_queue
#     这些宏来自 include/linux/cleanup.h，该头文件 Linux v6.5 才引入，
#     v6.1 里根本不存在（main.h 也没有兜底定义），编译会报
#       implicit declaration of function 'guard' / 'CLASS'
#     为什么之前没暴露：Makefile 里 obj-m 顺序是 rtw_8723b(76) →
#     rtw_8723bs(80) → … → rtw_sdio(193)，run #6 停在 rtw8723bs.o，
#     rtw_sdio.o 从未被编译到。
#     处理：把 guard() 改写成显式 lock + goto 单一出口 + unlock，
#           语义与 guard 的 RAII 完全等价（释放动作提到函数尾部执行）。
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

  # ---------- 修补 3：guard() -> 显式 lock/unlock ----------
  # guard() 定义在 include/linux/cleanup.h（Linux 6.5+），6.1 完全没有。
  # 用 python 做「按函数定位 + 局部改写」，比 sed 处理多行更稳，也不会误伤
  # 函数里锁之前的 early return。
  if grep -rq '\bguard(' "${outdir}/rtw88"/*.c 2>/dev/null; then
    command -v python3 >/dev/null 2>&1 \
      || { echo "[rtw88][ERROR] 需要 python3 改写 guard()，但环境里没有"; return 1; }
    python3 - "${outdir}/rtw88" <<'PYEOF' || { echo "[rtw88][ERROR] 修补 3 失败"; return 1; }
import re
import sys
import glob
import os

root = sys.argv[1]


def extract(src, name):
    """定位 static 函数定义，返回到首个行首 '}' 为止的完整文本。"""
    m = re.search(r'(?m)^[A-Za-z_][^\n]*\b' + re.escape(name) + r'\s*\(', src)
    if not m:
        return None
    end = src.find('\n}\n', m.start())
    if end < 0:
        return None
    return m.start(), end + 3


def patch_mutex_fn(fn):
    marker = '\tguard(mutex)(&rtwsdio->tx_credit_lock);\n'
    if marker not in fn:
        return None
    head, tail = fn.split(marker, 1)
    head += '\tmutex_lock(&rtwsdio->tx_credit_lock);\n'
    if '\t\treturn ret;\n' not in tail or '\treturn 0;\n' not in tail:
        return None
    tail = tail.replace('\t\treturn ret;\n', '\t\tgoto out_unlock;\n')
    tail = tail.replace(
        '\treturn 0;\n',
        '\tret = 0;\n'
        '\n'
        'out_unlock:\n'
        '\tmutex_unlock(&rtwsdio->tx_credit_lock);\n'
        '\n'
        '\treturn ret;\n')
    return head + tail


def patch_spin_fn(fn, lock):
    marker = '\tguard(spinlock_irqsave)(%s);\n' % lock
    if marker not in fn:
        return None
    head, tail = fn.split(marker, 1)
    # 声明 flags：guard(spinlock_irqsave) 内部就是这样持有它的
    decl = '\tstruct rtw_sdio *rtwsdio = (struct rtw_sdio *)rtwdev->priv;\n'
    if decl not in head:
        return None
    head = head.replace(decl, decl + '\tunsigned long flags;\n', 1)
    head += '\tspin_lock_irqsave(%s, flags);\n' % lock
    if '\t\treturn;\n' not in tail or not tail.endswith('}\n'):
        return None
    tail = tail.replace('\t\treturn;\n', '\t\tgoto out_unlock;\n')
    body = tail[:-2]  # 去掉函数结尾的 '}\n'
    return (head + body +
            '\nout_unlock:\n'
            '\tspin_unlock_irqrestore(%s, flags);\n'
            '}\n' % lock)


TARGETS = [
    ('sdio.c', 'rtw_sdio_write_port_8723bs',
     lambda fn: patch_mutex_fn(fn)),
    ('sdio.c', 'rtw_sdio_8723bs_stop_tx_queue',
     lambda fn: patch_spin_fn(fn, '&rtwsdio->tx_queue[queue].lock')),
    ('sdio.c', 'rtw_sdio_8723bs_wake_tx_queue',
     lambda fn: patch_spin_fn(fn, '&rtwsdio->tx_queue[queue].lock')),
]

patched = 0
for fname, func, transform in TARGETS:
    path = os.path.join(root, fname)
    if not os.path.isfile(path):
        continue
    src = open(path, encoding='utf-8').read()
    span = extract(src, func)
    if span is None:
        continue
    start, end = span
    fn = src[start:end]
    if 'guard(' not in fn:
        continue
    new = transform(fn)
    if new is None:
        print('[rtw88][ERROR] %s 中 %s 的 guard() 形态与预期不符，未改写' % (fname, func))
        sys.exit(3)
    src = src[:start] + new + src[end:]
    open(path, 'w', encoding='utf-8').write(src)
    print('[rtw88] 已修补 %s:%s(): guard() -> 显式 lock/unlock' % (fname, func))
    patched += 1

print('[rtw88] 修补 3 改写 %d 个函数' % patched)
PYEOF
  else
    echo "[rtw88] 修补 3 跳过：rtw88 已无 guard()"
  fi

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
  if grep -rq '\bguard(' "${outdir}/rtw88"/*.c 2>/dev/null; then
    echo "[rtw88][ERROR] 仍有 guard() 未替换"
    grep -rn '\bguard(' "${outdir}/rtw88"/*.c 2>/dev/null | head -5
    return 1
  fi
  echo "[rtw88] 修补完成（sdio 修正 ${fixed} 个文件），rtw88 $(git -C "${outdir}/rtw88" rev-parse --short HEAD 2>/dev/null || echo '?')"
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
