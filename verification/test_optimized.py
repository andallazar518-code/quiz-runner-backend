"""Synthetic /quiz integration; transports are replaced and never call real upstreams."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

root = Path(__file__).resolve().parents[1]
dotnet = os.environ.get("DOTNET", "dotnet")
src = (root / "Program.cs").read_text()
transport = (root / "verification/FakeTransport.cs.txt").read_text()
cases = {
    "full": ([30], [200], 4, 3),
    "local": ([30], [200], 3, 3),
    "resume": ([10, 30], [200, 200], 10, 3),
    "chain": ([30], [200], 10, 3),
    "permanent": ([0], [503], 7, 0),
    "scope": ([30], [200], 4, 4),
    "all-local": ([0], [429], 0, 0),
    "generation-denied": ([0], [429], 0, 0),
    "malformed-final": ([30], [200], 10, 4),
    "blocked-final": ([0], [503], 7, 1),
    "safety-final": ([0], [503], 7, 1),
    "prompt-blocked-final": ([0], [503], 7, 1),
    "prompt-rating-blocked-final": ([0], [503], 7, 1),
    "recovery": ([30], [200], 5, 5),
}
def rewrite(s, old, new):
    assert s.count(old) == 1, old
    return s.replace(old,new)
with tempfile.TemporaryDirectory() as folder:
    work = Path(folder)
    shutil.copy(root / "QuizRunnerAI.csproj", work)
    s = rewrite(src, 'new HttpClient(new HttpClientHandler { AllowAutoRedirect = false })',
                     'new HttpClient(new FakeTransport("db"))')
    s = rewrite(s, '.ConfigurePrimaryHttpMessageHandler(() => new HttpClientHandler { AllowAutoRedirect = false });',
                  '.ConfigurePrimaryHttpMessageHandler(() => new FakeTransport("freeai"));')
    s = rewrite(s, 'AddHttpClient("groq", c=>c.Timeout=TimeSpan.FromSeconds(75));',
                  'AddHttpClient("groq", c=>c.Timeout=TimeSpan.FromSeconds(75)).ConfigurePrimaryHttpMessageHandler(() => new FakeTransport("existing"));')
    s = rewrite(s, 'if (cache.TryGetValue(cacheKey, out var saved)',
                  'if (Environment.GetEnvironmentVariable("RYZO_FIXTURE") != "resume" && cache.TryGetValue(cacheKey, out var saved)')
    (work / "Program.cs").write_text(s)
    (work / "FakeTransport.cs").write_text(transport)
    subprocess.run([dotnet,"build","--nologo","-c","Release"], cwd=work, check=True)
    dll=work/"bin/Release/net10.0/QuizRunnerAI.dll"
    for case,(lengths,statuses,attempts,settled) in cases.items():
        with socket.socket() as sock:
            sock.bind(("127.0.0.1",0))
            port=sock.getsockname()[1]
        env={**os.environ,"PORT":str(port),"SUPABASE_URL":"https://database.invalid",
            "SUPABASE_PUBLISHABLE_KEY":"fixture","SUPABASE_SECRET_KEY":"fixture",
            "GROQ_API_KEY":"fixture-groq","GOOGLE_AI_API_KEY":"fixture-google",
            "FREEAI_API_KEY":"fai_fixture_not_valid","RYZO_FREEAI_ENABLED":str(case!="resume").lower(),
            "RYZO_FIXTURE":case}
        with tempfile.TemporaryFile(mode="w+") as logf:
            server=subprocess.Popen([dotnet,str(dll)],cwd=work,env=env,stdout=logf,stderr=subprocess.STDOUT,text=True)
            base=f"http://127.0.0.1:{port}"
            try:
                for _ in range(100):
                    try:
                        with urllib.request.urlopen(base+"/health",timeout=1): break
                    except OSError: time.sleep(0.1)
                boundary = "RyzoSyntheticDocsOnly"
                fields = [("count","30"),("difficulty","Mixed"),("language","English")]
                data = "".join(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n' for k,v in fields)
                for i in range(6):
                    facts = f"Document {i} fact: Every lantern in this hall glows blue. " * 75
                    data += (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="book{i}.txt"\r\n'
                             'Content-Type: text/plain\r\n\r\n'+facts+'\r\n')
                data += f"--{boundary}--\r\n"
                for expected_len,expected_status in zip(lengths,statuses):
                    request=urllib.request.Request(base+"/quiz",data=data.encode(),headers={
                        "Authorization":"Bearer fake-user-token","Content-Type":f"multipart/form-data; boundary={boundary}"})
                    try:
                        with urllib.request.urlopen(request,timeout=15) as response:
                            status,body=response.status,json.load(response)
                    except urllib.error.HTTPError as response:
                        status,body=response.code,json.load(response)
                    assert status==expected_status,(case,status,body)
                    questions=body.get("questions",[])
                    assert len(questions)==expected_len,(case,len(questions),body)
                    assert len({q["question"] for q in questions})==expected_len
                    if case=="scope":
                        assert questions[0]["question"] == "What color is lantern number 11?",(case,"omitted source incorrectly accepted")
                    if expected_len==30:
                        assert len({q["sourceLabel"].split(" — ")[0] for q in questions})>=2,(case,"source coverage")
            except BaseException:
                logf.seek(0)
                print(logf.read())
                raise
            finally:
                server.terminate()
                server.wait(10)
            logf.seek(0)
            log=logf.read()
            assert "TEST FAIL" not in log,log
            charges = 0 if case in ("all-local", "generation-denied") else 1
            assert log.count("FIXTURE generation reservation")==charges,log
            assert log.count("FIXTURE upstream ")==attempts,log
            assert log.count("FIXTURE settled")==settled,log
            if case=="local":
                assert log.count("FIXTURE local skip")==1 and log.count("FIXTURE expanded denied")==1,log
                for line in log.splitlines():
                    if "FIXTURE upstream" in line:
                        assert "gemini-3.5-flash-lite" in line and "openai/gpt-oss-20b" not in line,log
            if case=="scope":
                assert "FIXTURE invented source scope" in log and "Quiz progress: 0/30" in log,log
            if case=="chain":
                order=[line.split()[2] for line in log.splitlines() if line.startswith("FIXTURE upstream")]
                assert order[:8]==["openai/gpt-oss-20b","gemini-3.5-flash-lite","gemini-3.1-flash-lite","gemini-4-hydrogen","gemini-helium","gemma-4-31b-it","gemma-4-26b-a4b-it","auto/chat:free"],order
            print(f"PASS {case}: {lengths} answered; {attempts} attempts, {settled} settled; {charges} generation charge(s)")
