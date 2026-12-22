// fx/trees.js: the scanned trees the flora layers draw (tools/flora-bake packs them; the build embeds them). Twelve
// 512x512 pictures in two texture arrays (colour; normal xy + coverage): 0-3 leaf clusters, 4-5 whole broadleaf trees,
// 6-8 whole firs, 9-10 fir boughs, 11 bark. And per broadleaf tree its simplified wood and where its leaf clusters sit.
import { G, buffer } from '../gpu.js';
import col from '../scans/tree_col.webp';
import nor from '../scans/tree_nor.jpg';
import bin from '../scans/trees.bin';

const N = 512, TILES = 12, MIPS = 8;
// per tree: 456 wood corners as (position, normal), 90 clusters (centre, radius), 1 crown (middle, reach); florar.wgsl
const TREES = 3, WOOD = 456, CLUST = 90, STRIDE = WOOD * 2 + CLUST + 1;
export const trees = { col: null, nor: null, sampler: null, buf: null };

async function tiles(url, format, label) {
  const d = G.device, U = GPUTextureUsage, raw = { colorSpaceConversion: 'none', premultiplyAlpha: 'none' };
  const t = d.createTexture({ label, size: [N, N, TILES], format, mipLevelCount: MIPS, usage: U.TEXTURE_BINDING | U.COPY_DST | U.RENDER_ATTACHMENT });
  const all = await createImageBitmap(await (await fetch(url)).blob(), raw);
  for (let i = 0; i < TILES; i++) for (let m = 0; m < MIPS; m++) {
    const s = N >> m; // each level from the full tile (box-like 'high' filtering), cut out so no neighbour bleeds in
    const b = await createImageBitmap(all, 0, i * N, N, N, m ? { ...raw, resizeWidth: s, resizeHeight: s, resizeQuality: 'high' } : raw);
    d.queue.copyExternalImageToTexture({ source: b }, { texture: t, mipLevel: m, origin: [0, 0, i] }, [s, s]);
    b.close();
  }
  all.close();
  return t.createView({ dimension: '2d-array' });
}

export async function init() {
  [trees.col, trees.nor] = await Promise.all([tiles(col, 'rgba8unorm-srgb', 'tree colour'), tiles(nor, 'rgba8unorm', 'tree normals')]);
  trees.sampler = G.device.createSampler({ magFilter: 'linear', minFilter: 'linear', mipmapFilter: 'linear', maxAnisotropy: 4 });
  const v = new DataView(bin.buffer, bin.byteOffset, bin.byteLength), f = new Float32Array(TREES * STRIDE * 4);
  let o = 0;
  const mm = () => { const x = v.getInt16(o, true) / 1000; o += 2; return x; };
  for (let t = 0; t < TREES; t++) {
    const at = t * STRIDE * 4;
    for (let i = 0; i < WOOD; i++) {
      const k = at + i * 8;
      for (let c = 0; c < 3; c++) f[k + c] = mm();
      for (let c = 0; c < 3; c++) f[k + 4 + c] = v.getInt8(o++) / 127;
      o++;
    }
    const c0 = at + WOOD * 8, e = c0 + CLUST * 4;
    for (let i = 0; i < CLUST; i++) for (let c = 0; c < 4; c++) { f[c0 + i * 4 + c] = mm(); if (c < 3) f[e + c] += f[c0 + i * 4 + c] / CLUST; }
    for (let i = 0; i < CLUST; i++) f[e + 3] = Math.max(f[e + 3], Math.hypot(f[c0 + i * 4] - f[e], f[c0 + i * 4 + 1] - f[e + 1], f[c0 + i * 4 + 2] - f[e + 2]));
  }
  trees.buf = buffer(f.byteLength, GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST, 'trees');
  G.queue.writeBuffer(trees.buf, 0, f);
}
