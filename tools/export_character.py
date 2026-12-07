import json, struct, sys
import numpy as np
from scipy import ndimage

src, out = sys.argv[1], sys.argv[2]
f = open(src, 'rb'); f.read(12)
clen, _ = struct.unpack('<I4s', f.read(8)); j = json.loads(f.read(clen))
blen, _ = struct.unpack('<I4s', f.read(8)); blob = f.read(blen)
CT = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
NC = {'SCALAR': 1, 'VEC2': 2, 'VEC3': 3, 'VEC4': 4}

def acc(i):
    a = j['accessors'][i]; bv = j['bufferViews'][a['bufferView']]
    dt = np.dtype(CT[a['componentType']]); n = NC[a['type']]
    off = bv.get('byteOffset', 0) + a.get('byteOffset', 0)
    stride = bv.get('byteStride', dt.itemsize * n)
    raw = np.frombuffer(blob, np.uint8, count=stride * (a['count'] - 1) + dt.itemsize * n, offset=off)
    arr = np.lib.stride_tricks.as_strided(raw, shape=(a['count'], dt.itemsize * n), strides=(stride, 1)).copy().view(dt).reshape(a['count'], n)
    if a.get('normalized'):
        arr = arr.astype(np.float32) / np.iinfo(dt).max
    return arr

prims = []
for p in j['meshes'][0]['primitives']:
    P = acc(p['attributes']['POSITION']).astype(np.float32)
    N = acc(p['attributes']['NORMAL']).astype(np.float32)
    C = acc(p['attributes']['COLOR_0'])[:, :3].astype(np.float32) if 'COLOR_0' in p['attributes'] else None
    I = acc(p['indices']).astype(np.uint32).reshape(-1)
    m = j['materials'][p['material']]; pbr = m.get('pbrMetallicRoughness', {})
    prims.append(dict(P=P, N=N, C=C, I=I, name=m['name'], base=pbr.get('baseColorFactor', [1, 1, 1, 1])[:3],
                      rough=pbr.get('roughnessFactor', 1.0), metal=pbr.get('metallicFactor', 1.0)))
    print(m['name'], P.shape, I.shape[0] // 3, 'color' if C is not None else '-', pbr, None if C is None else (C.min(0), C.max(0), C.mean(0)))

# character space: feet centre at the origin, +Y up, face toward +Z
body = prims[0]['P']
eyes = np.concatenate([prims[1]['P'], prims[2]['P']])
c = (body.min(0) + body.max(0)) / 2
front = eyes.mean(0) - c; front[1] = 0; front /= np.linalg.norm(front)
yaw = np.arctan2(front[0], front[2])          # rotate by -yaw about Y so front -> +Z
cs, sn = np.cos(-yaw), np.sin(-yaw)
R = np.array([[cs, 0, sn], [0, 1, 0], [-sn, 0, cs]], np.float32)
t = np.array([c[0], body[:, 1].min(), c[2]], np.float32)
for p in prims:
    p['P'] = (p['P'] - t) @ R.T
    p['N'] = p['N'] @ R.T
allP = np.concatenate([p['P'] for p in prims])
print('bounds', allP.min(0), allP.max(0), 'eyes', ((eyes - t) @ R.T).mean(0))

# inscribed-sphere proxies for ambient occlusion: voxelise the body, distance transform, greedy packing
vox = 0.006
lo = allP.min(0) - 3 * vox
dims = np.ceil((allP.max(0) - lo) / vox).astype(int) + 3
grid = np.zeros(dims, bool)
for p in prims:
    tri = p['P'][p['I'].reshape(-1, 3)]
    # rasterise triangle surfaces by dense barycentric sampling
    e = np.linalg.norm(tri[:, 1] - tri[:, 0], axis=1).max()
    k = int(np.ceil(e / vox)) + 2
    u, v = np.meshgrid(np.linspace(0, 1, k), np.linspace(0, 1, k)); m = (u + v) <= 1; u, v = u[m], v[m]
    pts = (tri[:, None, 0] * (1 - u - v)[None, :, None] + tri[:, None, 1] * u[None, :, None] + tri[:, None, 2] * v[None, :, None]).reshape(-1, 3)
    idx = np.floor((pts - lo) / vox).astype(int)
    grid[idx[:, 0], idx[:, 1], idx[:, 2]] = True
solid = ndimage.binary_fill_holes(ndimage.binary_closing(grid, iterations=1))
dist = ndimage.distance_transform_edt(solid) * vox
spheres = []
d = dist.copy()
ii, jj, kk = np.indices(dims)
while len(spheres) < 20:
    a = np.unravel_index(np.argmax(d), d.shape); r = d[a]
    if r < 0.012: break
    cpos = lo + (np.array(a) + 0.5) * vox
    spheres.append((*cpos, r))
    d[((ii - a[0]) ** 2 + (jj - a[1]) ** 2 + (kk - a[2]) ** 2) * vox * vox < (r * 1.05) ** 2] = 0
print(len(spheres), 'proxy spheres'); [print(np.round(s, 3)) for s in spheres]
vol = solid.sum() * vox ** 3; cov = np.zeros(dims, bool)
for s in spheres:
    a = (np.array(s[:3]) - lo) / vox
    cov |= ((ii + .5 - a[0]) ** 2 + (jj + .5 - a[1]) ** 2 + (kk + .5 - a[2]) ** 2) * vox * vox < s[3] ** 2
print('volume covered by spheres: %.0f%%' % (100 * (cov & solid).sum() / solid.sum()))

for p in prims[1:]:
    # Only the body has real per-vertex colour; the other parts carry a constant filler attribute.
    if p['C'] is not None and p['C'].std() < 1e-4:
        if p['name'] == 'tunto_eye': p['base'] = [0.02, 0.02, 0.02]
        p['C'] = None
with open(out, 'wb') as o:
    o.write(struct.pack('<4sIII', b'CHAR', 1, len(prims), len(spheres)))
    for s in spheres: o.write(struct.pack('<4f', *s))
    for p in prims:
        n = len(p['P'])
        o.write(struct.pack('<II3fffI', n, len(p['I']), *p['base'], p['rough'], p['metal'], 1 if p['C'] is not None else 0))
        C = p['C'] if p['C'] is not None else np.ones((n, 3), np.float32)
        V = np.concatenate([p['P'], p['N'], np.zeros((n, 2), np.float32), C], 1).astype('<f4')
        o.write(V.tobytes()); o.write(p['I'].astype('<u4').tobytes())
import os; print('wrote', out, os.path.getsize(out))
np.savez('tunto_dbg.npz', P=allP, spheres=np.array(spheres))
