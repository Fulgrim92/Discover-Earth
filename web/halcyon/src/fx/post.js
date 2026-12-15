// fx/post.js: bloom chain (6 levels down, tent up), then tone map / grade / vignette / dither into the canvas.
import { G, shader, bgl, bindGroup, tex, pipeline, tsBoth, tsBegin, tsEnd, TS_BLOOM, TS_FINAL } from '../gpu.js';
import POST from '../wgsl/post.wgsl';

const NB = 6;
let pDown, pUp, pFinal, bl1, mod, lay, finalFmt = '';
const down = [], up = [], downBG = [], upBG = [], downDesc = [], upDesc = [];
let finalBG;
export const finalDesc = [null, null]; // [clear, load]

export function init(ctx) {
  bl1 = bgl('fsf', 'post1');
  mod = shader(POST, 'post');
  lay = [ctx.bgl0, bl1];
  finalFmt = G.canvasFormat;
  pDown = pipeline({ label: 'bloomDown', module: mod, fs: 'fsDown', layouts: lay, targets: [{ format: 'rgba16float' }] });
  pUp = pipeline({ label: 'bloomUp', module: mod, fs: 'fsUp', layouts: lay, targets: [{ format: 'rgba16float' }] });
  pFinal = pipeline({ label: 'final', module: mod, fs: 'fsFinal', layouts: lay, targets: [{ format: G.canvasFormat }] });
  finalDesc[0] = { colorAttachments: [{ view: null, loadOp: 'clear', storeOp: 'store', clearValue: { r: 0, g: 0, b: 0, a: 1 } }], timestampWrites: tsBoth(TS_FINAL) };
  finalDesc[1] = { colorAttachments: [{ view: null, loadOp: 'load', storeOp: 'store' }], timestampWrites: tsBoth(TS_FINAL) };
}

// the final pass's target format: the canvas, or an XR projection layer's (xr.js); rebuilt only when it changes
export function setFinalFormat(fmt) {
  if (fmt === finalFmt) return;
  finalFmt = fmt;
  pFinal = pipeline({ label: 'final ' + fmt, module: mod, fs: 'fsFinal', layouts: lay, targets: [{ format: fmt }] });
}

const owned = [];
export function bind(ctx, tg) {
  const U = GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING;
  let w = tg.w, h = tg.h;
  // the previous size's chain goes (a dynres step or resize rebinds; they used to stay allocated until GC)
  for (const t of owned) t.destroy();
  owned.length = 0;
  const T = (w, h, label) => { const x = tex(w, h, 'rgba16float', U, { label }); owned.push(x); return x.createView(); };
  for (let i = 0; i < NB; i++) {
    w = Math.max(1, w >> 1); h = Math.max(1, h >> 1);
    down[i] = T(w, h, 'bd' + i);
    up[i] = i < NB - 1 ? T(w, h, 'bu' + i) : down[i];
  }
  for (let i = 0; i < NB; i++) {
    const src = i === 0 ? tg.compV : down[i - 1];
    downBG[i] = bindGroup(bl1, [src, ctx.linear, tg.sceneV]);
    downDesc[i] = { colorAttachments: [{ view: down[i], loadOp: 'clear', storeOp: 'store', clearValue: { r: 0, g: 0, b: 0, a: 1 } }], timestampWrites: i === 0 ? tsBegin(TS_BLOOM) : undefined };
  }
  for (let i = NB - 2; i >= 0; i--) {
    upBG[i] = bindGroup(bl1, [up[i + 1], ctx.linear, down[i]]);
    upDesc[i] = { colorAttachments: [{ view: up[i], loadOp: 'clear', storeOp: 'store', clearValue: { r: 0, g: 0, b: 0, a: 1 } }], timestampWrites: i === 0 ? tsEnd(TS_BLOOM) : undefined };
  }
  finalBG = bindGroup(bl1, [tg.compV, ctx.linear, up[0]]);
}

export function draw(ctx, enc, view, canvasView, first) {
  for (let i = 0; i < NB; i++) {
    const p = enc.beginRenderPass(downDesc[i]);
    p.setPipeline(pDown); p.setBindGroup(0, view.bg0); p.setBindGroup(1, downBG[i]); p.draw(3); p.end();
  }
  for (let i = NB - 2; i >= 0; i--) {
    const p = enc.beginRenderPass(upDesc[i]);
    p.setPipeline(pUp); p.setBindGroup(0, view.bg0); p.setBindGroup(1, upBG[i]); p.draw(3); p.end();
  }
  const fd = finalDesc[first ? 0 : 1];
  fd.colorAttachments[0].view = canvasView;
  const p = enc.beginRenderPass(fd);
  p.setPipeline(pFinal); p.setBindGroup(0, view.bg0); p.setBindGroup(1, finalBG);
  p.setViewport(view.vx, view.vy, view.vw, view.vh, 0, 1);
  p.setScissorRect(view.vx, view.vy, view.vw, view.vh);
  p.draw(3); p.end();
}
