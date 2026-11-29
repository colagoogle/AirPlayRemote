#!/bin/bash
#
# 打 deb。比直接 make package 多做一件关键的事：
# 把 stage 里所有 XML plist 转成二进制。
#
# 为什么：theos 的 package.mk 本来会调 convert_xml_plist.sh 做这件事，
# 但那脚本依赖 plistutil（libplist），这台机器上缺库，它静默失败 ——
# 结果打出来的 AirPlayRemote.plist 一直是 XML 格式。
# 而 Cydia 上的 tweak 全是二进制 plist，roothide 的 ElleKit 对 XML
# 这一路支持很差，表现就是"文件都在、注入器也在、就是不加载"。
#
set -e
cd "$(dirname "$0")/.."

# THEOS 位置：Linux 本地在 /opt/theos-src；GitHub Actions macos runner
# 上由 workflow 装到 $HOME/theos 并通过环境变量传入。
export THEOS="${THEOS:-/opt/theos-src}"
export PATH="$THEOS/bin:$PATH"

VERSION=$(awk '/^Version:/{print $2}' layout/DEBIAN/control)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

echo "==> 编译 $VERSION"
make package FINALPACKAGE=1 >/tmp/arbuild.log 2>&1 || true

# rootless scheme 下 theos 的 stage 带 /var/jb 前缀；兼容两种布局
ROOT=.theos/_
[ -d .theos/_/var/jb ] && ROOT=.theos/_/var/jb

if [ ! -f "$ROOT/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.dylib" ]; then
    echo "编译失败："; tail -20 /tmp/arbuild.log
    exit 1
fi

mkdir -p "$STAGE/var/jb" "$STAGE/DEBIAN"
cp -a "$ROOT/Applications" "$ROOT/Library" "$STAGE/var/jb/"
# daemon 可执行文件（Theos 按 INSTALL_PATH=/usr/bin 放在这里）
if [ -d "$ROOT/usr" ]; then
    cp -a "$ROOT/usr" "$STAGE/var/jb/"
    chmod 755 "$STAGE/var/jb/usr/bin/airplayremoted" 2>/dev/null || true
else
    echo "缺少 $ROOT/usr —— daemon 没编出来"; exit 1
fi
# entitlements：postinst 会用 ldid 重新签一次 daemon，能补就补
mkdir -p "$STAGE/var/jb/usr/share/airplayremote"
cp entitlements-daemon.plist "$STAGE/var/jb/usr/share/airplayremote/"
chmod 644 "$STAGE/var/jb/usr/share/airplayremote/entitlements-daemon.plist"

# ── 载荷目录 ──────────────────────────────────────────────────────────────
#
# dylib 和 plist 除了放在标准位置，额外在 usr/share/airplayremote/ 放一份
# 唯一命名的副本。postinst 用它作"权威源"：
#
#   - 名字唯一，glob 一下就能找到，不会和旧版本残留搞混
#   - 不依赖 dpkg 到底把 ./var/jb/... 解到了哪一层
#     （roothide 各版本对 /var/jb 前缀的处理不一样，踩过三次坑）
#   - postinst 从这里单向复制到注入目录，源永远是本次的
#
PAYLOAD="$STAGE/var/jb/usr/share/airplayremote"
mkdir -p "$PAYLOAD"
cp "$ROOT/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.dylib" \
   "$PAYLOAD/AirPlayRemote.dylib"
cp "$ROOT/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.plist" \
   "$PAYLOAD/AirPlayRemote.plist"
printf '%s\n' "$VERSION" > "$PAYLOAD/AirPlayRemote.ver"

# 构建标记：把架构、版本、编译时间写清楚。
#
# 有了它，诊断页能直接显示"装的是哪一版、什么架构"，
# 不用再靠文件大小去猜（这一轮就因为文件名没标识清楚，
# 用户把旧包和新包搞混了）。
{
  echo "version=$VERSION"
  echo "arch=arm64e"
  echo "slices=1 (thin arm64e，macOS 工具链编译)"
  echo "built=$(date '+%Y-%m-%d %H:%M:%S')"
} > "$PAYLOAD/AirPlayRemote.build"

