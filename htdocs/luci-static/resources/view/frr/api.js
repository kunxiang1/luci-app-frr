'use strict';
'require rpc';
'require ui';
'require uci';

// shared helpers for the FRR views (legacy LuCI JS >=21.x).
// rpcd file.exec signature is (command:String, params:Array) — NOT {cmd:[...]}.
// LuCI's require() instantiates the module's return value, so we must yield a
// Class subclass; the real payload is the L.frr side-effect below.
//
// 关于"谁负责落盘"——这是本文件最容易写错的地方：
//   LuCI 的 footer 有两个按钮：`保存`(handleSave) 只把改动**暂存**进 rpcd 会话，
//   `保存并应用`(handleSaveApply) 是 handleSave() 之后再调 ui.changes.apply()。
//   如果我们在 m.save 里自己调 uci.apply，就等于把 LuCI 的 apply 抢掉了：
//     · ui.changes.apply() 对着空 delta 请求 apply_rollback → 204 →
//       弹一句"没有待应用的更改"；
//     · 计数是在 Map.save() 的重新渲染里由 luci-loaded → changes.init() 采到的
//       （那一刻 delta 还没被提交），我们事后清了 delta 却没人去重置它，
//       右上角就永久挂着"未保存的配置 : 1"。
//   所以这里**绝不自己 apply**：落盘交给 LuCI，我们只等它的完成信号
//   （document 上的 uci-applied / uci-reverted），再去生成 /etc/frr/*。
var pendingSaveNotice = null;

