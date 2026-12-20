const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '../addons/vpn_ipcatcher.d/vpn_ipcatcher.asp'), 'utf8');
const scripts = [...source.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/gi)]
  .map(match => match[1].replace(/<%[\s\S]*?%>/g, '{}')).filter(Boolean);
const elements = new Map();
const element = id => {
  if (!elements.has(id)) elements.set(id, { innerHTML: '', textContent: '', value: '', querySelectorAll:()=>[], classList: { add() {}, remove() {} } });
  return elements.get(id);
};
const context = vm.createContext({
  window: { addEventListener() {} },
  document: { getElementById: element, querySelectorAll: () => [] },
  console,
  setTimeout,
  clearTimeout,
  TextEncoder,
  URL,
  fetch: () => { throw new Error('Unexpected network request'); }
});
for (const script of scripts) new vm.Script(script).runInContext(context);
for (const language of ['nl', 'en']) {
  context.vpnipcCurrentLanguage = language;
  context.dataCache = { waiting_text: 'Name: example_wait\nMembers:\n203.0.113.10 timeout 60 packets 0 bytes 0 comment "src=test;seen=20261007-120000"' };
  context.setTab('waiting');
  assert.match(element('liveOutput').innerHTML, /203\.0\.113\.10/);
  assert.equal(context.t('waiting'), language === 'nl' ? 'Wachtlijst' : 'Waiting');
  context.updateOverview({engine:'running',version:'2.9.1',vpn_connection:'ovpnc1',ipset_name:'Example',config:{}});
  assert.equal(element('addonVersion').textContent,'2.9.1');
  assert.equal(element('selectedVpn').textContent,'OpenVPN 1');
  context.updateOverview({engine:'running',vpn_connection:'wgc3',config:{}});
  assert.equal(element('selectedVpn').textContent,'WireGuard 3');
  for (const key of Object.keys(context.VPNIPC_I18N.nl)) assert.ok(context.VPNIPC_I18N.en[key], `Missing English key: ${key}`);
}
assert.equal(context.forceVpnHostname('https://EPG.Example.ORG:8080/guide.xml.gz?token=private'),'epg.example.org');
assert.equal(context.forceVpnHostname('EPG.Example.ORG'),'epg.example.org');
assert.equal(context.forceVpnHostname('https://user:secret@epg.example.org/guide.xml'),'');
assert.equal(context.forceVpnHostname('192.0.2.10'),'');
assert.equal(context.forceVpnHostname('ftp://epg.example.org/guide.xml'),'');
console.log('PASS: Always-VPN EPG URLs resolve to hostname without leaking credentials/tokens');
assert.equal(context.escapeHtml('<script>'), '&lt;script&gt;');
assert.doesNotMatch(element('liveOutput').innerHTML, /<script>/);
console.log('PASS: WebUI JavaScript, NL/EN key parity, waiting-list rendering and HTML escaping');
context.currentTab='flows';
const flows=context.parseFlows('Bytes Source Destination Port Cand Final Hint\n0004000000 192.0.2.10 203.0.113.1 443 no yes watch\n0001000000 192.0.2.11 203.0.113.2 80 yes no watch\n0002000000 192.0.2.10 203.0.113.3 443 no no excluded-range');
assert.equal(context.filterLiveRows(flows).length,3);
assert.equal(flows[0].route,'unknown');
const paths=context.parseFlows('000000123456 192.0.2.10 203.0.113.1 80 no yes final wan:eth5 tcp 4567\n000000111111 192.0.2.10 203.0.113.1 80 no yes final vpn:shared udp 4568');
assert.match(context.flowRouteCell(paths[0]),/WAN.*eth5/);
context.vpnipcCurrentLanguage='nl';
assert.match(context.flowRouteCell(paths[1]),/VPN.*gedeeld IP/);
context.vpnipcCurrentLanguage='en';
assert.match(context.flowRouteCell(paths[1]),/VPN.*shared IP/);
assert.match(context.flowPortCell(paths[0]),/TCP 80.*4567/);
element('flowRoute').value='vpn';
assert.equal(context.filterLiveRows(paths)[0].sport,'4568');
assert.equal(context.filterLiveRows(paths).length,1);
element('flowRoute').value='';
element('flowSource').value='192.0.2.10';
element('flowPort').value='443';
element('flowState').value='excluded';
assert.equal(context.filterLiveRows(flows).length,1);
element('liveSearch').value='203.0.113.1';
assert.equal(context.filterLiveRows(flows).length,0);
element('flowState').value='final';
assert.equal(context.filterLiveRows(flows).length,1);
context.currentTab='log';
element('liveSearch').value='error';
assert.equal(context.filterLiveRows([{msg:'ERROR example'},{msg:'OK'}]).length,1);
assert.equal(context.formatFlowBytes('0004000000'),'4 MB');
assert.equal(context.formatFlowBytes('0'),'0 B');
console.log('PASS: combined source/port/state/search filters, text views and readable byte counts');
context.PRESET_CATEGORIES=[{name:'Example',items:[{key:'test',label:'Test',domains:['one.example.invalid','two.example.invalid'],ips:[],nets:[]}]}];
element('cfg_EXCLUDE_DOMAINS').value='';element('cfg_EXCLUDE_IPS').value='';element('cfg_EXCLUDE_NETS').value='';
context.togglePresetPart({checked:true,getAttribute:k=>({'data-key':'test','data-kind':'domains','data-value':'one.example.invalid'})[k]});
assert.equal(element('cfg_EXCLUDE_DOMAINS').value,'one.example.invalid');
assert.equal(context.presetState(context.PRESET_CATEGORIES[0].items[0]),'PART');
context.togglePresetPart({checked:true,getAttribute:k=>({'data-key':'test','data-kind':'domains','data-value':'evil.invalid'})[k]});
assert.equal(element('cfg_EXCLUDE_DOMAINS').value,'one.example.invalid');
context.actionBusy=false;context.window.confirm=()=>false;
context.applyAction('install_update');
assert.equal(context.actionBusy,false);
console.log('PASS: individual preset selection, partial state, unknown-item rejection and cancelled update');
const devices=context.diagnosticDevices({maclist:['a','b','c'],a:{isOnline:'1',ip:'192.0.2.10',nickName:'Example TV'},b:{isOnline:'0',ip:'192.0.2.11',name:'Offline'},c:{isOnline:'1',ip:'192.0.2.10',name:'Duplicate'}});
assert.equal(devices.length,1);
assert.equal(devices[0].name,'Example TV');
assert.equal(context.diagnosticDevices({x:{isOnline:'1',ip:'999.0.2.10'}}).length,0);
console.log('PASS: ASUS online IPv4 devices, deduplication and invalid-address rejection');
context.diagnosticState='active';
element('diagnosticIp').value='192.0.2.10';
context.dataCache={diagnostic_target:'192.0.2.10',diagnostic_status:'active',last_update:'one',diagnostic_text:'tcp 192.0.2.10 203.0.113.1 8080 ESTABLISHED 1000'};
context.retainDiagnosticSnapshot();
context.retainDiagnosticSnapshot();
assert.equal(context.diagnosticHistory.length,1);
assert.match(context.diagnosticHistory[0].time,/^\d{4}-\d{2}-\d{2}T/);
context.dataCache.last_update='two';
context.dataCache.diagnostic_text='tcp 192.0.2.10 203.0.113.1 8080 ESTABLISHED 2000';
context.retainDiagnosticSnapshot();
assert.equal(context.diagnosticHistory.length,2);
context.diagnosticState='paused';
context.dataCache.last_update='three';
context.dataCache.diagnostic_text='tcp 192.0.2.10 203.0.113.1 8080 CLOSE 2000';
context.retainDiagnosticSnapshot();
assert.equal(context.diagnosticHistory.length,2);
context.diagnosticState='stopped';
context.currentTab='diagnostic';
context.renderLiveTab();
assert.match(element('liveOutput').innerHTML,/203\.0\.113\.1/);
assert.equal(context.diagnosticHistory.length,2);
console.log('PASS: diagnostic timestamped history, duplicate suppression, pause and retained stopped results');
context.diagnosticState='active';
context.dataCache.diagnostic_dns_text='1760000000.123456 192.0.2.10 stream.example.invalid 203.0.113.1\n1760000000.123456 192.0.2.11 other.example.invalid 203.0.113.2';
context.retainDiagnosticDns('192.0.2.10');
context.retainDiagnosticDns('192.0.2.10');
assert.equal(context.diagnosticHistory.length,3);
assert.equal(context.diagnosticHistory[2].domain,'stream.example.invalid');
assert.equal(context.diagnosticDomains['192.0.2.10|203.0.113.1'][0],'stream.example.invalid');
element('diagnosticMarker').value='<script>channel</script>';
context.addDiagnosticMarker();
assert.doesNotMatch(element('liveOutput').innerHTML,/<script>/);
assert.match(element('liveOutput').innerHTML,/&lt;script&gt;/);
console.log('PASS: device-specific DNS hints, deduplication and escaped channel markers');
const frozenScroll={scrollTop:250,scrollLeft:40};
element('liveOutput').querySelector=()=>frozenScroll;
element('liveKeepPosition').checked=false;
context.renderedLiveTab='diagnostic';
for(const state of ['paused','stopped','expired']){
  context.diagnosticState=state;
  context.renderLiveTab();
  assert.equal(frozenScroll.scrollTop,250);
  assert.equal(frozenScroll.scrollLeft,40);
}
console.log('PASS: paused/stopped/expired diagnostics retain scroll even with automatic following enabled');
assert.ok(context.compareLiveValues('2 KB','10 KB')<0);
assert.ok(context.compareLiveValues('203.0.113.2','203.0.113.10')<0);
assert.ok(context.compareLiveValues('900 B','1,2 KB')<0);
context.currentTab='resolved';context.sortLiveColumn(0);
assert.equal(context.liveSortStates.resolved.descending,false);
context.sortLiveColumn(0);
assert.equal(context.liveSortStates.resolved.descending,true);
assert.match(context.renderTable(['IP'],[context.td('203.0.113.2')]),/aria-sort="descending"/);
console.log('PASS: numeric byte/IP sorting, direction toggle and accessible column headers');
assert.equal(context.td(0),'<td>0</td>');
assert.match(context.td('31-12-2026',null,1798675200000),/data-sort="1798675200000"/);
assert.ok(context.compareLiveValues('1761868800000','1764547200000')<0);
console.log('PASS: zero counters and locale-independent chronological sort keys');

