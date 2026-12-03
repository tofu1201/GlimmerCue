const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const html = fs.readFileSync(new URL('../Pad.html', `file://${__filename}`), 'utf8');
const controls = html.match(/  function controls\(\) \{[\s\S]*?(?=  function emptyFrame\()/)[0];
const command = html.match(/  async function command\([\s\S]*?(?=  function reveal\()/)[0];
const labels = html.match(/  const labels = [^\n]+/)[0];
const ids = [...html.matchAll(/\bid="([^"]+)"/g)].map(match => match[1]);

async function scenario(mic, throws = false) {
    const context = vm.createContext({ Date, console, ids, mic, throws });
    vm.runInContext(`
        const elements = Object.fromEntries(ids.map(id => [id, {dataset:{}, hidden:false, disabled:false, options:[{}], setAttribute(){}, getAttribute(){return ''}, toggleAttribute(){}}]));
        const el = id => elements[id];
        ${labels}
        let state = {mic, playback:'paused', musicPreference:'automatic'}, token = 'test', sending = false;
        let suspended=false, asleep=false, failures=0, lastStateAt=Date.now(), cooldownUntil=0;
        let showingDeck=true, editingOrder=false, obsLaunchUntil=0, navigationVersion=0, generation=0, commandSequence=0, activeDetail='';
        const actions=['mic'], deckActions=[], microphone=el('mic'), mixedPlayIcon='', document={hidden:false};
        const actionDone={}, reasons={}, requests=[], messages=[];
        const visible=(element,shown)=>element.hidden=!shown;
        const write=(element,text)=>element.textContent=text;
        const hasFreshState=()=>!failures && !suspended && !asleep && !document.hidden && Date.now()-lastStateAt<6500;
        function updateJumpButtons(){} function updateFavorites(){} function updateDetailButtons(){}
        function say(text){messages.push(text)} function schedule(){} function queueDetail(){}
        async function request(path, method, expected, controlState){
            requests.push({path,method,expected,controlState});
            if (throws) throw Error('network');
            return {code:200,data:{mic:'muted'}};
        }
        ${controls}
        ${command}
        controls();
        globalThis.execute=()=>command('mic');
        globalThis.inspect=()=>({disabled:el('mic').disabled,sending,requests,mic:state.mic,messages});
    `, context);
    await context.execute();
    return JSON.parse(JSON.stringify(context.inspect()));
}
(async () => {
    const unknown = await scenario('unknown');
    assert.equal(unknown.requests[0].path, '/action/mic-reconnect');
    assert.equal(unknown.requests[0].expected, '');
    assert.equal(unknown.mic, 'muted');
    assert.equal(unknown.disabled, false);
    const known = await scenario('live');
    assert.equal(known.requests[0].path, '/action/mic');
    assert.equal(known.requests[0].expected, 'live');
    for (const state of ['permission','offline']) assert.equal((await scenario(state)).requests.length, 0);
    const failed = await scenario('unknown', true);
    assert.equal(failed.sending, false);
    assert.equal(failed.disabled, false);
    console.log('iPad mute/reconnect, permission/offline gating and failed-request recovery tests passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
