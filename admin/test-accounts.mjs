import { chromium } from "playwright";
import assert from "node:assert/strict";
import { readdir, readFile } from "node:fs/promises";
import { execFileSync } from "node:child_process";
const origin = new URL(process.env.XMPP_TEST_URL).origin;
assert.equal(new URL(origin).hostname, "xmpp.example.org");
const mode = Number(process.env.ALLOW_EMAIL_NOTIFY || 0);
const inbox = process.env.XMPP_TEST_INBOX;
const browser = await chromium.launch({channel:"chromium",args:["--host-resolver-rules=MAP xmpp.example.org 127.0.0.1","--no-proxy-server","--disable-quic"]});
const timeout = 30000;
const context = await browser.newContext({ignoreHTTPSErrors:true,httpCredentials:{username:"admin",password:"ci-only",origin}});
const page = await context.newPage();
const account = await context.newPage();
const errors=[];
for(const p of [page,account])p.on("pageerror",e=>errors.push(e.name));
async function api(action,data={}){
  return account.evaluate(async ([action,data])=>{
    const response=await fetch("/account-api/action",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({action,...data}),credentials:"omit"});
    return {code:response.status,...await response.json()};
  },[action,data]);
}
function check(result,ok=true){assert.equal(result.ok,ok,JSON.stringify({code:result.code,error:result.error}));return result;}
async function captcha(action,data){
  const c=check(await api("captcha")).captcha;
  const [a,b]=c.question.match(/\d+/g).map(Number);
  return api(action,{...data,challenge:c.challenge,answer:String(a+b)});
}
const seen=new Set();
async function receive(kind,recipient){
  const until=Date.now()+45000;
  while(Date.now()<until){
    for(const file of await readdir(inbox)){
      if(!file.endsWith(".eml")||seen.has(file))continue;
      // Use the Python email parser to decode MIME without logging the body.
      const raw=execFileSync("python3",["-c","import email,email.policy,sys,json; m=email.message_from_binary_file(open(sys.argv[1],'rb'),policy=email.policy.default); print(json.dumps({'to':str(m['To']), 'body':m.get_body(preferencelist=('plain',)).get_content()}))",inbox+"/"+file],{encoding:"utf8"});
      const message=JSON.parse(raw);
      const match=message.body.match(new RegExp("/account/#"+kind+"=([a-f0-9]{64})"));
      if(match&&message.to.includes(recipient)){seen.add(file);return match[1];}
    }
    await new Promise(r=>setTimeout(r,500));
  }
  throw new Error("Expected fixture email not delivered: "+kind);
}
async function adminLogin(){
  await page.goto(origin+"/admin/");
  await page.waitForFunction(()=>!document.getElementById("login-button").disabled,{}, {timeout});
  await page.locator("#jid").fill("admin@xmpp.example.org");
  await page.locator("#password").fill("ci-only");
  await page.locator("#login-button").click();
  await page.locator("#dashboard:not([hidden])").waitFor({timeout});
  await page.locator('[data-tab="mail"]').click();
  await page.getByText("Почтовая подсистема",{exact:true}).waitFor({timeout});
}
async function refreshMail(){
  await page.locator("#refresh").click();
  await page.getByText("Почтовая подсистема",{exact:true}).waitFor({timeout});
}
async function submitForm(label,values){
  const f=page.locator("form").filter({has:page.getByRole("button",{name:label,exact:true})});
  await f.waitFor({timeout});
  for(const [key,val] of Object.entries(values)){
    const input=f.locator('[name="'+key+'"]');
    if(typeof val==="boolean")await input.setChecked(val);
    else if(await input.evaluate(n=>n.tagName==="SELECT"))await input.selectOption(String(val));
    else await input.fill(String(val));
  }
  await f.getByRole("button",{name:label,exact:true}).click();
}
try{
  await account.goto(origin+"/account/");
  console.log("Account status:",JSON.stringify(await api("status")));
  await account.getByRole("heading",{name:"Вход в аккаунт"}).waitFor({timeout}).catch(async e=>{console.log("Account UI:",await account.locator("#notice").textContent().catch(()=>""),errors);throw e;});
  const initial=check(await api("status"));assert.equal(initial.mode,mode);assert.equal(initial.ready,false);
  const root=check(await api("login",{user:"admin",password:"ci-only"}));
  assert.equal(root.profile.protected,true);
  check(await api("logout",{session:root.session}));
  await adminLogin();
  if(mode===0){
    await page.getByText("Почта выключена",{exact:true}).waitFor({timeout});
    await account.getByRole("button",{name:"Восстановление пароля"}).click();
    await account.getByText("Самостоятельная почтовая операция сейчас недоступна.").waitFor({timeout});
    console.log("Account mode 0: login, disabled mail UI, legacy compatibility OK");
  }else{
    // Capture valid legacy CAPTCHA before the mandatory policy is activated.
    const legacy = await account.evaluate(async()=> {
      const doc=new DOMParser().parseFromString(await (await fetch("/register/")).text(),"text/html");
      const text=doc.body.innerText||doc.body.textContent;
      const challenge=doc.querySelector('[name="captcha_challenge"]')?.value;
      const question=text.match(/(\d+)\s*([+-])\s*(\d+)/);
      return {challenge,answer:question?String(question[2]==="+"?+question[1]+ +question[3]:+question[1]- +question[3]):null};
    });
    if(mode===2){
      await submitForm("Сохранить настройки",{host:"smtp.example.org",port:1587,security:"starttls",username:"fixture",password_action:"replace",password:"fixture-relay-password",from_address:"noreply@xmpp.example.org",from_name:"Fixture",operator_password:"ci-only"});
    }else{
      await submitForm("Сохранить настройки",{from_address:"noreply@xmpp.example.org",from_name:"Fixture",outbound_ip:"8.8.8.8",selector:"xmpp",operator_password:"ci-only"});
    }
    await page.getByRole("button",{name:"Отправить тестовое письмо",exact:true}).waitFor({timeout});
    if(mode===1)await page.getByText("DNS для этого сервера",{exact:true}).waitFor({timeout});
    await submitForm("Отправить тестовое письмо",{email:"operator@example.org",operator_password:"ci-only"});
    const test=await receive("test","operator@example.org");
    // Open the real confirmation UI, but GET must not consume the token.
    await account.goto(origin+"/account/#test="+test);
    await account.reload();
    await account.getByRole("heading",{name:"Подтвердить получение тестового письма"}).waitFor({timeout});
    assert.equal(check(await api("status")).ready,false);
    await account.getByRole("button",{name:"Подтвердить",exact:true}).click();
    await account.getByText("Получение тестового письма подтверждено.").waitFor({timeout});
    assert.equal(check(await api("status")).ready,true);
    check(await api("test-confirm",{token:test}),false);
    await refreshMail();
    await submitForm("Сохранить политику",{require_email:true,reset:true,welcome:false,notify:true,unique:false,verify_ttl:86400,reset_ttl:1800,operator_password:"ci-only"});
    await page.getByText("Политика сохранена.",{exact:true}).waitFor({timeout});
    assert.equal(check(await api("status")).require_email,true);
    const redirected=await account.evaluate(async()=>{const r=await fetch("/register/",{redirect:"manual"});return r.type==="opaqueredirect"||r.status===303;});
    assert.equal(redirected,true,"Legacy registration should redirect");
    assert.ok(legacy.challenge&&legacy.answer!==null,"Legacy CAPTCHA fixture must be present");
    {
      const denied=await account.evaluate(async d=>{
        const r=await fetch("/register/",{method:"POST",body:new URLSearchParams({username:"bypass",password:"fixture-password",confirm_password:"fixture-password",captcha_challenge:d.challenge,captcha_reply:d.answer})});
        return (await r.text()).includes("Требуется подтверждение");
      },legacy);
      assert.equal(denied,true,"Legacy POST must reject bypass");
    }
    check(await captcha("register-start",{user:"verified-user",email:"verified@example.org"}));
    check(await api("login",{user:"verified-user",password:"fixture-password"}),false);
    const verify=await receive("register","verified@example.org");
    check(await api("register-finish",{token:"f".repeat(64),password:"fixture-password"}),false);
    const done=check(await api("register-finish",{token:verify,password:"fixture-password"}));assert.equal(done.user,"verified-user@xmpp.example.org");
    check(await api("register-finish",{token:verify,password:"other-password"}),false);
    const login=check(await api("login",{user:"verified-user",password:"fixture-password"}));assert.equal(login.profile.verified,true);
    assert.equal(login.profile.email,"verified@example.org");
    const unknown=check(await captcha("reset-start",{user:"unknown-fixture"}));
    const known=check(await captcha("reset-start",{user:"verified-user"}));
    assert.deepEqual(unknown,known);
    const reset=await receive("reset","verified@example.org");
    check(await api("reset-finish",{token:reset,password:"fixture-new-password"}));
    check(await api("reset-finish",{token:reset,password:"fixture-password"}),false);
    check(await api("profile",{session:login.session}),false);
    check(await api("login",{user:"verified-user",password:"fixture-password"}),false);
    const updated=check(await api("login",{user:"verified-user",password:"fixture-new-password"}));
    check(await api("email-start",{session:updated.session,password:"fixture-new-password",email:"changed@example.org"}));
    const change=await receive("email-change","changed@example.org");
    assert.equal(check(await api("profile",{session:updated.session})).profile.email,"verified@example.org");
    check(await api("email-confirm",{token:change}));
    check(await api("email-confirm",{token:change}),false);
    assert.equal(check(await api("profile",{session:updated.session})).profile.email,"changed@example.org");
    check(await api("delete",{session:updated.session,password:"fixture-new-password",confirm:"verified-user@xmpp.example.org"}));
    check(await api("login",{user:"verified-user",password:"fixture-new-password"}),false);
    console.log("Account mode "+mode+": SMTP receipt, mandatory email, registration, replay protection, recovery, email change, delete OK");
  }
  assert.deepEqual(errors,[]);
}finally{await browser.close();}
