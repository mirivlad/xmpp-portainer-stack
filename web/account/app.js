const $ = (id) => document.getElementById(id);
$("domain").textContent = location.hostname;
fetch("/account/version.txt").then(r => r.ok ? r.text() : "").then(v => $("release").textContent = v.trim()).catch(() => {});
const view = $("view");
let session = "", profile = null, status = null, generation = 0;
const errors = {
  "captcha": "Неверный или просроченный ответ. Повторите попытку.",
  "login-failed": "Неверный JID или пароль, либо превышен лимит попыток.",
  "login-required": "Время сеанса истекло. Войдите заново.",
  "invalid-token": "Ссылка недействительна или уже использована.",
  "invalid-password": "Недопустимый пароль. Минимум 8 байт.",
  "too-many-requests": "Слишком много запросов. Попробуйте позже.",
  "unavailable": "Операция недоступна. Попробуйте позже.",
  "invalid-input": "Проверьте введённые данные.",
  "registration-denied": "Регистрация пока недоступна.",
  "forbidden": "Операция запрещена."
};
function el(tag,text,cls) { const n=document.createElement(tag); if(text!==undefined)n.textContent=text; if(cls)n.className=cls; return n; }
function notice(text,error=false) { $("notice").hidden=!text; $("notice").textContent=text; $("notice").className=error?"error":""; }
async function api(action,data={}) {
  const r=await fetch("/account-api/action",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({action,...data}),cache:"no-store",credentials:"omit",signal:AbortSignal.timeout(15000)});
  const d=await r.json();
  if(!r.ok||!d.ok) { if(d.error==="login-required"){session="";profile=null;} throw new Error(errors[d.error]||"Операция не выполнена."); }
  return d;
}
function field(name,title,type="text",options={}) {
  const l=el("label",title), i=el("input");
  i.name=name;i.type=type;i.required=true;
  if(type==="password")i.autocomplete=options.fresh?"new-password":"current-password";
  if(options.fresh)i.minLength=8;
  if(options.value)i.value=options.value;
  if(options.autocomplete)i.autocomplete=options.autocomplete;
  l.append(i);return l;
}
function form(title,fields,submit,handler) {
  const f=el("form");f.method="post";f.autocomplete="off";
  if(title)f.append(el("h2",title));
  const b=el("button",submit,"btn primary");b.type="submit";f.append(...fields,b);
  f.addEventListener("submit",async e=>{
    e.preventDefault();if(b.disabled)return;
    const seq=generation;
    const data=Object.fromEntries(new FormData(f));
    b.disabled=true;notice("");
    // No password retained in the DOM after submission.
    f.querySelectorAll('input[type="password"]').forEach(i=>i.value="");
    try{await handler(data);}catch(e){if(seq===generation)notice(e.message,true);}
    finally{b.disabled=false;}
  });
  return f;
}
function link(text,href){const a=el("a",text,"btn");a.href=href;return a;}
function choose(name) {
  generation++;
  document.querySelectorAll("[data-view]").forEach(b=>b.dataset.view===name?b.setAttribute("aria-current","page"):b.removeAttribute("aria-current"));
  view.replaceChildren();notice("");
  if(name==="profile"&&profile){renderProfile();return;}
  if(name==="register"||name==="reset"){renderRequest(name);return;}
  view.append(form("Вход в аккаунт",[
    field("user","JID или имя пользователя","text",{autocomplete:"username"}),
    field("password","Пароль","password")
  ],"Войти",async d=>{
    const seq=generation;
    const r=await api("login",d);
    if(seq!==generation)return;
    session=r.session;profile=r.profile;choose("profile");
  }));
}
async function renderRequest(name){
  const seq=generation;
  if(!status?.ready || (name==="reset"&&!status.reset)){
    view.append(el("h2",name==="register"?"Регистрация":"Восстановление пароля"),
      el("p",name==="register"&&status?.require_email?"Подтверждение почты обязательно, но доставка пока недоступна. Обратитесь к администратору.":"Самостоятельная почтовая операция сейчас недоступна."));
    if(name==="register"&&!status?.require_email)view.append(link("Обычная регистрация","/register/"));
    return;
  }
  view.append(el("p","Получение письма не раскрывает наличие аккаунта. Проверьте также папку спама."));
  const c=await api("captcha").catch(e=>{if(seq===generation)notice(e.message,true);return null;});
  if(!c||seq!==generation)return;
  const fields=[field("user","Имя пользователя или JID")];
  if(name==="register")fields.push(field("email","Электронная почта","email"));
  fields.push(field("answer",c.captcha.question));
  view.append(form(name==="register"?"Подтверждение регистрации":"Запрос восстановления",fields,"Отправить",async d=>{
    try{const r=await api(name+"-start",{...d,challenge:c.captcha.challenge});choose(name);notice(r.message);}
    catch(e){choose(name);notice(e.message,true);}
  }));
  if(name==="register"&&!status.require_email)view.append(link("Регистрация без подтверждения почты","/register/"));
}
function renderProfile(){
  const p=profile;
  view.append(el("h2",p.user),el("p",p.verified?"Подтверждённая почта: "+p.email:"Почта не подтверждена."));
  const logout=el("button","Выйти","btn");logout.type="button";logout.onclick=async()=>{try{await api("logout",{session});}catch{}session="";profile=null;choose("login");};view.append(logout);
  if(p.mail_enabled)view.append(form("Привязать или изменить почту",[field("email","Новый адрес","email"),field("password","Текущий пароль","password")],"Подтвердить по почте",async d=>{const r=await api("email-start",{...d,session});notice(r.message);}));
  else view.append(el("p","Почтовая подсистема отключена или ещё не настроена.","muted"));
  if(!p.protected){
    view.append(form("Изменить пароль",[field("password","Текущий пароль","password"),field("new_password","Новый пароль","password",{fresh:true}),field("confirm","Повторите пароль","password",{fresh:true})],"Сменить пароль",async d=>{
      if(d.new_password!==d.confirm)throw new Error("Пароли не совпадают.");
      const r=await api("password-change",{...d,session});session="";profile=null;choose("login");notice(r.message);
    }));
  }
  const sessions=Array.isArray(p.sessions)?p.sessions:[];
  view.append(el("h2","Активные XMPP-сессии"));
  if(!sessions.length)view.append(el("p","Нет активных сессий."));
  for(const resource of sessions)view.append(form(resource,[field("password","Текущий пароль","password")],"Завершить сессию",async d=>{
    await api("disconnect",{...d,resource,session});profile=(await api("profile",{session})).profile;choose("profile");
  }));
  if(!p.protected)view.append(form("Удалить аккаунт",[field("confirm","Для подтверждения введите "+p.user),field("password","Текущий пароль","password")],"Удалить аккаунт",async d=>{
    const r=await api("delete",{...d,session});session="";profile=null;choose("login");notice(r.message);
  }));
  else view.append(el("p","Пароль и удаление операторского аккаунта управляются администратором."));
}
function renderConfirmation(kind,token){
  view.replaceChildren();
  const names={register:"Подтверждение регистрации",reset:"Установить новый пароль","email-change":"Подтвердить адрес",test:"Подтвердить получение тестового письма"};
  if(!names[kind]||!/^[a-f0-9]{64}$/.test(token)){choose("login");notice("Некорректная ссылка.",true);return;}
  const fields=(kind==="register"||kind==="reset")?[field("password","Новый пароль","password",{fresh:true}),field("confirm","Повторите пароль","password",{fresh:true})]:[];
  view.append(form(names[kind],fields,"Подтвердить",async d=>{
    if(d.password!==d.confirm)throw new Error("Пароли не совпадают.");
    const action=kind==="register"?"register-finish":kind==="reset"?"reset-finish":kind==="email-change"?"email-confirm":"test-confirm";
    const r=await api(action,{token,password:d.password});session="";profile=null;choose("login");notice(r.message+(r.user?" "+r.user:""));
  }));
}
document.querySelectorAll("[data-view]").forEach(b=>b.onclick=()=>choose(b.dataset.view==="login"&&profile?"profile":b.dataset.view));
const fragment=location.hash.slice(1);
// GET and prefetch never consume a security token. Remove it from history
// before displaying the explicit confirmation form.
if(fragment.includes("="))history.replaceState(null,"",location.pathname);
try {
  status=await api("status");
  if(fragment.includes("=")){const [kind,token]=fragment.split("=");renderConfirmation(kind,token);}
  else choose(fragment==="register"||fragment==="reset"?fragment:"login");
} catch(e){view.replaceChildren(el("p","Сервис аккаунтов недоступен."));notice(e.message,true);}
