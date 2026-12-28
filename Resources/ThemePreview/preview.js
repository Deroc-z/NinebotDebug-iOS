// Loaded in a private WKContentWorld. Theme bytes are VM input, never script.
(() => {
  'use strict';
  const { NtmPackage, NtmVM, CanvasGfx, NTM } = window.NTMVM;
  let vm, controls, frame, previous, elapsed = 0;
  const screen = document.getElementById('screen');

  function crc32(data) {
    let n = -1;
    for (const byte of data) {
      n ^= byte;
      for (let i = 0; i < 8; i++) n = (n >>> 1) ^ ((n & 1) ? 0xedb88320 : 0);
    }
    return ~n >>> 0;
  }

  // R7 stores an indexed instrument face in two otherwise unused A8 sprites.
  // These are the 48 gear-dependent RGB entries from raw22/twin/tint.h,
  // ordered by the theme's gear register. Keep all other entries lossless.
  const tintSlots = [
    3, 23, 115, 123, 56, 54, 132, 134, 107, 136, 143, 128, 55, 49, 50, 129,
    38, 142, 120, 63, 61, 72, 116, 59, 65, 119, 84, 101, 2, 58, 42, 80,
    108, 52, 46, 114, 110, 68, 104, 85, 112, 122, 92, 75, 102, 70, 109, 88,
  ];
  const gearTints = [
    // P
    '05070c070a11090e170b111c0d15210f1827090d150b101a0d131f0f1724111a29131d2e0d131e0e1622101927121c2c' +
    '141f31162236111927121c2b141e2f16213417243819273d151f3016213418243819273c1b29401c2c441925391a273c' +
    '1b2a401d2c441e2e4820304b1d2b421e2d451f2f4820314c22334f23355321314b22334e233551243654253857263a5a',
    // A
    '04070b050c0f061113061617071b1b07201f080d1409121809171b0a1c1f0a20230b25260c131d0d18200d1c240d2127' +
    '0e252a0e2a2e101926101e2911222c11262f112a32112f35141f2f142332142734142b37142f3a14343c18253818293a' +
    '182d3d18313f1835411838441c2b411c2f431c33451b36471b3a491b3d4b20314a20354c1f384d1f3b4f1f3f511e4252',
    // E
    '04070b040d0e051211051714051c1706211a080d14081217081719091c1c09211f0926220c131d0c181f0c1d220c2124' +
    '0c26270c2b29101926101e2810222a10272c0f2b2e0f3030141f2f142431132832132c34133036123438182538182939' +
    '172d3b17313c16353e16393f1c2b411b2f421b33431a37441a3a45193e4620314a1f354b1f384b1e3c4c1d404d1c434e',
    // D
    '05070b090c100d101511141915191e191d23090d140d111911161d151a21191e261d222a0d131d111721151b25181f29' +
    '1c232d202731111926151d2a18212e1c24311f2835232c38151f2f1923331c26361f2a39232d3c2631401925381c283b' +
    '202c3e232f412632442935471d2b41202e442331472634492a374c2d3a4e21314a24344d27374f2a3a512d3c53303f56',
    // S
    '06060a0d060a14060a1b060b22060b2a070b0a0c13100c12170b121e0a11250a102c090f0e121c14111a1a1019210f17' +
    '270d152d0c131218251716221d142023131d29111a2f0f17161e2e1b1c2b2119272617232c141f31121c1a24371f2133' +
    '241e2e291b292e18253315201e2a4022263b2723352c1f2f301b2a351724223049262c432a273c2e2336331f2f371a28',
    // X1
    '04070c050a11060e1708111c0914210a1827080d1509101a0a131f0b16240c1a290d1d2e0c131e0d16220e19270f1c2c' +
    '0f1f31102236101927111c2b121e2f12213413243813263d141f3015213415243816263c162940172b4418253919273c' +
    '192940192c441a2e481a304b1c2b421c2d451d2f481d314c1d334f1d355320314b20334e203551203654203857203a5a',
    // X2
    '05070c090a110d0d17110f1c151221191527090d150d0f1a11121f1515241917291d1a2e0d131e111522151827181a2c' +
    '1c1c31201f36111927151b2b181d2f1c1f341f213823243d151f301921341c23381f253c2327402629441925391c273c' +
    '202840232a44262c48292d4b1d2b42202c45232e48262f4c2a314f2d325321314b24324e2733512a35542d365730375a',
    // C
    '04070c060c110810170a141c0b19210d1d27080d150a111a0c161f0d1a240f1e2910222e0c131e0e17220f1b27111f2c' +
    '122331142736101927121d2b13212f142434162838172c3d141f30162334172638182a3c192d401a314418253919283c' +
    '1a2c401b2f441c32481d354b1c2b421d2e451e31481f344c20374f203a5320314b21344e223751223a54233c57243f5a',
    // F
    '06060a0d060a14060a1b060b22060b2a070b0a0c13100c12170b121e0a11250a102c090f0e121c14111a1a1019210f17' +
    '270d152d0c131218251716221d142023131d29111a2f0f17161e2e1b1c2b2119272617232c141f31121c1a24371f2133' +
    '241e2e291b292e18253315201e2a4022263b2723352c1f2f301b2a351724223049262c432a273c2e2336331f2f371a28',
  ];

  function makeID6Dial(pkg, ctx) {
    const face = pkg.sprites[61], tail = pkg.sprites[62];
    if (pkg.sprites.length !== 63 || pkg.palette.length !== 109 ||
        face.fmt !== NTM.SPR_FMT_A8_RAW || face.w !== 854 || face.h !== 480 ||
        tail.fmt !== NTM.SPR_FMT_A8_RAW || tail.w !== 32 || tail.h !== 62 ||
        pkg.progs.get(NTM.PROG_COCKPIT)[1] !== 606 || pkg.progs.get(NTM.PROG_BOOT)?.[1] !== 748)
      throw new Error('BMW iD6 R7 底图格式异常');

    // The byte stream is a 256-entry BGRA palette, then 480 padded rows.
    const plane = new Uint8Array(1024 + 856 * 480);
    plane.set(face.mask.data);
    plane.set(tail.mask.data, face.mask.data.length);
    const palette = new Uint32Array(256);
    for (let i = 0; i < 256; i++)
      palette[i] = (plane[i * 4 + 2] << 16) | (plane[i * 4 + 1] << 8) | plane[i * 4];

    // Cache just the current gear's face. Replay the original live layers on top.
    const image = ctx.createImageData(854, 480);
    let cached = -1;
    return gear => {
      if (gear !== cached) {
        const colors = gearTints[gear] || gearTints[0];
        for (let i = 0; i < tintSlots.length; i++)
          palette[tintSlots[i]] = parseInt(colors.slice(i * 6, i * 6 + 6), 16);
        const rgba = image.data;
        let dest = 0;
        for (let y = 0; y < 480; y++) {
          const row = 1024 + y * 856;
          for (let x = 0; x < 854; x++) {
            const rgb = palette[plane[row + x]];
            rgba[dest++] = rgb >>> 16;
            rgba[dest++] = (rgb >>> 8) & 255;
            rgba[dest++] = rgb & 255;
            rgba[dest++] = 255;
          }
        }
        cached = gear;
      }
      ctx.putImageData(image, 0, 0);
    };
  }

  // Keep the dock order declared in the artwork. Some packages put music
  // first. If the labels cannot be recovered, use the ABI order.
  const canonical = [6, 7, 3, 4, 5, 9];
  function start(base64, state, sha256) {
    cancelAnimationFrame(frame);
    elapsed = 0;
    const raw = atob(base64);
    const bytes = Uint8Array.from(raw, c => c.charCodeAt(0));
    const header = new DataView(bytes.buffer, 0, 128);
    const word = offset => header.getUint32(offset, true);
    if (word(0) !== NTM.MAGIC || word(4) !== 0x10080 || word(8) !== bytes.length ||
        word(20) !== 854 + (480 << 16)) throw new Error('需要 854 × 480 的 NTM1 主题');
    const copy = bytes.slice(0, 128);
    copy.fill(0, 16, 20);
    if (crc32(copy) !== word(16) || crc32(bytes.subarray(128)) !== word(12))
      throw new Error('主题校验失败，请重新选择文件');
    const pkg = new NtmPackage(bytes);
    const has = id => pkg.progs.has(id) && pkg.progs.get(id)[1] > 0;
    if (!has(NTM.PROG_COCKPIT)) throw new Error('主题缺少主仪表程序');
    vm = new NtmVM(pkg, new CanvasGfx(screen));
    // Swift hashes the exact Data passed into this private WebKit world.
    if (bytes.length === 734208 && word(12) === 0x7b905d42 &&
        sha256 === '4423f51814ed35e168153b7ddaf696943da15788ed7dc702f45ec567e18dffcd')
      vm.drawID6Dial = makeID6Dial(pkg, vm.gfx.ctx);
    const layout = window.NTMVM.probeDockLayout(pkg);
    vm.dockOrder = layout.programs.length ? layout.programs : canonical;
    vm.pages = vm.dockOrder.filter(id => canonical.includes(id) && has(id) && (pkg.flags & (1 << (id - 1))));
    // Event slots are declared as static reads of EXT 292…296. Their
    // physical assignments vary with the receiver. Expose only the IDs used.
    const [first, length] = pkg.progs.get(NTM.PROG_COCKPIT);
    vm.eventIDs = [...new Set(pkg.code.slice(first, first + length)
      .filter(op => op[0] === 44 && (op[6] & 15) === 11 && op[2] >= 64)
      .map(op => (op[6] >>> 8) & 65535).filter(key => key >= 292 && key <= 296))].sort();
    vm.supportsPopup = !!(pkg.flags & NTM.FLAG_HAS_POPUP) && has(NTM.PROG_POPUP);
    vm.supportsVolume = !!(pkg.flags & NTM.FLAG_CUSTOM_VOLUME);
    update(state);
    // Report available previews. R7 gets its charging screen from the
    // instrument firmware, independently of the NTM program directory.
    return {pages: vm.pages, events: vm.eventIDs, popup: vm.supportsPopup, volume: vm.supportsVolume,
            topbar: !!(pkg.flags & NTM.FLAG_CUSTOM_TOPBAR), boot: !!(pkg.flags & NTM.FLAG_HAS_BOOT) && has(NTM.PROG_BOOT),
            charge: !!vm.drawID6Dial || (!!(pkg.flags & NTM.FLAG_HAS_CHARGE) && has(NTM.PROG_CHARGE))};
  }

  function draw(dt) {
    elapsed += dt;
    const {speed, battery, gear, charge, boot} = controls;
    if (vm.drawID6Dial && charge) {
      if (!vm.drawID6Charge) vm.drawID6Charge = window.makeID6Charge(vm.gfx.ctx, crc32);
      const minutes = controls.charge_rem_min === undefined
        ? Math.round((100 - battery) * 1.5) : controls.charge_rem_min;
      vm.drawID6Charge(Math.round(battery), minutes, Math.round(battery * .54));
      return;
    }
    const [id, raw, factor] = {
      P:[0,0,0], R:[3,3,.5], H:[0,0,0], A:[1,1,.25], E:[2,0,.55],
      C:[3,1,1], F:[4,2,1.35], D:[3,3,1], S:[4,4,1.35], X1:[5,5,1.1], X2:[6,6,1.25]
    }[gear];
    const watts = speed ? (300 + speed * 36 + speed * speed * .35) * factor + (id >= 5 ? 800 : 0) : 0;
    // R7 distinguishes C/F from D/S. Give the power gauge a fixed simulated
    // scale so that the needle can track changes in the simulated load.
    const id6 = vm.drawID6Dial ? {
      peak_pwr_w: 8000, trip_sec: 2546 + Math.floor(elapsed),
      gear_id: gear === 'C' ? 7 : gear === 'F' ? 8 : id
    } : null;
    // Paused slider changes get one frame. Both APPROACH channels can
    // traverse their full range in 100 ms. Keep the boot clock unchanged.
    if (id6 && !controls.playing && !vm.bootActive && boot === vm.lastBootRequest) dt = .1;
    const modal = !charge && vm.pages.includes(controls.page) ? controls.page : null;
    const dock = modal === null ? 2 : vm.dockOrder.indexOf(modal);
    const call = !charge && vm.supportsPopup && controls.call || 0;
    const alert = !charge && vm.supportsPopup && controls.alert;
    if (!controls.musicPaused) vm.musicElapsed = (vm.musicElapsed || 0) + dt;
    const position = (92 + (vm.musicElapsed || 0)) % 238;
    const keys = {};
    for (const key of vm.eventIDs) keys['key_event_' + key] = controls.keys?.[key - 292] || 0;
    const night = !!controls.night;
    const weather = controls.weather ?? 1;
    vm.naviActive = controls.guiding === false ? 0 : 1;
    vm.naviIcon = controls.turn ?? 1;
    vm.naviStepM = controls.distance ?? 350;
    vm.pushPowerSample(watts);
    if (charge) vm.bootActive = 0;
    vm.renderFrame({
      time_s: elapsed, speed, gear_id:id, gear_raw:raw, hill_hold:+(gear === 'H'),
      reverse_state:+(gear === 'R'), nitro_act:+(!!controls.nitro && id > 0 && gear !== 'R'), ready:+(id > 0),
      bat_pct:battery, range_km:battery * .54, power_w:Math.min(8000, watts),
      charging:+charge, charge_rem_min:charge ? (100 - battery) * 1.5 : -1,
      ind_ble_conn:1, ind_gps_bars:3, ind_weather_valid:+(weather > 0),
      hour:night ? 21 : 15, minute:7, beam_on:+night, ind_beam_mode:night ? 1 : 0,
      weather_type:weather, weather_flag:+!night, amb_temp:controls.temp ?? 18,
      msg_visible:controls.messages ? 9 : 0, msg_sel:controls.messageIndex || 0,
      music_prog:position, music_ratio:position / 238, music_play:+!controls.musicPaused,
      volume_pct:controls.volume ?? 55, volume_trig:controls.volumePulse || 0,
      volume_dir:+!!controls.louder, turn_l:+(controls.signal === 1),
      turn_r:+(controls.signal === 2), hazard:+(controls.signal === 3),
      popup_active:+!!(call || alert), popup_level:1, popup_src:call ? 6 : 4,
      popup_id:call ? 0 : 103, popup_title:call ? '蓝牙来电' : '胎压提示',
      popup_text:call ? '模拟联系人 来电' : '前轮胎压偏低，请停车检查',
      call_state:call, call_contact:call ? '模拟联系人' : '',
      call_elapsed_s:call === 2 ? Math.max(0, elapsed - vm.callStart) : 0,
      ...keys, ...id6
    }, dt, {bootRequest:boot, standby:charge, powerOn:!charge, modal, dock,
            pop:modal === null ? 0 : 1, setCat:controls.category || 0,
            setRow:controls.row || 0, setFocus:1, setEditPulse:controls.editPulse || 0});
  }

  function tick(now) {
    const dt = (now - previous) / 1000;
    if (dt >= .031) {
      previous = now;
      try { draw(Math.min(.05, dt)); }
      catch (_) {
        vm = null;
        document.body.textContent = '渲染中断，请关闭后重新选择主题。';
        return;
      }
    }
    frame = requestAnimationFrame(tick);
  }

  function update(state) {
    if (!vm) throw new Error('预览已中断');
    cancelAnimationFrame(frame);
    if (state.call === 2 && (vm.callStart === undefined || controls?.call !== 2)) vm.callStart = elapsed;
    controls = state;
    draw(1 / 30);
    previous = performance.now();
    // R7 charging only changes when the simulated readings change.
    if (state.playing && !(vm.drawID6Dial && state.charge)) frame = requestAnimationFrame(tick);
    return true;
  }

  window.preview = {start, update};
})();
