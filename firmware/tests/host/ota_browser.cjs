// Optional Playwright acceptance: real page and real firmware commands. Simulate
// only status after reboot, secure local storage, and the HTTP transport.
const {chromium}=require('playwright'),http=require('node:http');
module.exports=async function({call,html,id,image,v,hex,sha}){
  const assert=require('node:assert/strict');
  let screen,secret='',committed=false,wrong=false,paired=0;
  const server=http.createServer(async(req,res)=>{
    res.setHeader('Content-Security-Policy',"default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'");
    if(req.method==='GET'){res.setHeader('Content-Type','text/html;charset=utf-8');res.end(html);return}
    const parts=[];
    for await(const part of req)parts.push(part);
    const body=Buffer.concat(parts),action=req.url.split('/').pop();
    let data={};
    if(action==='key'){
      if(body.length)secret=body.length===32?hex(body):'';
      data.key=secret;
    }else if(action==='status'){
      const version=committed?v:'0.9.0+0';
      data={version,build:Number(version.split('+')[1]),model:'JC4827W543',layout:1,
        capacity:1638400,state:committed?'success':'idle',clients:secret?[{id:hex(await sha(Buffer.from(secret,'hex'))).slice(0,16)}]:[]};
    }else{
      data=await call(action,body);
      if(data.screen){screen=data.screen;paired++}
      delete data.screen;
      if(data.boots)committed=true;
    }
    res.end(JSON.stringify({...data,device_id:wrong?'000000000000':id}));
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  let browser;
  try {
    browser=await chromium.launch({channel:'chrome',headless:true});
    const page=await browser.newPage({viewport:{width:480,height:720}});
    page.setDefaultTimeout(8000);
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
    await page.reload();await wait('请选择');
    await choose(image);await wait('签名有效');
    await page.click('#start');await wait('升级成功');
    assert(committed && paired===1);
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