chmod 755 "$PAYLOAD/AirPlayRemote.dylib"
chmod 644 "$PAYLOAD/AirPlayRemote.plist" "$PAYLOAD/AirPlayRemote.ver" "$PAYLOAD/AirPlayRemote.build"

cp "$ROOT/DEBIAN/control" 2>/dev/null || cp .theos/_/DEBIAN/control .theos/_/DEBIAN/postinst "$STAGE/DEBIAN/"
cp layout/DEBIAN/postrm "$STAGE/DEBIAN/" 2>/dev/null || true

# 用源码里那份 plist（可能刚改过），再统一转二进制
cp AirPlayRemote.plist "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.plist"

echo "==> 转二进制 plist"
python3 - "$STAGE" <<'PY'
import os, sys, plistlib
root = sys.argv[1]
n = 0
for dirpath, _, files in os.walk(root):
    for f in files:
        if not f.endswith('.plist'):
            continue
        p = os.path.join(dirpath, f)
        raw = open(p, 'rb').read()
        if raw[:6] == b'bplist':
            continue
        try:
            obj = plistlib.loads(raw)
        except Exception as e:
            print('  解析失败，跳过:', p, e)
            continue
        with open(p, 'wb') as fh:
            plistlib.dump(obj, fh, fmt=plistlib.FMT_BINARY)
        n += 1
print('  转换', n, '个')
PY

chmod 755 "$STAGE/DEBIAN/postinst"
chmod 755 "$STAGE/DEBIAN/postrm" 2>/dev/null || true
chmod 755 "$STAGE/var/jb/Applications/AirPlayRemoteUI.app/AirPlayRemoteUI"

# dylib 必须是 0755！
#
# ElleKit（roothide 的注入器）在加载 tweak 前会检查执行位，
# 权限是 644 的 dylib 会被静默跳过 —— 表现就是
# "文件都在、加载器也在、加载标记永远是空的"。
# theos 打包出来的是 755，是这里 chmod 644 又给改回去的。
chmod 755 "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries/"*.dylib
chmod 644 "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries/"*.plist

# 文件名里写明 arm64e。
#
# 之前叫 _iphoneos-arm64.deb，用户一看名字就以为还是 arm64 版，
# 而且和上一版重名，浏览器/下载器会拿缓存里的旧文件。
OUT="${OUT_DIR:-/workspace}/AirPlayRemote_${VERSION}_iphoneos-arm64e.deb"
rm -f "$OUT"
dpkg-deb -Zxz --root-owner-group -b "$STAGE" "$OUT" >/dev/null

echo "==> 校验 plist 格式与权限"
python3 - "$OUT" <<'PY'
import sys, subprocess, tempfile, os, stat
deb = sys.argv[1]
d = tempfile.mkdtemp()
subprocess.run(['dpkg-deb', '-x', deb, d], check=True)
for dirpath, _, files in os.walk(d):
    for f in files:
        p = os.path.join(dirpath, f)
        mode = stat.S_IMODE(os.stat(p).st_mode)
        if f.endswith('.plist'):
            raw = open(p, 'rb').read(8)
            kind = 'binary' if raw[:6] == b'bplist' else 'XML  <<< ElleKit 可能不认'
            print('  %-24s %04o  %s' % (kind, mode, os.path.relpath(p, d)))
        elif f.endswith('.dylib'):
            notes = []
            if not (mode & 0o111):
                notes.append('✗ 没有执行位，ElleKit 会跳过')
            raw = open(p, 'rb').read(12)
            if raw[:4] == b'\xca\xfe\xba\xbe':
                notes.append('✗✗ fat 二进制！会崩 SpringBoard')
            else:
                import struct as _s
                _cput, _sub = _s.unpack('<ii', raw[4:12])
                _sub &= 0x00ffffff  # 掩掉 0x80000000 平台标志
                if _sub == 2:
                    notes.append('arm64e thin ✓')
                elif _sub == 0:
                    notes.append('✗✗ arm64 —— 注入器不会加载，必须 arm64e')
                else:
                    notes.append('cpusubtype=%d ?' % _sub)
            print('  %-24s %04o  %s%s' % ('dylib', mode, os.path.relpath(p, d),
                                           ('  ' + ' '.join(notes)) if notes else '  ✓'))
PY

ls -lh "$OUT"
