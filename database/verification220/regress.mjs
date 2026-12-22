import { PGlite } from "@electric-sql/pglite";
import { readFile } from "node:fs/promises";
import assert from "node:assert/strict";
const db=new PGlite();
const read=p=>readFile(new URL(p, import.meta.url),"utf8");
const saveOld=async n=>(await db.query("select pg_get_functiondef($1::regprocedure) as d",[n])).rows[0].d;
await db.exec(await read("./fixture.sql"));
const oldReserve=await saveOld("public.ryzo_ai_reserve208(uuid,integer,uuid)");
const oldGet=await saveOld("public.ryzo_quiz_checkpoint_get209(uuid,text)");
const migration=await read("../ryzo_provider_quota220.sql"); await db.transaction(tx=>tx.exec(migration));
assert.equal(await saveOld("public.ryzo_ai_reserve208(uuid,integer,uuid)"),oldReserve);
assert.equal(await saveOld("public.ryzo_quiz_checkpoint_get209(uuid,text)"),oldGet);
const sigs=["public.ryzo_ai_reserve220(uuid,integer,integer,uuid,text,text)","public.ryzo_ai_settle220(uuid,uuid,integer,integer)","public.ryzo_quiz_checkpoint_put220(uuid,text,jsonb,integer)"];
for(const s of sigs){
 const {rows:[x]}=await db.query("select has_function_privilege('anon',$1,'EXECUTE') a, has_function_privilege('authenticated',$1,'EXECUTE') b, has_function_privilege('service_role',$1,'EXECUTE') c",[s]);
 assert.deepEqual(x,{a:false,b:false,c:true});
}
const u="11111111-1111-4111-8111-111111111111", other="22222222-2222-4222-8222-222222222222";
let id=1; const uuid=()=>`aaaaaaaa-aaaa-4aaa-8aaa-${(id++).toString().padStart(12,"0")}`;
const scalar=async(q,p=[])=>Object.values((await db.query(q,p)).rows[0])[0];
const G="openai/gpt-oss-20b", F="gemini-3.5-flash-lite", H="gemini-helium", J="gemini-4-hydrogen", M="gemma-4-31b-it", A="auto/chat:free";
const reserve=(provider,model,total=100,input=50,who=u,rid=uuid())=>scalar("select public.ryzo_ai_reserve220($1,$2,$3,$4,$5,$6)",[who,total,input,rid,provider,model]);
const settle=(who,rid,total,input)=>scalar("select public.ryzo_ai_settle220($1,$2,$3,$4)",[who,rid,total,input]);
const n=()=>scalar("select count(*)::integer from ryzo_ai204.attempts");
const clear=()=>db.exec("truncate table ryzo_ai204.attempts");
async function seed({count,tokens=100,used=null,input=null,provider=null,model=null,time="clock_timestamp()-interval '2 minutes'"}){
 await db.query(`insert into ryzo_ai204.attempts (user_id,reserved_at,tokens,input_tokens,actual_tokens,provider,model)
 select $1::uuid,${time},$2::int,$3::int,$4::int,$5::text,$6::text from generate_series(1,$7::int)`,
 [other,tokens,input,used,provider,model,count]);
}
assert.equal(await reserve("groq",G,7001,3000),"too_large");
assert.equal(await reserve("google",M,7001,3000),"too_large");
assert.equal(await reserve("freeai",A,7001,3000),"too_large");
assert.equal(await reserve("google",F,12001,3000),"too_large");
assert.equal(await reserve("google","gemini-paid",100),"invalid");
assert.equal(await reserve("groq",F),"invalid");
assert.equal(await reserve("google",H,100,101),"invalid");
assert.equal(await n(),0);
assert.equal(await scalar("select public.ryzo_ai_reserve208($1,7001,$2)",[u,uuid()]),"invalid");
const x=uuid();
assert.equal(await reserve("google",F,12000,8000,u,x),"ok");
assert.equal(await reserve("google",F,12000,8000,u,x),"invalid");
assert.equal(await settle(other,x,7000,5000),false);
assert.equal(await settle(u,x,7000,7001),false);
assert.equal(await settle(u,x,7000,5000),true);
assert.equal(await settle(u,x,7000,5000),true);
assert.equal(await settle(u,x,7001,5000),false);
assert.deepEqual((await db.query("select provider,model,input_tokens,actual_input_tokens,actual_tokens from ryzo_ai204.attempts")).rows[0],{provider:"google",model:F,input_tokens:8000,actual_input_tokens:5000,actual_tokens:7000});
const x2=uuid();
assert.equal(await reserve("freeai",A,7000,3400,u,x2),"ok");
assert.equal(await settle(u,x2,2000,null),true);
assert.equal(await settle(u,x2,2000,null),true);
assert.equal(await settle(u,x2,2000,1000),false);
console.log("PASS model allowlist, model-specific 7k/12k and exact idempotent settlement ACL");

await clear();
const g=uuid();
assert.equal(await reserve("groq",G,7000,3500,u,g),"ok");
assert.equal(await reserve("groq",G,1001,500),"provider_minute");
assert.equal(await n(),1);
assert.equal(await settle(u,g,100,50),true);
assert.equal(await reserve("groq",G,7000,3500),"ok");
await clear();
await seed({count:10,provider:"groq",model:G,time:"clock_timestamp()-interval '45 seconds'"});
assert.equal(await reserve("groq",G),"provider_minute");
assert.equal(await reserve("google",F),"ok");
await clear();
await seed({count:100,provider:"groq",model:G});
assert.equal(await reserve("groq",G),"provider_day");
await clear();
await seed({count:30,tokens:6700,provider:"groq",model:G});
assert.equal(await reserve("groq",G),"provider_day");
console.log("PASS Groq combined TPM/TPD and rolling RPM/RPD");

