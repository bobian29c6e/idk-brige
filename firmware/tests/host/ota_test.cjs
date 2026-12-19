const fs=require('fs'),assert=require('node:assert/strict'),vm=require('vm');
const {spawn}=require('child_process');
const html=fs.readFileSync('../mac-app/Sources/AIClockBridge/Resources/OTA.html','utf8');
const {srp,verify,sha,hex,authenticate,chunk,bytes}=vm.runInNewContext(
  html.split('<script>')[1].split('// UI')[0]+';({srp,verify,sha,hex,authenticate,chunk,bytes})',
  {crypto:require('node:crypto').webcrypto,Uint8Array,TextEncoder,TextDecoder,atob,btoa});
const esp=spawn(process.argv[2],[],{stdio:['pipe','pipe','inherit']});
const lines=require('readline').createInterface({input:esp.stdout})[Symbol.asyncIterator]();
async function call(action,body=new Uint8Array()){
  esp.stdin.write(action+' '+body.length+'\n');
  esp.stdin.write(body);
  return JSON.parse((await lines.next()).value);
}
async function ok(...args){
  const result=await call(...args);
  assert(!result.error,result.error);
  return result;
}
const id='98a316e3f7e8',raw=h=>new Uint8Array(Buffer.from(h,'hex'));
const tick=ms=>ok('tick',bytes(ms+'\0'));
async function pair(wrong=false){
  const p=await ok('pair');
  const client=await srp(id,wrong?'000000':String(p.screen),raw(p.salt),raw(p.B));
  if(wrong){assert((await call('pair',client.body)).error);return}
  const accepted=await ok('pair',client.body);
  assert.equal(accepted.proof,client.proof);
  return client.key;
}
async function test(){
  const image=new Uint8Array(fs.readFileSync(process.env.OTA_TEST_BIN || 'build-ota/otakulink_JC4827W543_v1.bin'));
  const device={capacity:1638400,model:'JC4827W543',layout:1,version:'0.9.0+0',build:0};
  const f=await verify(image,device);
  if(process.env.OTA_TEST_BIN)await verify(image,{...device,version:'1.0.0+1',build:1});
  if(process.env.OTA_BROWSER)return require('./ota_browser.cjs')({call,html,id,image,v:f.v,hex,sha});
  for(const i of [0,12,80,500,image.length-4096+812,image.length-1]){
    const copy=image.slice();copy[i]^=1;await assert.rejects(verify(copy,device));
  }
  for(const args of [{model:'other'},{layout:2},{capacity:1024},{version:f.v},{build:999999999}])
    await assert.rejects(verify(image,{...device,...args}));
  console.log('PASS signed image, corruption, model, layout, size and version');
  await ok('pair');assert.equal((await tick(120001)).screen,0);
  for(let i=0;i<5;i++)await pair(true);
  assert((await call('pair')).error);await tick(300001);
  const key=await pair();
  const clientID=(await sha(key)).slice(0,8);
  const second=(await sha(await pair())).slice(0,8);
  await pair();await pair();
  assert((await call('pair')).error);
  let nonce;
  const begin=async()=>{nonce=(await ok('challenge',clientID)).nonce};
  const sign=(action,b)=>authenticate(key,nonce,action,b);
  async function send(action,b){
    const result=await ok(action,await sign(action,b));nonce=result.nonce;return result;
  }
  await begin();await send('revoke',second);
  assert((await call('challenge',second)).error);
  console.log('PASS real IDF SRP6a proof, expiry, wrong code lockout, four clients, revoke');
  await begin();
  const lostAck=await sign('upload',chunk(f,0));
  const accepted=await ok('upload',lostAck);
  await tick(14370);
  const recovered=await ok('upload',lostAck);
  assert.equal(recovered.nonce,accepted.nonce);assert.equal(recovered.received,8192);
  await tick(1380);
  nonce=recovered.nonce;
  assert.equal((await send('upload',chunk(f,8192))).received,16384);
  assert.equal((await tick(15001)).state,'failed');
  await begin();
  for(let i=0;i<21;i++){
    await send('upload',chunk(f,i*8192));await tick(14000);
  }
  assert.equal((await tick(6001)).state,'failed');
  console.log('PASS lost ACK at 14.37s, next block at 15.75s, idle expiry');
  for(const ratio of [.01,.50,.99,1]){
    await begin();
    const end=Math.floor(image.length*ratio);
    for(let at=0;at<end;at+=8192){
      const payload=chunk(f,at).subarray(0,40+end-at);
      const replay=await sign('upload',payload);
      await send('upload',payload);
      if(at===0){
        assert((await call('challenge',clientID)).error);
        const again=await ok('upload',replay);
        assert.equal(again.nonce,nonce);assert.equal(again.received,8192);
        replay[75]^=1;
        assert((await call('upload',replay)).error);
      }
    }
    const result=await tick(15001);
    assert.equal(result.state,'failed');assert.equal(result.boots,0);
  }
  await begin();await send('upload',chunk(f,0));assert.equal((await send('cancel',bytes(''))).boots,0);
  await begin();await send('upload',chunk(f,0));await ok('move');
  const changed=await call('upload',await sign('upload',chunk(f,8192)));
  assert(changed.error && changed.state==='failed' && !changed.boots);
  await begin();await ok('invalid');
  for(let at=0;at<image.length;at+=8192){
    if(at+8192>=image.length)assert((await call('upload',await sign('upload',chunk(f,at)))).error);
    else await send('upload',chunk(f,at));
  }
  await ok('invalid');
  await begin();
  for(let at=0;at<image.length;at+=8192)assert.equal((await send('upload',chunk(f,at))).boots,0);
  assert.equal((await send('upload',chunk(f,image.length))).boots,1);
  console.log('PASS replay, competing challenge, interruption, verification failure, cancel, commit');
}
test().catch(e=>{console.error(e);process.exitCode=1}).finally(()=>esp.stdin.end());
