"""Split the FreePats V3 SoundFont between two samplers without changing any PCM."""
from hashlib import sha256
from pathlib import Path
from struct import pack, unpack_from, pack_into
from mmap import mmap, ACCESS_READ

source = Path('SoundFonts/Salamander.sf2')
digest = '712d0e681efbe5203a8014e9b3e84168f1908c82f2f6fb13bd2c77d6d72c70b7'


def chunk(tag, body):
    return pack('<4sI', tag, len(body)) + body


def split(data, lo, hi, name):
    pos = data.rfind(b'pdta') + 4
    tables = {}
    while pos < len(data):
        tag, length = unpack_from('<4sI', data, pos)
        tables[tag] = data[pos + 8:pos + 8 + length]
        pos += 8 + length

    samples = tables[b'shdr']
    start = unpack_from('<I', samples, lo * 46 + 20)[0]
    end = unpack_from('<I', samples, hi * 46 + 20)[0] if hi < 960 else (data.rfind(b'pdta')-100)//2
    audio = memoryview(data)[92+start*2:92+end*2]
    headers = bytearray(samples[lo*46:hi*46])
    for offset in range(0, len(headers), 46):
        for field in (20, 24, 28, 32):
            i = offset + field
            pack_into('<I', headers, i, unpack_from('<I', headers, i)[0]-start)
        i = offset+42
        pack_into('<H', headers, i, unpack_from('<H', headers, i)[0]-lo)
    tables[b'shdr'] = headers + samples[-46:]

    bags = bytearray(tables[b'ibag'][4*lo:4*(hi+1)])
    first = unpack_from('<H', bags)[0]
    last = unpack_from('<H', bags, len(bags)-4)[0]
    for i in range(0, len(bags), 4):
        pack_into('<H', bags, i, unpack_from('<H', bags, i)[0]-first)
    tables[b'ibag'] = bags
    gens = bytearray(tables[b'igen'][4*first:4*last])
    for i in range(0, len(gens), 4):
        op, value = unpack_from('<HH', gens, i)
        if op == 53:
            pack_into('<H', gens, i+2, value-lo)
    tables[b'igen'] = gens + bytes(4)
    tables[b'inst'] = tables[b'inst'][:-2] + pack('<H', hi-lo)
    tables[b'pgen'] = pack('<HBB',43,21 if lo==0 else 65,64 if lo==0 else 108) + tables[b'pgen'][4:]
    pdta = chunk(b'LIST', b'pdta' + b''.join(chunk(k,v) for k,v in tables.items()))
    header = data[8:72] + pack('<4sI8sI',b'LIST',len(audio)+12,b'sdtasmpl',len(audio))
    path = Path('.build') / ('Salamander-' + name + '.sf2')
    with path.with_suffix('.partial').open('wb') as output:
        output.write(pack('<4sI',b'RIFF',len(header)+len(audio)+len(pdta)))
        output.write(header)
        output.write(audio)
        output.write(pdta)
    path.with_suffix('.partial').replace(path)


with source.open('rb') as fp, mmap(fp.fileno(),0,access=ACCESS_READ) as bank:
    if sha256(bank).hexdigest() != digest:
        raise SystemExit('Expected the FreePats SalamanderGrandPiano-V3-20200602.sf2 file')
    split(bank,0,480,'Low')
    split(bank,480,960,'High')
