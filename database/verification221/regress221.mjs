import { PGlite } from "@electric-sql/pglite";
import { readFile } from "node:fs/promises";
import assert from "node:assert/strict";
const db=new PGlite();
const read=p=>readFile(new URL(p, import.meta.url),"utf8");
await db.exec(await read("../verification220/fixture.sql"));
await db.exec(await read("./generation-fixture.sql"));
const sql220=await read("../ryzo_provider_quota220.sql");
await db.transaction(tx=>tx.exec(sql220));
const priorSignatures=["public.ryzo_ai_reserve208(uuid,integer,uuid)","public.ryzo_ai_reserve220(uuid,integer,integer,uuid,text,text)","public.reserve_ai_generation(uuid,integer)"];
const prior=async()=>Promise.all(priorSignatures.map(x=>db.query("select pg_get_functiondef($1::regprocedure) as d",[x]).then(r=>r.rows[0].d)));
const before=await prior();
const sql221=await read("../ryzo_atomic_generation_reservation221.sql");
await db.transaction(tx=>tx.exec(sql221));
assert.deepEqual(await prior(),before);
const sig="public.ryzo_ai_reserve221(uuid,integer,integer,uuid,text,text,boolean,integer)";
const {rows:[acl]}=await db.query("select has_function_privilege('anon',$1,'EXECUTE') a,has_function_privilege('authenticated',$1,'EXECUTE') b,has_function_privilege('service_role',$1,'EXECUTE') c",[sig]);
assert.deepEqual(acl,{a:false,b:false,c:true});

const U="11111111-1111-4111-8111-111111111111", V="22222222-2222-4222-8222-222222222222";
let i=1;
const id=()=>`aaaaaaaa-aaaa-4aaa-8aaa-${(i++).toString().padStart(12,"0")}`;
const s=async(q,p=[])=>Object.values((await db.query(q,p)).rows[0])[0];
const n=()=>s("select count(*)::integer from ryzo_ai204.attempts");
const gen=(u=U)=>s("select coalesce((select generation_count from public.ai_usage where user_id=$1),0)",[u]);
const qcount=()=>s("select coalesce((select questions_requested from public.global_ai_usage),0)");
async function reserve(fresh=true,{provider="google",model="gemini-3.5-flash-lite",u=U,rid=id(),total=200,input=100,count=30}={}){
 // Exercise the service role in the isolated DB.
 return await db.transaction(async tx=>{
   await tx.exec("set local role service_role");
   const r=await tx.query("select public.ryzo_ai_reserve221($1,$2,$3,$4,$5,$6,$7,$8) d",[u,total,input,rid,provider,model,fresh,count]);
   return r.rows[0].d;
 });
}
await db.query("insert into public.profiles values($1,'student'),($2,'student')",[U,V]);
await db.query("insert into auth.users values($1),($2)",[U,V]);
assert.equal(await reserve(null),"invalid");
assert.equal(await reserve(true,{count:null}),"invalid");
assert.equal(await reserve(true,{count:31}),"invalid");
assert.equal(await reserve(true,{count:0}),"invalid");
assert.equal(await reserve(true,{model:"paid-model"}),"invalid");
assert.equal(await n(),0);
assert.equal(await gen(),0);
console.log("PASS reserve221 signatures, ACL, input/allowlist validation and prior functions unchanged");

// Saturate Groq's short provider quota with rows outside shared 35 seconds.
await db.query(`insert into ryzo_ai204.attempts(user_id,reserved_at,tokens,input_tokens,provider,model)
 select $1,clock_timestamp()-interval '45 seconds',100,50,'groq','openai/gpt-oss-20b' from generate_series(1,10)`,[V]);
assert.equal(await reserve(true,{provider:"groq",model:"openai/gpt-oss-20b"}),"provider_minute");
assert.equal(await n(),10);
assert.equal(await gen(),0);
assert.equal(await qcount(),0);
console.log("PASS locally rate-limited provider consumes no generation or attempt");

const first=id();
assert.equal(await reserve(true,{rid:first}),"ok");
assert.equal(await n(),11);
assert.equal(await gen(),1);
assert.equal(await qcount(),30);
assert.equal(await reserve(true,{rid:first}),"invalid");
assert.equal(await n(),11);
assert.equal(await gen(),1);
assert.equal(await reserve(false),"ok");
assert.equal(await reserve(false,{model:"gemini-3.1-flash-lite"}),"ok");
assert.equal(await n(),13);
assert.equal(await gen(),1);
assert.equal(await qcount(),30);
for(let k=2;k<=5;k++){
 assert.equal(await reserve(true,{count:10}),"ok");
 assert.equal(await gen(),k);
}
assert.equal(await n(),17);
assert.equal(await qcount(),70);
const denied=id();
assert.equal(await reserve(true,{rid:denied}),"generation");
assert.equal(await gen(),5);
assert.equal(await n(),17);
assert.equal(await qcount(),70);
assert.equal(await s("select exists(select 1 from ryzo_ai204.attempts where reservation_id=$1)",[denied]),false);
console.log("PASS one charge per new quiz, multiple later batches, sixth denied and attempt insert rolled back");

const key="1".repeat(64);
assert.equal(await s("select public.ryzo_quiz_checkpoint_put220($1,$2,'[{\"q\":1}]',30)",[U,key]),true);
assert.equal((await s("select public.ryzo_quiz_checkpoint_get209($1,$2)",[U,key])).items.length,1);
assert.equal(await reserve(false,{count:30,model:"gemini-3.1-flash-lite"}),"ok");
assert.equal(await gen(),5);
assert.equal(await n(),18);
assert.equal(await qcount(),70);
assert.equal(await reserve(true,{u:V,count:10}),"ok");
assert.equal(await gen(V),1);
assert.equal(await qcount(),80);
console.log("PASS checkpoint resume at daily cap and independent player accounting");

await db.exec(`create function public.fail_quota_fixture() returns trigger language plpgsql as $test$
begin raise exception 'synthetic outage' using errcode='P0001'; end; $test$;
create trigger fixture_fault before insert on public.ai_usage for each row execute function public.fail_quota_fixture();`);
await assert.rejects(()=>reserve(true,{u:V,count:10}),/synthetic outage/);
assert.equal(await n(),19);
assert.equal(await gen(V),1);
assert.equal(await qcount(),80);
console.log("PASS unexpected error propagates fail-closed and rolls back attempt");
await db.close();
