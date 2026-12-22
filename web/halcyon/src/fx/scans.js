// fx/scans.js: photo-scanned surface detail for the terrain (tools/scans.py packs it; the build embeds it): a
// 3-layer texture array, cliff / rock / turf, normal xy + relative brightness. Decoded once before terrain.init.
import { G } from '../gpu.js';
import cliff from '../scans/cliff.jpg';
import rock from '../scans/rock.jpg';
import turf from '../scans/turf.jpg';

const N = 1024, MIPS = 9;
export const scans = { view: null, sampler: null };

export async function init() {
  const d = G.device, U = GPUTextureUsage;
  const t = d.createTexture({ label: 'scans', size: [N, N, 3], format: 'rgba8unorm', mipLevelCount: MIPS,
    usage: U.TEXTURE_BINDING | U.COPY_DST | U.RENDER_ATTACHMENT });
  const raw = { colorSpaceConversion: 'none', premultiplyAlpha: 'none' }; // the channels are data, not colour
  await Promise.all([cliff, rock, turf].map(async (url, z) => {
    let bmp = await createImageBitmap(await (await fetch(url)).blob(), raw);
    for (let m = 0; m < MIPS; m++) {
      const s = N >> m;
      if (m) { const b = await createImageBitmap(bmp, { ...raw, resizeWidth: s, resizeHeight: s, resizeQuality: 'medium' }); bmp.close(); bmp = b; }
      d.queue.copyExternalImageToTexture({ source: bmp }, { texture: t, mipLevel: m, origin: [0, 0, z] }, [s, s]);
    }
    bmp.close();
  }));
  scans.view = t.createView({ dimension: '2d-array' });
  scans.sampler = d.createSampler({ magFilter: 'linear', minFilter: 'linear', mipmapFilter: 'linear', addressModeU: 'repeat', addressModeV: 'repeat' });
}