const chosenExcludes={EXCLUDE_DOMAINS:'dl.google.com play.googleapis.com',EXCLUDE_IPS:'192.0.2.8',EXCLUDE_NETS:'198.51.100.0/24'};
const payloadExcludes=Object.entries(chosenExcludes).map(([k,v])=>k+'='+v).join('\n')+'\n';
assert.equal(context.configExclusionsMatch(chosenExcludes,context.exclusionValuesFromPayload(payloadExcludes)),true);
assert.equal(context.configExclusionsMatch({...chosenExcludes,EXCLUDE_DOMAINS:'dl.google.com'},context.exclusionValuesFromPayload(payloadExcludes)),false);
console.log('PASS: persistent preset values confirmed');

// Confirm Google Play partial selection saves precisely one changed field.
const playPreset={key:'upd_google_play',label:'Google Play',domains:['dl.google.com','play.googleapis.com','android.clients.google.com','redirector.gvt1.com'],ips:[],nets:[]};
const defaultConfigEntries=Object.fromEntries(context.buildConfigPayload().trim().split('\n').map(x=>[x.split('=')[0],'']));
const partialConfig={...defaultConfigEntries,EXCLUDE_DOMAINS:'play.googleapis.com android.clients.google.com',EXCLUDE_IPS:'',EXCLUDE_NETS:'',SOURCE_IPS:'',STREAM_FLOW_TARGET:'final'};
context.dirty=false;
context.fillConfig(partialConfig,'revision-before');
context.PRESET_CATEGORIES=[{name:'OS / app updates',items:[playPreset]}];
assert.equal(context.presetState(playPreset),'PART');
context.togglePresetDirect({checked:true,getAttribute:k=>k==='data-key'?'upd_google_play':''});
assert.equal(context.presetState(playPreset),'ON');
const onlyChanged=context.buildConfigPayload();
const onlyLines=onlyChanged.trim().split('\n');
assert.equal(onlyLines.length,1);
assert.match(onlyLines[0],/^EXCLUDE_DOMAINS=/);
assert.equal(context.configExclusionsMatch({EXCLUDE_DOMAINS:element('cfg_EXCLUDE_DOMAINS').value},context.exclusionValuesFromPayload(onlyChanged)),true);
context.dirty=false;
context.fillConfig({...partialConfig,EXCLUDE_DOMAINS:element('cfg_EXCLUDE_DOMAINS').value},'revision-after');
assert.equal(context.presetState(playPreset),'ON');
assert.equal(context.buildConfigPayload(),'');
console.log('PASS: partial Google Play preset => fully saved, only one changed config field');

