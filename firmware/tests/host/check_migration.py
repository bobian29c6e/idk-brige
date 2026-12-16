"""Exercise backup extraction, capacity failures, and a byte-for-byte round trip without USB."""
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import hashlib
import struct
import os

root = Path(__file__).resolve().parents[2]
sys.path.insert(0,str(root/'tools'))
import migrate_ota as m
from littlefs.errors import LittleFSError

rows = [(1,2,0x9000,0x6000,b'nvs'),(1,1,0xf000,4096,b'phy_init'),
        (0,0,0x10000,0x280000,b'factory'),(1,0x83,0x290000,0x160000,b'littlefs'),
        (1,3,0x3f0000,65536,b'coredump')]
table = b''.join(struct.pack('<HBBII16sI',0x50aa,*row,0) for row in rows)
table += b'\xeb\xeb'+b'\xff'*14+hashlib.md5(table).digest()
flash = bytearray(b'\xff'*m.FLASH)
flash[0x8000:0x8000+len(table)] = table
flash[0x10050:0x10070] = b'otakulink_bridge'.ljust(32,b'\0')
flash[0x9000:0xf000] = os.urandom(24576)
pets={'codex.gif':os.urandom(102400),'codex.spr':os.urandom(172816)}
flash[0x290000:m.END] = m.pack(pets,0x160000)
with TemporaryDirectory() as tmp:
    original=bytes(flash)
    images=m.prepare(original,Path(tmp))
    for offset,data in images.items():
        flash[offset:offset+len(data)]=data
    assert len(flash)==m.FLASH
    assert original[0x9000:0x10000]==flash[0x9000:0x10000]
    assert original[m.END:]==flash[m.END:]
    assert m.extract(flash[m.NEW_FS:m.END])==pets
    assert (Path(tmp)/'nvs.bin').read_bytes()==original[0x9000:0xf000]
    for data in (original[:-1],flash,bytes(m.FLASH)):
        try: m.prepare(data,Path(tmp))
        except ValueError: pass
        else: raise AssertionError('invalid backup accepted')
    try: m.pack({'codex.gif':bytes(524288),'codex.spr':bytes(288016)},m.END-m.NEW_FS)
    except LittleFSError: pass
    else: raise AssertionError('oversize accepted')
print('PASS 4 MiB simulated migration, preserved NVS/PHY, pet re-mount, invalid and oversize rejection')