await clear();
await seed({count:2,tokens:7000,input:6800,provider:"google",model:M,time:"clock_timestamp()-interval '45 seconds'"});
assert.equal(await reserve("google",M,6900,2700),"provider_minute");
assert.equal(await reserve("google",M,6900,2300),"ok");
await clear();
await seed({count:2,tokens:7000,input:1000,used:7000,provider:"google",model:M,time:"clock_timestamp()-interval '45 seconds'"});
assert.equal(await reserve("google",M,6900,2500),"provider_minute"); // missing actual input: use actual total
assert.equal(await reserve("google",M,6900,1900),"ok");
await clear();
await seed({count:15,provider:"google",model:F,time:"clock_timestamp()-interval '45 seconds'"});
assert.equal(await reserve("google",F),"provider_minute");
assert.equal(await reserve("google",H),"ok");
const pacific="(date_trunc('day',clock_timestamp() at time zone 'America/Los_Angeles') at time zone 'America/Los_Angeles')";
await clear();
await seed({count:20,provider:"google",model:H,time:pacific+"-interval '1 second'"});
assert.equal(await reserve("google",H),"ok");
if(await scalar("select extract(epoch from (clock_timestamp()-"+pacific+"))>35")){
 await clear();
 await seed({count:20,provider:"google",model:H,time:pacific});
 assert.equal(await reserve("google",H),"provider_day");
 assert.equal(await reserve("google",J),"ok");
}
await clear();
await seed({count:10,time:"clock_timestamp()-interval '45 seconds'"});
assert.equal(await reserve("groq",G),"provider_minute");
assert.equal(await n(),10);
console.log("PASS Google input TPM, per-model RPM/RPD, Pacific boundary and conservative legacy rows");

await clear();
await seed({count:1,tokens:7000,used:99999,provider:"google",model:F});
assert.equal(await reserve("google",H,2,1,other),"user");
assert.equal(await reserve("google",H,1,1,other),"ok");
await db.query("insert into public.ryzo_admins values($1)",[other]);
assert.equal(await reserve("google",H,2,1,other),"ok");
await clear();
await seed({count:20,provider:"google",model:F,time:"clock_timestamp()-interval '25 seconds'"});
assert.equal(await reserve("google",H),"minute");
await clear();
await seed({count:1599,provider:"google",model:F,tokens:1});
assert.equal(await scalar("select public.ryzo_ai_reserve208($1,100,$2)",[u,uuid()]),"day");
assert.equal(await reserve("google",H),"ok");
assert.equal(await reserve("google",H),"day");
assert.equal(await n(),1600);
assert.equal(await scalar("select requests_24h from ryzo_ai204.settings"),800);
await clear();
await db.exec("update ryzo_ai204.settings set paused=true");
assert.equal(await reserve("google",F),"paused");
assert.equal(await n(),0);
await db.exec("update ryzo_ai204.settings set paused=false");
console.log("PASS 100k non-admin, 20/35s, 1,600/day optimized and legacy 800/day");

await db.query("insert into auth.users values($1),($2)",[u,other]);
const key=i=>i.toString(16).padStart(64,"0").toUpperCase();
const put=(who,k,items,count)=>scalar("select public.ryzo_quiz_checkpoint_put220($1,$2,$3::jsonb,$4)",[who,k,JSON.stringify(items),count]);
assert.equal(await put(u,key(1),[{q:1}],30),true);
assert.equal(await put(u,key(1),[{q:1},{q:2}],30),true);
assert.equal(await put(u,key(1),[{q:1}],30),false);
assert.equal(await put(u,key(1),[{q:1}],31),false);
assert.equal(await put(u,key(1),[{q:1},{q:2}],1),false);
assert.equal(await put(u,key(2),[{q:"x".repeat(98304)}],30),false);
assert.equal(await put("33333333-3333-4333-8333-333333333333",key(3),[{q:1}],30),false);
await db.query(`insert into ryzo_ai204.quiz_checkpoints(user_id,cache_key,items,expires_at,requested_count)
 select $1::uuid,lpad(upper(to_hex(i)),64,'0'),'[{"q":1}]'::jsonb,clock_timestamp()+interval '1 hour',case when i=10 then null else 1 end
 from generate_series(10,139) i`,[u]);
assert.equal(await put(u,key(200),[{q:9}],1),true);
assert.equal(await scalar("select count(*)::int from ryzo_ai204.quiz_checkpoints"),128);
assert.equal((await scalar("select public.ryzo_quiz_checkpoint_get209($1,$2)",[u,key(1)])).items.length,2);
assert.equal((await scalar("select public.ryzo_quiz_checkpoint_get209($1,$2)",[u,key(10)])).items.length,1);
assert.equal((await scalar("select public.ryzo_quiz_checkpoint_get209($1,$2)",[other,key(1)])).items.length,0);
await db.query("update ryzo_ai204.quiz_checkpoints set expires_at=clock_timestamp()-interval '1 second' where user_id=$1 and cache_key=$2",[u,key(1)]);
assert.equal(await put(other,key(201),[{q:1}],30),true);
assert.equal((await scalar("select public.ryzo_quiz_checkpoint_get209($1,$2)",[u,key(1)])).items.length,0);
console.log("PASS protected partials under 128 cap, existing read compatibility, tenant scope, expiry/96KiB");

await db.close();