L.frr = {
	// run generator/reloader (reads /etc/config/frr from disk — only correct
	// AFTER LuCI has applied the pending changes)
	apply: function() {
		return rpc.declare({
			object: 'file', method: 'exec',
			params: ['command', 'params'],
			expect: { '': {} }
		})('/usr/sbin/frr-uci-export', []).then(function(res) {
			if (res && res.code !== 0) {
				var out = ((res.stderr || res.stdout) || '').trim();
				// code 6 = rpcd PERMISSION_DENIED (ACL mismatch), no stderr at all
				throw new Error(_('frr-uci-export failed: %s').format(out || ('no output, rpcd code ' + res.code)));
			}
			return res;
		});
	},

	// vtysh one-liner -> stdout text. BusyBox has no `timeout` applet and vtysh
	// can block on stale sockets, so race against a 6s JS timer.
	vtysh: function(cmd) {
		var p = rpc.declare({
			object: 'file', method: 'exec',
			params: ['command', 'params'],
			expect: { '': {} }
		})('/usr/bin/vtysh', ['-c', cmd]).then(function(res) { return (res && res.stdout) || ''; });
		return Promise.race([p, new Promise(function(r) { window.setTimeout(r.bind(null, ''), 6000); })]);
	},

	// interface list from /sys/class/net (netifd RPC can hang; ls is bulletproof)
	ifaces: function() {
		var p = rpc.declare({
			object: 'file', method: 'exec',
			params: ['command', 'params'],
			expect: { '': {} }
		})('/bin/ls', ['/sys/class/net']).then(function(res) {
			return ((res && res.stdout) || '').split(/\s+/).filter(Boolean);
		});
		return Promise.race([p, new Promise(function(r) { window.setTimeout(r.bind(null, []), 6000); })]);
	},

	// one-shot status snapshot via frr-status (hard per-cmd timeout server-side,
	// so a hung vtysh can never wedge the single-threaded rpcd).
	// resolves to {ifaces:[], version:'', daemons:'', pids:[], route4:'', route6:''}
	// (+ timeout:true when the client-side race gave up)
	status: function() {
		var p = rpc.declare({
			object: 'file', method: 'exec',
			params: ['command', 'params'],
			expect: { '': {} }
		})('/usr/sbin/frr-status', []).then(function(res) {
			var txt = (res && res.stdout) || '';
			var sec = {};
			var cur = '_';
			txt.split(/\r?\n/).forEach(function(line) {
				var m = line.match(/^===([A-Z0-9]+)===$/);
				if (m) { cur = m[1].toLowerCase(); sec[cur] = ''; return; }
				sec[cur] = (sec[cur] || '') + line + '\n';
			});
			return {
				ifaces: (sec.ifaces || '').split(/\s+/).filter(Boolean),
				version: (sec.version || '').trim(),
				daemons: (sec.daemons || '').trim(),
				pids: (sec.pids || '').split(/\s+/).filter(Boolean),
				route4: sec.route4 || '',
				route6: sec.route6 || ''
			};
		});
		// 服务端最坏耗时 = 4 次 vtysh × 3-5s 硬超时(≈16s)。这里必须留足余量：
		// 上一版把兜底设成 12s，正好赶在服务端超时之前把**整块结果**丢掉，于是
		// 设计里"按 /var/run/frr/*.pid 判定运行状态"的兜底永远走不到，
		// 慢机上反而误报"未运行"。超时就如实报超时，不再伪造空快照。
		return Promise.race([p, new Promise(function(r) {
			window.setTimeout(function() {
				r({ ifaces: [], version: '', daemons: '', pids: [], route4: '', route6: '', timeout: true });
			}, 20000);
		})]);
	},

	// 当前会话里还没提交的改动（rpcd 侧），形状 {config: {...}}；两种包法都兜住
	changes: function() {
		return uci.changes().then(function(ch) {
			return (ch && ch.changes && typeof(ch.changes) === 'object') ? ch.changes : (ch || {});
		});
	},

	// UCI 已落盘 -> 生成 /etc/frr/* 并（有差异时）重启守护进程
	exportNow: function() {
		if (pendingSaveNotice !== null) {
			window.clearTimeout(pendingSaveNotice);
			pendingSaveNotice = null;
		}
		return L.frr.apply().then(function(r) {
			ui.addNotification(null, E('p', _('配置已写入 FRR 并重载。')), 'info');
			return r;
		}).catch(function(e) {
			ui.addNotification(null, E('p', e.message), 'error');
		});
	},

	// 「强制应用」走 apply_unchecked，LuCI 那侧既不派发 uci-applied、也不重置
	// "未保存的配置"计数（ui.js 只在 checked 分支里 setIndicator(0)），
	// 只能轮询等 delta 清空后自己把计数归零并导出（导出幂等，多跑一次无害）
	exportWhenApplied: function() {
		var tries = 0;
		var wait = function() {
			return L.frr.changes().then(function(ch) {
				if (!Object.keys(ch).length || ++tries > 20) return;
				return new Promise(function(resolve) {
					window.setTimeout(function() { resolve(wait()); }, 500);
				});
			});
		};
		return Promise.resolve(wait()).then(function() {
			if (ui.changes && typeof(ui.changes.setIndicator) === 'function')
				ui.changes.setIndicator(0);
			return L.frr.exportNow();
		});
	},

	// attach to a Map: 保存按钮只把改动交给 LuCI 暂存（**不 apply**），
	// 落盘由「保存并应用」完成，完成信号见 bindEvents()
	bindApply: function(m) {
		var origSave = m.save.bind(m);
		m.save = function(cb, silent) {
			return origSave(cb, silent).then(function() {
				// 若紧接着有 apply（保存并应用），uci-applied 会把这个提示撤掉；
				// 否则说明用户只按了「保存」——配置还在会话里，得提醒他一下。
				if (pendingSaveNotice !== null)
					window.clearTimeout(pendingSaveNotice);
				pendingSaveNotice = window.setTimeout(function() {
					pendingSaveNotice = null;
					ui.addNotification(null, E('p',
						_('配置已暂存但尚未写入 FRR：请点「保存并应用」。')), 'warning');
				}, 1500);
				return null;
			});
		};
	},

	// 订阅 LuCI 的应用完成事件（ui.changes.apply 内部是 fire-and-forget，
	// 包它拿不到完成时机；uci-applied 是唯一可靠的信号）
	bindEvents: function() {
		if (document.__frrEventsBound) return;
		document.__frrEventsBound = true;
		document.addEventListener('uci-applied', function() { L.frr.exportNow(); });
		// 回滚（没在窗口内确认）后配置回到旧值，重新导出让 /etc/frr 跟上
		document.addEventListener('uci-reverted', function() { L.frr.exportNow(); });

		var origApply = ui.changes && ui.changes.apply;
		if (typeof(origApply) === 'function') {
			ui.changes.apply = function(checked) {
				if (pendingSaveNotice !== null) {
					window.clearTimeout(pendingSaveNotice);
					pendingSaveNotice = null;
				}
				var res = origApply.apply(this, arguments);
				if (!checked) L.frr.exportWhenApplied();
				return res;
			};
		}
	}
};

return L.Class.extend({});
