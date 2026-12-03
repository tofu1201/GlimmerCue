(() => {
  'use strict';

  let cover, canvas, background, previousFocus, wake, layout, timer;
  let clock, clockTimer;
  let active = false, still = false;
  const motion = matchMedia('(prefers-reduced-motion: reduce)');
  const colors = ['#38ced6', '#ae89ec', '#ff7498', '#edae91', '#8aafff'];
  const labels = ['夜航', '音像', '青鳥', '電波', '映画', '流星', '旅館', '花店'];

  function randomSource(seed) {
    return () => { seed = (Math.imul(1664525, seed) + 1013904223) >>> 0; return seed / 4294967296; };
  }
  function polygon(c, points, fill) {
    c.beginPath(); c.moveTo(...points[0]);
    for (const p of points.slice(1)) c.lineTo(...p);
    c.closePath(); c.fillStyle = fill; c.fill();
  }
  function line(c, a, b, color, width = 1) {
    c.strokeStyle = color; c.lineWidth = width;
    c.beginPath(); c.moveTo(...a); c.lineTo(...b); c.stroke();
  }
  function glow(c, x, y, radius, color) {
    const g = c.createRadialGradient(x, y, 0, x, y, radius);
    g.addColorStop(0, color + '55'); g.addColorStop(.28, color + '1a'); g.addColorStop(1, color + '00');
    c.fillStyle = g; c.fillRect(x - radius, y - radius, radius * 2, radius * 2);
  }

  function build() {
    const bounds = cover.getBoundingClientRect();
    if (!bounds.width || !bounds.height) return;
    const scale = Math.min(devicePixelRatio || 1, 1080 / Math.max(bounds.width, bounds.height));
    const w = Math.max(2, Math.round(bounds.width * scale));
    const h = Math.max(2, Math.round(bounds.height * scale));
    if (layout && w === background.width && h === background.height) return;
    canvas.width = background.width = w;
    canvas.height = background.height = h;
    const c = background.getContext('2d', {alpha: false});
    const rnd = randomSource(13947);
    const f = Math.min(w * .8, h * 1.08), vx = w * .525, horizon = h * .49;
    const p = (x, y, z) => [vx + f * x / z, horizon + f * (2.2 - y) / z];
    layout = {w, h, f, vx, horizon, p};
    const sky = c.createLinearGradient(0, 0, 0, horizon);
    sky.addColorStop(0, '#11162d'); sky.addColorStop(.58, '#303150'); sky.addColorStop(1, '#a78096');
    c.fillStyle = sky; c.fillRect(0, 0, w, h);

    // Distant illuminated offices and rooftop antennas.
    for (let layer = 0; layer < 2; layer++) {
      for (let x = -20; x < w;) {
        const width = (7 + rnd() * 28) * h / 500;
        const height = (.045 + rnd() * .26 + layer * .025) * h;
        const top = horizon - height, paint = layer ? '#2c2b46' : '#48405c';
        c.fillStyle = paint; c.fillRect(x, top, width, height + 2);
        if (rnd() < .35) {
          c.fillRect(x + width * .35, top - 5, width * .32, 6);
          const antenna = 4 + rnd() * h * .04;
          line(c,[x + width * .5, top],[x + width * .5, top - antenna],paint);
          c.fillStyle = '#f29dac'; c.fillRect(x + width * .5, top - antenna, 1, 1);
        }
        for (let y = top + 4; y < horizon; y += 5) {
          for (let col = x + 3; col < x + width - 2; col += 4) {
            if (rnd() > .72) {
              c.fillStyle = rnd() > .74 ? '#b999a5' : '#59536b'; c.fillRect(col, y, 1.4, 1);
            }
          }
        }
        x += width + 1 + rnd() * 3;
      }
    }
    const ground = c.createLinearGradient(0,horizon,0,h);
    ground.addColorStop(0,'#a1859e'); ground.addColorStop(.16,'#453c56'); ground.addColorStop(.49,'#202b40'); ground.addColorStop(1,'#101827');
    c.fillStyle = ground; c.fillRect(0,horizon,w,h-horizon);
    for (const side of [-1,1]) {
      polygon(c,[p(side*4.35,0,1),p(side*7.5,0,1),p(side*7.5,0,150),p(side*4.35,0,150)],'#282534');
      line(c,p(side*4.35,0,1),p(side*4.35,0,150),'#687380',1.4);
      for (let z=3; z<80; z+=3.7) {
        line(c,p(side*4.4,0,z),p(side*7.5,0,z),'#101628',1);
      }
    }
    for (let z = 7; z < 100; z += 7) {
      polygon(c,[p(-.05,0,z),p(.05,0,z),p(.05,0,z+1.8),p(-.05,0,z+1.8)],'#aaa29d67');
    }
    for (let x=-3.8; x<4; x+=.8) {
      polygon(c,[p(x,0,6.2),p(x+.38,0,6.2),p(x+.38,0,7.1),p(x,0,7.1)],'#b7afbb50');
    }

    const buildings = [];
    for (const side of [-1,1]) {
      let index=0;
      for (let z=(side<0 ? 4.4 : 5.9); z<91;) {
        const length = 3.3 + rnd()*4.2, edge = 5.6 + rnd()*1.8;
        buildings.push({side,z,length,edge,high: 7+rnd()*9, color:colors[(index+(side>0?2:0))%colors.length],index});
        index++; z += length+.36;
      }
    }
    buildings.sort((a,b) => b.z-a.z);
    // Short interrupted light strokes reflected in wet asphalt.
    for (const b of buildings) {
      const start = p(b.side*(b.edge-.8),0,b.z+.4);
      const height = f*(3.3+rnd())/b.z, span=f*.72/b.z;
      for (let n=0;n<210;n++) {
        const t=rnd(), y=start[1]+height*t;
        const x=start[0]-b.side*span*t*.58+(rnd()-.5)*span*(.7+t);
        const len = .8+rnd()*span*(.12+t*.23);
        c.globalAlpha=(.06+.18*rnd())*(1-t*.55);
        line(c,[x-len,y],[x+len,y],b.color,.5+rnd()*1.1);
      }
    }
    c.globalAlpha=1;
    for (let i=0;i<1400;i++) {
      const t=rnd(), x=rnd()*w, y=horizon+t*(h-horizon);
      c.fillStyle = rnd()>.45 ? '#b4b8c527' : '#060b191f';
      c.fillRect(x,y,.6+rnd()*(1+t*5),.6);
    }

    for (const b of buildings) {
      const {side,z,length,edge,high,color,index}=b;
      const P=(out,y,depth) => p(side*out,y,depth);
      const face=(out,y0,y1,a,d,fill) => polygon(c,[P(out,y0,a),P(out,y0,d),P(out,y1,d),P(out,y1,a)],fill);
      const lit=side>0 ? '#232338' : '#222233', dark=side>0 ? '#10182a' : '#181a28';
      polygon(c,[P(edge,0,z),P(edge+7,0,z),P(edge+7,high,z),P(edge,high,z)],dark);
      face(edge,0,high,z,z+length,lit);
      for (let y=3.8; y<high; y+=1.55) {
        line(c,P(edge,y+.08,z),P(edge,y+.08,z+length),'#38364b',.8);
        for (let k=.30;k<length-.43;k+=1.12) {
          face(edge-.01,y,y+.76,z+k,z+k+.64,rnd()>.64 ? (rnd()>.50?'#7e7889':'#57667b') : '#101a28');
          line(c,P(edge-.02,y+.46,z+k),P(edge-.02,y+.46,z+k+.64),'#27283a',.75);
        }
      }
      for (let q=.22;q<length-.5;q+=1.2) {
        face(edge-.03,.14,2.02,z+q,z+q+.9, rnd()>.45 ? '#39404f':'#343040');
        line(c,P(edge-.04,1.93,z+q),P(edge-.04,1.93,z+q+.9),color+'a0',1.2);
      }
      face(edge-.18,2.15,2.5,z,z+length,'#171526');
      line(c,P(edge-.2,2.27,z),P(edge-.2,2.27,z+length),color,Math.max(.7,f/z*.022));
      // Projecting signs face traffic; retain legible lettering on the foreground signs.
      const signZ=z+.32, left=P(edge-1.23,5.85,signZ), right=P(edge-.17,2.58,signZ);
      const x=Math.min(left[0],right[0]), y=left[1], sw=Math.abs(left[0]-right[0]), sh=right[1]-y;
      if (sw>1 && x<w && x+sw>0) {
        line(c,P(edge,5.55,signZ),P(edge-1.28,5.55,signZ),'#131829',Math.max(1,sw*.055));
        glow(c,x+sw/2,y+sh*.45,sw*1.5,color);
        c.fillStyle='#19202b';c.fillRect(x,y,sw,sh);
        c.strokeStyle=color;c.lineWidth=Math.max(.6,sw*.035);c.strokeRect(x+1,y+1,Math.max(0,sw-2),Math.max(0,sh-2));
        c.fillStyle=color;c.fillRect(side<0?x+sw*.86:x+sw*.06,y+sh*.08,Math.max(.5,sw*.035),sh*.84);
        const letters=labels[(index+(side>0?3:0))%labels.length];
        c.textAlign='center';c.textBaseline='middle';c.fillStyle=color;
        c.font='600 '+Math.max(3,Math.floor(sw*.66))+'px "PingFang TC",sans-serif';
        c.shadowColor=color;c.shadowBlur=Math.min(4,sw*.09);
        c.fillText(letters[0],x+sw*.5,y+sh*.34);c.fillText(letters[1],x+sw*.5,y+sh*.62);
        c.shadowBlur=0;
      }
      line(c,P(edge,high,z),P(edge,high,z+length),'#646079',.7);
    }

    // Cable bundles cross above the roadway and converge on distant utility poles.
    for (const z of [13,22,36,58]) {
      const left=p(-5,6.25,z),right=p(5.1,6.0,z+1.8);
      line(c,p(5.1,0,z+1.8),p(5.1,6.65,z+1.8),'#252434',Math.max(.65,f/z*.045));
      for (let q=0;q<2;q++) {
        c.strokeStyle='#262437';c.lineWidth=Math.max(.5,f/z*.017);
        c.beginPath();c.moveTo(left[0],left[1]+q*2);
        c.quadraticCurveTo((left[0]+right[0])/2,(left[1]+right[1])/2+f*.61/z,right[0],right[1]+q*2);c.stroke();
      }
    }
    const mist=c.createRadialGradient(vx,horizon,0,vx,horizon,Math.min(w,h)*.19);
    mist.addColorStop(0,'#efc4df58');mist.addColorStop(1,'#cca1b900');
    c.fillStyle=mist;c.fillRect(0,0,w,h);
    const vignette=c.createRadialGradient(vx,h*.48,Math.min(w,h)*.29,vx,h*.48,Math.hypot(w,h)*.64);
    vignette.addColorStop(0,'#05091200');vignette.addColorStop(1,'#0306119c');
    c.fillStyle=vignette;c.fillRect(0,0,w,h);
  }

  function draw() {
    if (!active || document.hidden || !layout) return;
    const c=canvas.getContext('2d',{alpha:false}), {w,h,p,f}=layout;
    c.drawImage(background,0,0);
    const t=performance.now()/1000;
    // Two independent lanes, each with quiet intervals between passing vehicles.
    for (const [offset,direction] of [[0,1],[8,-1]]) {
      const travel=((t+offset)%22)/14;
      if (travel>1) continue;
      const z=direction>0 ? 10+78*(1-travel) : 9+82*travel;
      const center=p(direction*1.6,.40,z), spread=f*.70/z, color=direction>0?'#dce8ff':'#ff647c';
      const [x,y]=center;
      c.fillStyle='#1e2033';c.fillRect(x-spread,y-spread*.60,2*spread,spread*.70);
      for (const s of [-1,1]) {
        const lx=x+s*spread*.77;glow(c,lx,y,Math.max(2,spread*.49),color);
        line(c,[lx-spread*.17,y],[lx+spread*.17,y],color,Math.max(1,spread*.09));
        for (let k=1;k<5;k++) line(c,[lx-spread*.12,y+k*spread*.2],[lx+spread*.12,y+k*spread*.2],color+'44',.7);
      }
    }
    if (!still && !motion.matches) {
      c.strokeStyle='#b7baca32';c.lineWidth=.7;c.beginPath();
      for (let i=0;i<22;i++) {
        const x=((i*.618*w+t*10)%(w+15))-6,y=((i*.377*h+t*(35+i%5*7))%(h+20))-7;
        c.moveTo(x,y);c.lineTo(x-1.5,y+4+i%4);
      }
      c.stroke();
    }
  }
  function updateClock() {
    if (!active || document.hidden) return;
    const now = new Date();
    const hours = String(now.getHours()).padStart(2, '0');
    const minutes = String(now.getMinutes()).padStart(2, '0');
    const time = hours + ':' + minutes;
    if (clock.dateTime !== time) {
      clock.dateTime = time;
      clock.textContent = time;
    }
    clockTimer = setTimeout(updateClock, 60000 - (now.getSeconds() * 1000 + now.getMilliseconds()));
  }
  function resume() {
    clearInterval(timer);timer=undefined;
    clearTimeout(clockTimer);
    if (!active || document.hidden) return;
    updateClock();build();draw();
    if (!still && !motion.matches) timer=setInterval(draw,125);
  }
  function hide() {
    if (!active) return;
    active=false;clearInterval(timer);timer=undefined;wake=null;
    clearTimeout(clockTimer);
    cover.hidden=true;cover.style.display='none';
    if (previousFocus?.isConnected && document.hasFocus()) previousFocus.focus({preventScroll:true});
    previousFocus=null;
  }
  function show(onWake, staticScene = false) {
    const main=document.querySelector('main');
    if (!main) return;
    if (!cover) {
      cover=document.createElement('button');cover.type='button';cover.id='nightStreet';
      cover.setAttribute('aria-label','結束夜景，回到控制台');
      cover.style.cssText='position:fixed;inset:0;z-index:10000;display:block;width:100%;height:100%;min-height:0;padding:0;margin:0;border:0;border-radius:0;overflow:hidden;touch-action:manipulation;pointer-events:auto;background:#121629;transform:none;-webkit-tap-highlight-color:transparent;';
      canvas=document.createElement('canvas');canvas.setAttribute('aria-hidden','true');
      canvas.style.cssText='display:block;width:100%;height:100%;pointer-events:none;';
      clock=document.createElement('time');clock.id='nightClock';
      cover.setAttribute('aria-describedby',clock.id);
      cover.append(canvas,clock);main.append(cover);background=document.createElement('canvas');
      for (const name of ['pointerdown','pointerup','touchstart','touchend','mousedown','mouseup']) {
        cover.addEventListener(name,e=>e.stopPropagation());
      }
      const awaken=e=>{e.preventDefault();e.stopImmediatePropagation();if(!active)return;const callback=wake;hide();callback?.();};
      cover.addEventListener('click',awaken);
      // Keep focus here until the entire key gesture has finished.
      cover.addEventListener('keydown',e=>{e.preventDefault();e.stopPropagation();});
      cover.addEventListener('keyup',awaken);
      window.addEventListener('resize',resume);motion.addEventListener('change',resume);
      document.addEventListener('visibilitychange',resume);
    }
    wake=onWake;still=staticScene;
    if (active) return;
    previousFocus=document.activeElement;
    active=true;cover.hidden=false;cover.style.display='block';cover.focus({preventScroll:true});resume();
  }
  window.nightStreet={show,hide};
})();
