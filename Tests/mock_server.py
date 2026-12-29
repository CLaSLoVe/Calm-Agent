"""Local deterministic fixtures; no remote requests or real model credentials."""
from http.server import ThreadingHTTPServer,BaseHTTPRequestHandler
import json,math,wave,io,array,time,re
from model_api_fixture import respond as model_api_response
HTML='''<!doctype html><html><head><title>Test library</title></head><body>
<h1>Test library</h1><audio id="audio" controls src="/tone.wav"></audio>
<button onclick="document.title='Track Two';document.querySelector('#result').textContent='Track Two'">Next item</button>
<form onsubmit="event.preventDefault();document.querySelector('#result').textContent=this.q.value">
<input name="q" placeholder="Search library"><button>Search</button></form><p id="result"></p>
<input type="password" value="SHOULD_NOT_LEAK" aria-label="Password">
<canvas id="board" width="100" height="60" tabindex="0"></canvas>
<script>window.keyCount=0;document.addEventListener('keydown',()=>window.keyCount++);</script>
</body></html>'''
class Handler(BaseHTTPRequestHandler):
 fresh_reads=0
 submissions=0
 observations=0
 sample_polls=0
 sample_items=[]
 tickets={}
 ticket_submissions=0
 def log_message(self,*args): pass
 def do_GET(self):
  if self.path.startswith('/ticket/'):
   code=self.path.split('/')[-1]
   if code=='audit':
    body=dict(writes=Handler.ticket_submissions,polls=sum(Handler.tickets.values()))
   elif code in Handler.tickets:
    Handler.tickets[code]+=1
    body=dict(reference=code,stage='reserved' if Handler.tickets[code]>=2 else 'pending')
   else:self.send_error(404);return
   data=json.dumps(body).encode()
   self.send_response(200);self.send_header('Content-Type','application/json')
   self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if self.path in ('/measurements/task/status','/measurements/task/data'):
   self.send_response(200)
   if self.path.endswith('status'):
    Handler.sample_polls+=1
    data=json.dumps(dict(complete=Handler.sample_polls>=2)).encode()
    if Handler.sample_polls>=2:self.send_header('Location','/measurements/task/data')
    self.send_header('Content-Type','application/json')
   else:
    data=bytes(Handler.sample_items)
    self.send_header('Content-Type','application/octet-stream')
   self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if self.path in ('/conversion/status','/conversion/result','/conversion/redirect'):
   if self.path.endswith('redirect'):
    self.send_response(302);self.send_header('Location','/conversion/result');self.end_headers();return
   if self.path.endswith('result'):
    data=bytes([0,21,255,1,2,3]);kind='application/octet-stream'
   else:
    Handler.observations+=1
    data=json.dumps(dict(stage='ready' if Handler.observations>1 else 'queued',requests=Handler.submissions)).encode()
    kind='application/json'
   self.send_response(200);self.send_header('Content-Type',kind);self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if self.path == '/site-memory/reset':
   self.send_response(200);self.send_header('Set-Cookie','orvlet_memory_fixture=; Max-Age=0; Path=/site-memory');self.end_headers()
   self.wfile.write(b'<html><body>Ready</body></html>');return
  if self.path.startswith('/site-memory/favorites') and 'orvlet_memory_fixture=ready' not in self.headers.get('Cookie',''):
   self.send_response(302);self.send_header('Location','/site-memory/login');self.end_headers();return
  if self.path.startswith('/blocked-source'):
   self.send_response(403);self.send_header('Content-Type','text/html');self.end_headers()
   self.wfile.write(b'<html><head><title>Access denied</title></head><body>Access denied</body></html>');return
  if self.path.startswith('/deferred-reading'):
   value='second' if 'second' in self.path else 'first'
   data=('<html><body><output id="reading"></output><img src="/slow-image?'+value+'"><script>setTimeout(()=>document.querySelector("#reading").textContent="'+value+'",150)</script></body></html>').encode();kind='text/html'
  elif self.path == '/site-memory/login':
   data=b'<html><body><main><form><input type="password" placeholder="Password"></form></main></body></html>';kind='text/html'
  elif self.path.startswith('/site-memory/favorites'):
   data=b'<html><body><main><h1>Saved articles</h1><p>First saved article</p><a href="/site-memory/logout">Sign out</a></main></body></html>';kind='text/html'
  elif self.path == '/site-memory/article':
   data=b'<html><body><main><h1>Public article</h1><a href="/site-memory/login">Sign in</a></main></body></html>';kind='text/html'
  elif self.path.startswith('/slow-image'):
   time.sleep(3);data=b'';kind='image/png'
  elif self.path == '/session-player':
   data=HTML.replace('src="/tone.wav"','preload="auto" src="/silence.wav"').encode();kind='text/html'
  elif self.path == '/silence.wav':
   buf=io.BytesIO()
   with wave.open(buf,'wb') as f:
    f.setparams((1,2,22050,0,'NONE','not compressed'));f.writeframes(bytes(22050*2*20))
   data=buf.getvalue();kind='audio/wav'
  elif self.path.startswith(('/tone.wav','/short-tone.wav')):
   buf=io.BytesIO()
   with wave.open(buf,'wb') as f:
    f.setparams((1,2,22050,0,'NONE','not compressed'));f.writeframes(array.array('h',[int(1000*math.sin(i*2*math.pi*220/22050))for i in range(132300 if self.path.startswith('/short-tone.wav') else 441000)]).tobytes())
   data=buf.getvalue();kind='audio/wav'
  elif self.path.startswith('/playback-end'):
   tag='video' if 'video' in self.path else 'audio'
   data=('<html><head><title>Playback end fixture</title></head><body><'+tag+' controls src="/short-tone.wav"></'+tag+'></body></html>').encode();kind='text/html'
  elif self.path.startswith('/fresh-data'):
   Handler.fresh_reads+=1
   data=('<html><head><title>Reading '+str(Handler.fresh_reads)+'</title></head><body><output id="value">'+str(Handler.fresh_reads)+'</output></body></html>').encode();kind='text/html'
  elif self.path.startswith('/data-form'):
   data=b'<html><head><title>Reference converter</title></head><body><main><form><select id="base"><option selected>HKD</option><option>USD</option></select><input id="amount" type="number" value="56"><select id="quote"><option selected>CNY</option><option>EUR</option></select><input id="converted" type="text" readonly value="47.60"><span id="updated">Daily reference</span><input id="private" type="password" value="synthetic-private"></form></main><nav><a href="/other"><span id="suggestion">USD</span></a></nav></body></html>';kind='text/html'
  elif self.path.startswith('/qualifier'):
   city='Beijing' if 'city=Beijing' in self.path else 'New York'
   data=('<html><head><title>Clock</title></head><body><main><h1 id="place">Time in '+city+'</h1><output id="clock">14:30:05</output></main><nav><a href="/qualifier?city=Beijing"><span id="suggestion">Beijing</span></a></nav></body></html>').encode();kind='text/html'
  elif self.path.startswith('/live-reading'):
   data=b'<html><head><title>Live status</title></head><body><h1 id="place">Test location</h1><output id="reading" style="font-size:50px">10:00:00</output><audio src="/tone.wav" preload="auto" style="display:none"></audio><script>let n=0;setInterval(()=>document.querySelector("#reading").textContent="10:00:"+String(++n).padStart(2,"0"),1000)</script></body></html>';kind='text/html'
  else:data=HTML.encode();kind='text/html'
  # Serve media byte ranges for real WebKit seeking and replay.
  partial=re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers.get('Range','')) if kind=='audio/wav' else None
  total=len(data)
  if partial:
   start=int(partial[1]);end=min(int(partial[2]) if partial[2] else total-1,total-1)
   data=data[start:end+1];self.send_response(206);self.send_header('Content-Range',f'bytes {start}-{end}/{total}')
  else:self.send_response(200)
  if kind=='audio/wav':self.send_header('Accept-Ranges','bytes')
  self.send_header('Content-Type',kind);self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
 def do_POST(self):
  if self.path=='/ticket':
   body=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
   if body.get('seat')!='B6' or not isinstance(body.get('code'),str):self.send_error(422);return
   Handler.tickets[body['code']]=0
   Handler.ticket_submissions+=1
   # Simulate loss of the acknowledgement after the service committed.
   self.close_connection=True
   self.connection.shutdown(2)
   self.connection.close()
   return
  if self.path == '/measurements/task':
   items=json.loads(self.rfile.read(int(self.headers['Content-Length']))).get('samples')
   if not isinstance(items,list) or not items or not all(type(n)==int and 0<=n<256 for n in items):self.send_error(422);return
   Handler.sample_polls=0;Handler.sample_items=items
   self.send_response(202);self.send_header('Location','/measurements/task/status')
   self.send_header('Content-Length','0');self.end_headers();return
  if self.path == '/conversion/start':
   payload=self.rfile.read(int(self.headers['Content-Length']))
   if not json.loads(payload).get('items'):self.send_error(422);return
   Handler.submissions+=1;Handler.observations=0
   data=json.dumps(dict(accepted=Handler.submissions)).encode()
   self.send_response(202);self.send_header('Location','/conversion/status');self.send_header('Retry-After','0')
   self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  request=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if self.path == '/key-check/v1/chat/completions' or (self.path == '/api-wire/task-memory/v1/chat/completions'
      and [t['function']['name'] for t in request.get('tools', [])] == ['connection_check']):
   if self.headers.get('Authorization') != 'Bearer fixture-verified':
    self.send_error(401);return
   if ('fixture-' in json.dumps(request) or request.get('model') != 'gpt-6.2-sol'
       or request.get('service_tier') != 'default' or request['tools'][0]['function']['name'] != 'connection_check'):
    self.send_error(422);return
   call={'id':'probe','type':'function','function':{'name':'connection_check','arguments':json.dumps({'ok':True})}}
   data=json.dumps({'choices':[{'message':{'role':'assistant','tool_calls':[call]},'finish_reason':'tool_calls'}]}).encode()
   self.send_response(200);self.send_header('Content-Type','application/json')
   self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if self.path == '/card-provider/v1/chat/completions':
   account={'Bearer fixture-personal':'personal','Bearer fixture-saved':'saved'}.get(self.headers.get('Authorization'))
   if not account or 'fixture-' in json.dumps(request) or request['model'] != 'gpt-6.2-sol':
    self.send_error(401);return
   turns=sum(m['role']=='user' for m in request['messages'])
   reply=f'{account} turn {turns}'
   if request.get('stream'):
    event={'choices':[{'delta':{'content':reply},'finish_reason':'stop'}]}
    self.send_response(200);self.send_header('Content-Type','text/event-stream');self.end_headers()
    self.wfile.write(('data: '+json.dumps(event)+'\n\ndata: [DONE]\n\n').encode());return
   response={'choices':[{'message':{'role':'assistant','content':reply},'finish_reason':'stop'}]}
   data=json.dumps(response).encode()
   self.send_response(200);self.send_header('Content-Type','application/json')
   self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if self.path == '/local-tools':
   method=request['method']
   if method!='initialize' and (self.headers.get('Mcp-Session-Id')!='fixture' or self.headers.get('MCP-Protocol-Version')!='2025-06-18'):
    self.send_error(400);return
   if method=='notifications/initialized':
    self.send_response(202);self.end_headers();return
   if method=='initialize':
    result={'protocolVersion':'2025-06-18','capabilities':{'tools':{}},'serverInfo':{'name':'Fixture','version':'1'}}
   elif method=='tools/list':
    result={'tools':[{'name':'fixture_scale','inputSchema':{'type':'object','properties':{'n':{'type':'integer'}},'required':['n']}}]}
   elif method=='tools/call' and request['params']['name']=='fixture_scale':
    result={'structuredContent':{'output':request['params']['arguments']['n']*7},'content':[]}
   else:self.send_error(400);return
   data=json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}).encode()
   event=method=='tools/call'
   if event:data=b'data: '+data+b'\n\n'
   self.send_response(200);self.send_header('Mcp-Session-Id','fixture')
   self.send_header('Content-Type','text/event-stream' if event else 'application/json')
   self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  if self.path.startswith('/spend-fallback/') and request.get('stream'):
   data=json.dumps({'error':{'message':'Streaming unsupported'}}).encode()
   self.send_response(400);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
   return
  if self.path.startswith('/stream-finished/'):
   assert request.get('stream'), 'Expected streaming request'
   self.send_response(200);self.send_header('Content-Type','text/event-stream');self.end_headers()
   event={'choices':[{'delta':{'content':'complete'},'finish_reason':'stop'}]}
   try:
    self.wfile.write(('data: '+json.dumps(event)+'\n\n').encode());self.wfile.flush()
    if request.get('stream_options',{}).get('include_usage'):
     tail={'choices':[],'usage':{'prompt_tokens':800,'completion_tokens':100,'prompt_tokens_details':{'cached_tokens':400}}}
     self.wfile.write(('data: '+json.dumps(tail)+'\n\ndata: [DONE]\n\n').encode());return
    for _ in range(40):
     self.wfile.write(b': heartbeat\n\n');self.wfile.flush();time.sleep(0.05)
   except (BrokenPipeError,ConnectionResetError): pass
   return
  if self.path.startswith('/heartbeat/'):
   if request.get('stream'):
    self.send_response(200);self.send_header('Content-Type','text/event-stream');self.end_headers()
    try:
     for _ in range(40):
      self.wfile.write(b': heartbeat\n\n');self.wfile.flush();time.sleep(0.05)
    except (BrokenPipeError,ConnectionResetError): pass
   else:
    data=json.dumps({'choices':[{'message':{'role':'assistant','content':'recovered'}}]}).encode()
    self.send_response(200);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
   return
  if self.path.startswith('/api-wire/'):
   try: status,result=model_api_response(self.path,request,self.headers)
   except (AssertionError,KeyError,TypeError) as error: status,result=422,{'error':{'message':'Wire fixture rejected request: '+str(error)}}
   data=json.dumps(result).encode();self.send_response(status);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
   return
  if self.path.startswith('/slow/'):
   time.sleep(2)
  if self.path.startswith('/ownership/'):
   context=json.loads(next(m['content'].removeprefix('Request context: ') for m in request['messages'] if m.get('content','').startswith('Request context: ')))
   assert context['routeResolved'] is False and context['resolvedTaskID']=='', 'Advisory target was locked'
   assert len(context['tasks'])==2 and context['suggestedTaskID'], 'Competing purposes must remain visible'
   assert not any(m.get('content','').startswith(('Recent task conversation:', 'Task state:')) for m in request['messages']), 'Wrong owner contaminated planning context'
   properties=request['tools'][0]['function']['parameters']['properties']
   assert 'targetTaskID' in properties and None in properties['targetTaskID']['enum'], 'Interpreter must be allowed to choose a new task'
   music='放另一首歌' in request['messages'][-1]['content']
   target=next(t['id'] for t in context['tasks'] if t['media']) if music else None
   intent={'kind':'general','route':'web' if music else 'api','behavior':'snapshot','taskAction':'perform','requiresFreshData':True,'targetTaskID':target,'requirements':[],'reuse':None,'goals':['Play another song' if music else 'Check tomorrow weather'],'steps':[],'stepsComplete':False}
   intent={k:v for k,v in intent.items() if k in properties}
   result={'choices':[{'message':{'role':'assistant','tool_calls':[{'id':'ownership','type':'function','function':{'name':'interpret_request','arguments':json.dumps(intent)}}]}}]}
  elif self.path.startswith('/planning/'):
   context=json.loads(next(m['content'].removeprefix('Request context: ') for m in request['messages'] if m.get('content','').startswith('Request context: ')))
   method=context['methods'][0]
   assert 'inputs' in method and 'sourceFields' in method
   assert context['routeResolved'] is False and context['tasks'], 'Advisory ownership needs a purpose check'
   assert len(json.dumps(request).encode()) < 20000, 'Initial request exceeded the fixture budget'
   state={'amount':'100','fromCurrency':'USD','toCurrency':'CNY'}
   intent={'goals':['Convert the requested amount using current reference rates'],'kind':'general','route':'api','requiresFreshData':True,'targetTaskID':context['tasks'][0]['id'], 'behavior':'snapshot','taskAction':'perform','summary':'Converting amount','playbackIntent':'none','needsBrowserContext':False,'contextDetail':'state','timerSeconds':None,'reuse':{'id':method['id'],'state':state},
    'requirements':[{'label':'base','anyOf':['USD']},{'label':'quote','anyOf':['CNY']}],
    'steps':[], 'stepsComplete':True}
   allowed=request['tools'][0]['function']['parameters']['properties']
   intent={k:v for k,v in intent.items() if k in allowed}
   result={'choices':[{'message':{'role':'assistant','tool_calls':[{'id':'plan','type':'function','function':{'name':'interpret_request','arguments':json.dumps(intent)}}]}}]}
  elif self.path.startswith('/required-tool/'):
   forced=request.get('tool_choice')=={'type':'function','function':{'name':'interpret_request'}} and request.get('parallel_tool_calls') is False
   message={'role':'assistant','content':'I can help with that.'}
   if forced: message={'role':'assistant','tool_calls':[{'id':'intent','type':'function','function':{'name':'interpret_request','arguments':json.dumps({'kind':'general','playbackIntent':'play'})}}]}
   result={'choices':[{'message':message}]}
  elif self.path.endswith('/systemone') and 'route' in request['questions']:
   answers={}
   for name,q in request['questions'].items():
    selected={'route':'task_0' if 'task_0' in q['criteria'] else 'new','budget':'low','control':'pause','capability':'control',
              'instance':'automatic','family':'control','group':'single','delivery':'unspecified','cardScope':'ordinary'}[name]
    answers[name]={'type':'choice','choice':selected,'confidence':1,'probabilities':{k:1 if k==selected else 0 for k in q['criteria']}}
   result={'answers':answers}
  elif self.path.endswith('/systemone'):
   result={'answers':{k:{'type':'noul','noul':.95 if k=='audio' else .1}for k in request['questions']}}
  else:
   plan={'components':[
    {'kind':'media'},
    {'kind':'transport','actions':[{'label':'Play / pause','icon':'playpause.fill','binding':{'action':'media','operation':'toggle'}},{'label':'Next','icon':'forward.end.fill','binding':{'action':'click','role':'button','name':'Next item'}}]},
    {'kind':'slider','valueSource':'mediaTime','binding':{'action':'media','operation':'seek'}},
    {'kind':'input','label':'Search','binding':{'action':'type','role':'input','name':'Search library'},'submit':{'action':'click','role':'button','name':'Search'}}
   ],'width':350,'height':280}
   plan['markup']={'html':'<section><h2 data-bind="title"></h2><small data-bind="status"></small><button data-action="toggle" data-bind="toggleLabel"></button><button data-action="next">Next</button><input data-field="search" placeholder="Search library"><button data-action="search">Search</button></section>','compactHTML':'<div><button data-action="expand" data-bind="title"></button><button data-action="toggle" data-bind="toggleLabel"></button></div>','css':'section{display:grid;gap:8px}div{display:flex;gap:8px}','height':150}
   plan['actions']=[{'id':'toggle','binding':{'action':'media','operation':'toggle'}},{'id':'next','binding':{'action':'click','role':'button','name':'Next item'}},{'id':'search','binding':{'action':'type','role':'input','name':'Search library'},'submit':{'action':'click','role':'button','name':'Search'}}]
   result={'choices':[{'message':{'role':'assistant','content':json.dumps(plan)}}]}
  data=json.dumps(result).encode();self.send_response(200);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
if __name__=='__main__':ThreadingHTTPServer(('127.0.0.1',19244),Handler).serve_forever()
