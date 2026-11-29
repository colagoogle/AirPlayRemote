#!/usr/bin/env python3
"""构建产物自检：必须是 thin arm64e + 二进制 plist，否则构建失败。"""
import glob
import struct
import subprocess
import tempfile

debs = glob.glob('AirPlayRemote_*_iphoneos-arm64e.deb')
assert debs, 'no deb found'
deb = debs[0]
print('checking', deb)

d = tempfile.mkdtemp()
subprocess.run(['dpkg-deb', '-x', deb, d], check=True)

p = d + '/var/jb/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.dylib'
raw = open(p, 'rb').read()
cput, sub = struct.unpack('<ii', raw[4:12])
# cpusubtype 高位 0x80000000 是 Mach-O 的 64 位平台标志，不是架构的一部分；
# macOS 工具链编出的 arm64e 是 0x80000002，掩掉后 = 2 = CPU_SUBTYPE_ARM64E
sub &= 0x00ffffff
print('dylib cputype=%d cpusubtype=%d (masked=%d)' % (cput, sub & 0x00ffffff, sub))
assert cput == 16777228, 'not arm64'
assert sub == 2, 'NOT thin arm64e - build config is wrong'

pl = d + '/var/jb/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.plist'
h = open(pl, 'rb').read(6)
print('plist header:', h)
assert h == b'bplist', 'plist must be binary (ElleKit skips XML)'

pay = d + '/var/jb/usr/share/airplayremote/AirPlayRemote.dylib'
raw2 = open(pay, 'rb').read()
cput2, sub2 = struct.unpack('<ii', raw2[4:12])
sub2 &= 0x00ffffff
assert cput2 == 16777228 and sub2 == 2, 'payload dylib wrong arch'
print('payload dylib ok')

print('OK: thin arm64e + binary plist')
