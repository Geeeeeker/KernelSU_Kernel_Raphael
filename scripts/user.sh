#!/usr/bin/env bash
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
cd "$KERNEL_DIR"

# ============================================================
# 3. 添加 rtl8188eus WiFi 驱动 (SimplyCEO 版本, 适配 6.12+)
# ============================================================
echo "[*] Integrating rtl8188eus driver from SimplyCEO..."

# 目标目录：内核源码树中的 drivers/rtl8188eus
RTL_DIR="drivers/rtl8188eus"
RTL_REPO="https://github.com/SimplyCEO/rtl8188eus.git"

# 移除旧的（可能由之前步骤残留的）目录，避免冲突
rm -rf "$RTL_DIR"

# 直接克隆到目标位置。SimplyCEO 的仓库根目录就是驱动内容。
# 使用 --depth 1 加速，--branch master 确保获取主分支。
git clone --depth 1 --branch master "$RTL_REPO" "$RTL_DIR"

# 验证关键文件是否存在
if [ ! -f "$RTL_DIR/Makefile" ] || [ ! -f "$RTL_DIR/Kconfig" ]; then
    echo "Error: rtl8188eus clone failed or repository structure unexpected."
    exit 1
fi
echo "[*] rtl8188eus cloned successfully into $RTL_DIR"

# 将驱动接入内核构建系统
# 1) 在 drivers/Makefile 中添加编译入口 (避免重复添加)
if ! grep -q 'obj-$(CONFIG_RTL8188EU) += rtl8188eus/' drivers/Makefile; then
    echo 'obj-$(CONFIG_RTL8188EU) += rtl8188eus/' >> drivers/Makefile
    echo "[*] Added rtl8188eus to drivers/Makefile"
else
    echo "[*] rtl8188eus already in drivers/Makefile"
fi

# 2) 在 drivers/Kconfig 中引入驱动的 Kconfig (避免重复添加)
if ! grep -q 'source "drivers/rtl8188eus/Kconfig"' drivers/Kconfig; then
    echo 'source "drivers/rtl8188eus/Kconfig"' >> drivers/Kconfig
    echo "[*] Added rtl8188eus Kconfig source to drivers/Kconfig"
else
    echo "[*] rtl8188eus Kconfig already sourced in drivers/Kconfig"
fi

# ------------------------------------------------------------
# 3.1 Kconfig 语法兼容性保险 (6.12 已移除 ---help---)
# ------------------------------------------------------------
# SimplyCEO 的 Kconfig 很可能已经使用现代的 `help` 语法，
# 但为应对历史版本或意外情况，保留此修复步骤。
if [ -f "$RTL_DIR/Kconfig" ]; then
    if grep -q -- '---help---' "$RTL_DIR/Kconfig"; then
        sed -i 's/---help---/help/g' "$RTL_DIR/Kconfig"
        echo "[*] Fixed legacy ---help--- syntax in rtl8188eus/Kconfig"
    fi
fi

# ------------------------------------------------------------
# 3.2 编译选项：抑制第三方驱动常见的严格警告
# ------------------------------------------------------------
# 即使 SimplyCEO 声称支持 6.12，但在 Clang + LTO + 严格 -Werror 下，
# 旧的第三方驱动仍可能触发 -Wparentheses-equality 等警告。
# 统一在子目录级别关闭，比逐个 patch 更稳妥。
if [ -f "$RTL_DIR/Makefile" ]; then
    if ! grep -q 'Wno-parentheses-equality' "$RTL_DIR/Makefile"; then
        cat >> "$RTL_DIR/Makefile" <<'EOF'

# Third-party rtl8188eus driver: silence strict Clang warnings under -Werror
subdir-ccflags-y += -Wno-parentheses-equality
subdir-ccflags-y += -Wno-error=parentheses-equality
EOF
        echo "[*] Appended warning suppression flags to rtl8188eus/Makefile"
    fi
fi

echo "[*] rtl8188eus integration complete."

# ============================================================
# 修复 arm64 pi 目录的 LTO / objcopy 冲突
# ============================================================
echo "[*] Fixing arm64 pi LTO/objcopy issues..."

PI_MAKEFILE="arch/arm64/kernel/pi/Makefile"

if [ -f "$PI_MAKEFILE" ]; then

    # --------------------------------------------------------
    # 1. 强制禁用 LTO（幂等，精确插入到第一个 KBUILD_CFLAGS 赋值之后）
    # --------------------------------------------------------
    if grep -q 'filter-out.*CC_FLAGS_LTO' "$PI_MAKEFILE"; then
        echo "[*] LTO disable rule already present in $PI_MAKEFILE"
    else
        echo "[*] Inserting LTO disable rule into $PI_MAKEFILE..."
        awk '
            /^KBUILD_CFLAGS[[:space:]]*:=/ && !done {
                print
                print ""
                print "# disable LTO (force ELF output for pi objects)"
                print "KBUILD_CFLAGS := $(filter-out $(CC_FLAGS_LTO), $(KBUILD_CFLAGS))"
                done=1
                next
            }
            { print }
        ' "$PI_MAKEFILE" > "${PI_MAKEFILE}.tmp" && mv "${PI_MAKEFILE}.tmp" "$PI_MAKEFILE"
        echo "[*] LTO disable rule inserted after first KBUILD_CFLAGS assignment."
    fi

    # --------------------------------------------------------
    # 2. 修复 objcopy 的 --target 回归（替换为 --output-target）
    # --------------------------------------------------------
    if grep -q -- '--target=' "$PI_MAKEFILE"; then
        sed -i 's/--target=/--output-target=/g' "$PI_MAKEFILE"
        echo "[*] Replaced --target with --output-target in $PI_MAKEFILE"
    fi

else
    echo "[!] Warning: $PI_MAKEFILE not found, skipping pi fixes."
fi

echo "[*] arm64 pi fixes complete."

# ============================================================
# 修复 SUSFS 在 6.12+ 内核上的编译错误
# ============================================================
echo "[*] Fixing SUSFS compilation issues for 6.12+..."

SUSFS_FILE="fs/susfs.c"
SUSFS_MAKEFILE="fs/Makefile"

# 1. 修复 vmalloc/vfree 未声明：添加 linux/vmalloc.h 头文件
if [ -f "$SUSFS_FILE" ]; then
    if ! grep -q '#include <linux/vmalloc.h>' "$SUSFS_FILE"; then
        # 在第一个 #include 之后插入
        sed -i '/^#include/a #include <linux/vmalloc.h>' "$SUSFS_FILE"
        echo "[*] Added #include <linux/vmalloc.h> to $SUSFS_FILE"
    fi
fi

# 2. 修复 -Wmissing-prototypes：为 susfs.o 关闭该警告
if [ -f "$SUSFS_MAKEFILE" ]; then
    if ! grep -q 'susfs.o.*missing-prototypes' "$SUSFS_MAKEFILE"; then
        # 在 Makefile 末尾追加针对 susfs.o 的编译选项
        echo 'CFLAGS_susfs.o += -Wno-missing-prototypes' >> "$SUSFS_MAKEFILE"
        echo "[*] Added -Wno-missing-prototypes for susfs.o in $SUSFS_MAKEFILE"
    fi
fi

echo "[*] SUSFS compilation fixes applied."