// 2.10.1: readable "how learned" and destination names.
context.vpnipcCurrentLanguage='nl';
context.sourceDevices=[{ip:'192.168.178.20',name:'Woonkamer IPTV-box'}];
assert.equal(context.describeOrigin('wromoted-after-idle'),'Na einde stream (wachtlijst)');
assert.match(context.describeOrigin('after-idle:flow-delta1640292b-total1670573876b-192.168.178.20-80'),/Woonkamer IPTV-box · poort 80 · 1,7 GB/);
assert.equal(context.describeOrigin('epg.example.org'),'Hostnaam: epg.example.org');
assert.equal(context.describeOrigin('http-location'),'HTTP-doorverwijzing naar IP');
context.dataCache={destination_names:{'151.101.193.140':{n:'fastly-edge.example.net',k:'ptr'}}};
assert.equal(context.destinationName('151.101.193.140'),'fastly-edge.example.net');
assert.match(context.destinationCell('151.101.193.140'),/fastly-edge\.example\.net/);
assert.equal(context.destinationCell('198.51.100.1'),'<td class="mono">198.51.100.1</td>');
element('liveSearch').value='';
context.dataCache.waiting_text='Name: x\nMembers:\n151.101.193.140 timeout 60 packets 0 bytes 0 comment "src=after-idle:unknown;seen=20261031-120000"';
context.setTab('waiting');
assert.match(element('liveOutput').innerHTML,/fastly-edge\.example\.net/);
assert.match(element('liveOutput').innerHTML,/Na einde stream/);
console.log('PASS: destination names and readable learning origin (incl. legacy "wromoted" comments)');
context.dataCache={};
context.learnedHostNames={};
context.rememberLearnedHosts('Members:\n54.72.210.11 timeout 11 packets 0 bytes 0 comment "src=vas.samsungapps.com;seen=20261031-014512"\n145.53.10.40 timeout 9 packets 0 bytes 0 comment "src=after-idle:unknown;seen=x"');
assert.equal(context.destinationName('54.72.210.11'),'vas.samsungapps.com');
assert.equal(context.destinationName('145.53.10.40'),'');
console.log('PASS: learned hostnames are shown as name even without router-provided names');
assert.equal(context.describeOrigin('after-idle:after-idle:after-idle:flow-delta1b-total109900000b-192.168.178.146-443').split('Na einde stream').length,2);
console.log('PASS: nested after-idle comments shown once');
