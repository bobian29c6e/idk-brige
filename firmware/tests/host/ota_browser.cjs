// Optional Playwright acceptance: real page and real firmware commands. Simulate
// only status after reboot, secure local storage, and the HTTP transport.
const {chromium}=require('playwright'),http=require('node:http');
module.exports=async function({call,html,id,image,v,hex,sha}){
  const assert=require('node:assert/strict');
  let screen,secret='',committed=false,wrong=false,paired=0;
  const legacy=!!process.env.OTA_LEGACY;
  const blockSize=legacy?8192:16384;
  let delayedPacket, replayCount=0, checked=0;
  let largest=0,commits=0,inject=false,received=0,lost=false,busy=false,restarted=false,recovered=false;
  const server=http.createServer(async(req,res)=>{
    res.setHeader('Content-Security-Policy',"default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'");
    if(req.url==='/test/firmware'){res.end(Buffer.from(image));return}
    if(req.method==='GET'){res.setHeader('Content-Type','text/html;charset=utf-8');res.end(html);return}
    const parts=[];
    for await(const part of req)parts.push(part);
    const body=Buffer.concat(parts),action=req.url.split('/').pop();
    let data={};
    if(action==='key'){
      if(body.length)secret=body.length===32?hex(body):'';
      data.key=secret;
    }else if(action==='status'){
      if(delayedPacket && !recovered){
        checked++;
        if(checked===1){
          res.end(JSON.stringify({code:'transport',error:'状态回包丢失'}));
          return;
        }
      }
      const version=committed?v:'0.9.0+0';
      data={version,build:Number(version.split('+')[1]),model:'JC4827W543',layout:1,
        capacity:1638400,bridge_block_size:32768,retry_upload:!legacy,received,state:committed?'success':received?'receiving':'idle',clients:secret?[{id:hex(await sha(Buffer.from(secret,'hex'))).slice(0,16)}]:[]};
    }else{
      if(inject && action==='upload' && !busy && !legacy){
        busy=true;data={error:'设备忙',code:'busy'};
      }else if(delayedPacket && !recovered && action==='upload' && replayCount++<2){
        assert.deepEqual(body,delayedPacket);
        data={error:'工作任务仍在接收',code:'busy'};
      }else{
        data=await call(action,body);
        if(action==='cancel')received=0;
        if(action==='upload' && body.length>72 && !data.error){
          largest=Math.max(largest,body.length-72);
          assert(body.length<=(legacy?8192:32768)+72);
          const offset=body.readUInt32LE(32);
          if(lost && offset===0)restarted=true;
          if(lost && offset===blockSize)recovered=true;
          received=data.received;
          if(inject && !lost && offset===blockSize){
            lost=true;data={error:'丢失响应',code:'transport'};
            if(!legacy){
              delayedPacket=Buffer.from(body);
              await new Promise(resolve=>setTimeout(resolve,10484));
              await call('tick',Buffer.from('10484\0'));
            }
            if(legacy){await call('tick',Buffer.from('15001\0'));received=0}
          }
        }
      }
      if(data.screen){screen=data.screen;paired++}
      delete data.screen;
      if(data.boots){
        committed=true;
        if(action==='upload' && body.length===72){
          commits++;
          data={code:'transport',error:'模拟最后一次响应丢失'};
        }
      }
    }
    res.end(JSON.stringify({...data,device_id:wrong?'000000000000':id}));
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  let browser;
  try {
    browser=await chromium.launch({channel:'chrome',headless:true});
    const page=await browser.newPage({viewport:{width:480,height:720}});
    page.setDefaultTimeout(35000);
    page.on('dialog',d=>d.accept(String(screen)));
    page.on('pageerror',e=>console.error(e));
    const url='http://127.0.0.1:'+server.address().port+'/test/#'+id+',192.168.31.168';
    await page.goto(url);
    const output=page.locator('output');
    const wait=async text=>{try{await page.waitForFunction(t=>document.querySelector('output').textContent.includes(t),text)}catch(e){console.error(await output.textContent());throw e}};
    const choose=buf=>page.locator('#file').setInputFiles({name:'ota.bin',mimeType:'application/octet-stream',buffer:Buffer.from(buf)});
    await wait('请选择');
    await choose(image.slice(0,512));await wait('无效');
    assert(await page.locator('#start').isDisabled());
    await choose(image);await wait('签名有效');
    await page.click('#start');await page.click('#cancel');await wait('操作已取消');
    assert(!committed);
    await page.goto(url+',auto');await page.reload();await wait('签名有效');
    assert.equal(await page.locator('#start').textContent(),'立即更新');
    assert(!committed && await page.locator('.pick').isHidden());
    inject=true;
    await page.click('#start');await wait('升级成功');
    assert(lost && recovered && (legacy ? restarted : busy && !restarted));
    console.log('PASS',legacy?'legacy restart after timeout':'busy and lost ACK without restart');
    if(!legacy)assert(checked>=3 && replayCount===3);
    assert.equal(largest,legacy?8192:32768);
    assert(committed && paired===1 && commits===1);
    assert((await output.textContent()).includes(v));
    wrong=true;
    await page.reload();await wait('设备已改变');
    assert(await page.locator('#start').isDisabled());
    console.log('PASS Chrome: damaged file, PIN, cancel, reuse authorization, reboot acknowledgement, changed ID');
  } finally {
    if(browser)await browser.close();
    server.close();
  }
};
