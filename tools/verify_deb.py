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
print('dylib cputype=%d cpusubtype=%d' % (cput, sub))
assert cput == 16777228, 'not arm64'
assert sub == 2, 'NOT thin arm64e - build config is wrong'

pl = d + '/var/jb/Library/MobileSubstrate/DynamicLibraries/AirPlayRemote.plist'
h = open(pl, 'rb').read(6)
print('plist header:', h)
assert h == b'bplist', 'plist must be binary (ElleKit skips XML)'

pay = d + '/var/jb/usr/share/airplayremote/AirPlayRemote.dylib'
raw2 = open(pay, 'rb').read()
cput2, sub2 = struct.unpack('<ii', raw2[4:12])
assert (cput2, sub2) == (16777228, 2), 'payload dylib wrong arch'
print('payload dylib ok')

print('OK: thin arm64e + binary plist')
