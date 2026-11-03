part of '../storage.dart';
const architecture='pi';
extension _NativeSession on TaskStore {
  void initializeNative() {
    native=DurableSqlite(db);
    if(native.record('conversations',1) == null)native.commit([[{'type':'conversation','value':{'id':1}}]]);
    for(final (kind,version,value) in [('pi.live',3,<String,dynamic>{}),('pi.usage',1,<String,dynamic>{'models':{},'tools':{}})]) {
      if(native.findDocument({'kind':kind,'scope':{'kind':'conversation','conversationId':1}}) == null) {
        native.commit([[{'type':'document.create','record':{'id':native.mintId(),'kind':kind,
          'scope':{'kind':'conversation','conversationId':1},'history':'latest','fork':'initial'},
          'content':{'kind':'base','version':version,'value':value}}]]);
      }
    }
  }
  void prepareNative() {}
  List<Json> nativeContext({required int after}) => [
    for(final row in db.select(r"""SELECT json_extract(record,'$.data.happenItems') AS items FROM entries
      WHERE json_extract(record,'$.data.happenSeq') >= ? ORDER BY id""",[after]))
      ...((jsonDecode(row['items'] as String)) as List).map(jsonObject),
  ];
  void persistNative(List<Json> records,Json changes,Json next) {
    final writes=<Json>[],execute=<Json>[];
    final tasks=jsonObject(next['piTasks'] ?? {}),nestedDocs=jsonObject(next['piNestedDocs'] ?? {});
    final callIDs=jsonObject(next['piCallIDs'] ?? {});
    final liveRecord=native.findDocument({'kind':'pi.live','scope':{'kind':'conversation','conversationId':1}})!;
    final live=jsonObject(native.document(liveRecord['id'] as int)!['value']);
    final tools=(live['tools'] as List? ?? []).map(jsonObject).toList();
    final nested=(live['nestedTools'] as List? ?? []).map(jsonObject).toList();
    int? assistantEntry=next['piAssistantEntry'] as int?;
    Json? lookupTask(String call) {
      final id=tasks[call] as int?;
      return id == null ? null:native.record('tasks',id);
    }
    for(final record in records) {
      final type=record['type'],data=jsonObject(record['data']),items=contextItems(record);
      final now=DateTime.parse(record['created_at'] as String).millisecondsSinceEpoch;
      for(final item in items) {
        for(final part in item['content'] as List? ?? []) {
          if(part['type'] != 'tool_call')continue;
          final providerID=part['native']?['gpt']?['id'] as String?;
          callIDs[part['id'] as String]=providerID == null ? part['id']:'${part['id']}|$providerID';
        }
      }
      int? entryID;
      if(items.isNotEmpty) {
        entryID=native.mintId();
        final role=items.first['role'];
        final kind=type == 'context.compacted' ? 'pi.compaction':
          role == 'assistant' ? 'pi.assistant':role == 'tool' ? 'pi.tool-result':
          role == 'user' ? 'pi.user':'pi.system';
        writes.add({'type':'entry','value':{'id':entryID,'conversationId':1,'kind':kind,
          'model':type == 'model.completed' ? [_piAssistant(items,now,
            jsonObject(changes['config'] ?? metadata('config') ?? {}),jsonObject(data['usage'] ?? {}))]:
            [for(final item in items)..._piMessages(item,now,jsonObject(changes['config'] ?? metadata('config') ?? {}),callIDs)],
          'data':{'happenSeq':record['seq'],'happenItems':items,if(kind == 'pi.tool-result')'diagnostics':[]},
          if(type == 'context.compacted')'head':entryID}});
        if(role == 'assistant')assistantEntry=entryID;
      }
      if(type == 'model.started') {
        live['generation']={'attempt':1};tools.clear();nested.clear();
      }
      if(type == 'model.completed') {
        live.remove('generation');
        final usageDoc=native.findDocument({'kind':'pi.usage','scope':{'kind':'conversation','conversationId':1}})!;
        final usageState=jsonObject(native.document(usageDoc['id'] as int)!['value']);
        final config=jsonObject(changes['config'] ?? metadata('config') ?? {});
        final key='${config['provider']}/${config['model']}';
        final usage=_piUsage(jsonObject(data['usage'] ?? {}));
        final models=jsonObject(usageState['models']);
        final previous=jsonObject(models[key] ?? {});
        models[key]={for(final name in ['input','output','cacheRead','cacheWrite','totalTokens','reasoning'])
          name:(previous[name] as num? ?? 0)+(usage[name] as num? ?? 0),'cost':usage['cost']};
        usageState['models']=models;
        writes.add({'type':'document.change','id':usageDoc['id'],'content':{'kind':'base','version':1,'value':usageState}});
      }
      if(type == 'tool.started' || type == 'host_tool.started') {
        final isNested=type == 'host_tool.started',call=(isNested ? data['id']:data['call_id']) as String;
        if(tasks.containsKey(call))continue;
        final taskID=native.mintId(),parentCall=data['parent_call_id'] as String?;
        final parent=parentCall == null ? null:lookupTask(parentCall);
        final arguments=_toolArguments(isNested ? data['arguments']:data['input']);
        final name=data['name'] as String;
        final input=<String,dynamic>{
          'kind':isNested ? 'nested':'model',
          if(isNested)...{'parent':parent?['id'] ?? taskID,'parentCallId':callIDs[parentCall] ?? parentCall ?? call,'key':call,
            'call':{'type':'toolCall','id':call,'name':name,'arguments':arguments}}
          else ...{'assistant':assistantEntry ?? 1,'callId':callIDs[call] ?? call},
        };
        final task=<String,dynamic>{'id':taskID,'conversationId':1,'kind':'pi.tool','version':3,'input':input,
          'owner':{'conversationId':1,if(parent != null)'taskId':parent['id']},
          'background':false,'abortRequested':false,'state':{'status':'pending','checkpoint':{'phase':'call'}}};
        tasks[call]=taskID;
        writes.add({'type':'task','value':task});
        execute.add({'type':'task','value':{...task,'startedAt':now,'state':{'status':'running','checkpoint':{
          'phase':'execute','arguments':arguments,'replay':'unsafe'}}}});
        if(isNested) {
          final documentID=native.mintId();nestedDocs[call]=documentID;
          writes.add({'type':'document.create','record':{'id':documentID,'kind':'pi.tool.nested-call',
            'key':call,'scope':{'kind':'task','taskId':parent?['id'] ?? taskID}},
            'content':{'kind':'base','version':1,'value':{'taskId':taskID}}});
          nested.add({'callId':call,'name':name,'taskId':taskID,'parentCallId':callIDs[parentCall] ?? parentCall ?? call,
            'parentTaskId':parent?['id'] ?? taskID,'arguments':arguments,'status':'pending'});
          if(parent != null)writes.add({'type':'task','value':{...parent,
            'memos':{...jsonObject(parent['memos'] ?? {}),'pi.tool.madeNestedCalls':true}}});
        } else {tools.add({'callId':callIDs[call] ?? call,'name':name,'taskId':taskID,'status':'pending'});}
      }
      if(type == 'host_tool.completed' || type == 'tool.completed') {
        final calls=type == 'host_tool.completed' ? [data['id'] as String]:
          [for(final part in data['item']?['content'] as List? ?? [])if(part['type'] == 'tool_result')part['call_id'] as String];
        for(final call in calls) {
          final task=lookupTask(call);if(task == null)continue;
          final isNested=task['input']['kind'] == 'nested';
          writes.add({'type':'task','value':{...task,'endedAt':now,'state':{'status':'terminal','outcome':{
            'status':data['cancelled'] == true ? 'aborted':data.containsKey('error') ? 'failed':'completed',
            if(data.containsKey('error'))'error':{'message':data['error'].toString()},
            'result':isNested ? {'kind':'nested'}:{'kind':'model','entryId':entryID}}}}});
          for(final slot in [...tools,...nested]) {
            if(slot['taskId'] == task['id']) {
              slot['status']='done';
              if(isNested)slot['summary']={'isError':data.containsKey('error') || data['cancelled'] == true};
              else slot['entry']=entryID;
            }
          }
          if(isNested) {
            writes.add({'type':'document.change','id':nestedDocs[call],
              'content':{'kind':'delta','version':1,'ops':[
                ['s',['result'],{'taskId':task['id'],'structuredOutput':data['output'],
                  'isError':data.containsKey('error') || data['cancelled'] == true,'diagnostics':[
                    if(data.containsKey('error')){'severity':'error','message':data['error'].toString()},
                  ]}],
              ]}});
          } else {
            // Task-scoped nested results retire with their parent, exactly as in
            // Durable. They never become a growing transcript or live blob.
            for(final doc in db.select("SELECT id FROM documents WHERE scope_kind IS 'task' AND owner_id IS ? AND retired_at IS NULL",[task['id']])) {
              writes.add({'type':'document.retire','id':doc['id']});
            }
            nested.removeWhere((slot)=>slot['parentTaskId'] == task['id']);
          }
          tasks.remove(call);nestedDocs.remove(call);callIDs.remove(call);
        }
      }
    }
    live['tools']=tools;if(nested.isEmpty) {live.remove('nestedTools');}else {live['nestedTools']=nested;}
    final idle=live['generation'] == null && ![...tools,...nested].any((slot)=>slot['status'] == 'running');
    writes.add({'type':'document.change','id':liveRecord['id'],'content':idle ?
      {'kind':'base','version':3,'value':live}:{'kind':'delta','version':3,'ops':[['r',live]]}});
    next['piTasks']=tasks;next['piNestedDocs']=nestedDocs;next['piAssistantEntry']=assistantEntry;next['piCallIDs']=callIDs;
    db.execute('BEGIN');
    try {
      final result=native.applyBatches([writes]);
      if(result['stored'] != 1)throw StateError('Durable commit refused: ${result['refused']}');
      persistRuntime(next,changes);db.execute('COMMIT');
    } catch(_) {db.execute('ROLLBACK');rethrow;}
    if(execute.isNotEmpty) {
      final running=jsonObject(jsonDecode(jsonEncode(live)));
      for(final slot in [...running['tools'] as List,...running['nestedTools'] as List? ?? []]) {
        if(slot['status'] == 'pending')slot['status']='running';
      }
      final result=native.commit([[...execute,{'type':'document.change','id':liveRecord['id'],
        'content':{'kind':'delta','version':3,'ops':[['r',running]]}}]]);
      if(result['stored'] != 1)throw StateError('Durable execution checkpoint refused');
    }
  }
}
Json _toolArguments(Object? input) {
  if(input is Map)return jsonObject(input);
  if(input is String) {try {final parsed=jsonDecode(input);if(parsed is Map)return jsonObject(parsed);} on FormatException { }}
  return {'code':input ?? ''};
}
List<Json> _piMessages(Json item,int now,Json config,[Json callIDs=const {}]) {
  final role=item['role'],parts=(item['content'] as List? ?? []).map(jsonObject).toList();
  if(role == 'tool')return [
    for(final part in parts)if(part['type'] == 'tool_result'){'role':'toolResult','toolCallId':callIDs[part['call_id']] ?? part['call_id'],
      'toolName':part['name'],'content':[{'type':'text','text':part['output']}],'isError':part['is_error'] == true,'timestamp':now},
  ];
  final provider=jsonObject(item['native']?['gpt'] ?? {});
  final reasoning=parts.where((part)=>part['type'] == 'reasoning').toList();
  final signature=provider['type'] == 'reasoning' ?
    gptInput([ConversationItem.fromJson(item)]).single:null;
  final content=<Json>[
    if(reasoning.isNotEmpty) {'type':'thinking',
      'thinking':reasoning.map((part)=>part['text']).join('\n\n'),
      if(signature != null)'thinkingSignature':jsonEncode(signature)},
    for(final part in parts)
      if(part['type'] == 'text'){'type':'text','text':part['text'],
        if(role == 'assistant' && provider['id'] is String)'textSignature':jsonEncode({
          'v':1,'id':provider['id'],if(provider['phase'] != null)'phase':provider['phase']})}
      else if(part['type'] == 'tool_call'){'type':'toolCall',
        'id':part['native']?['gpt']?['id'] == null ? part['id']:'${part['id']}|${part['native']['gpt']['id']}',
        'name':part['name'],'arguments':_toolArguments(part['input']),if(part['namespace'] != null)'namespace':part['namespace']},
  ];
  return [{'role':role == 'assistant' ? 'assistant':role == 'user' ? 'user':'system','content':content,'timestamp':now,
    if(role == 'assistant')...{'api':'openai-codex-responses','provider':config['provider'] ?? 'openai',
      'model':config['model'] ?? 'gpt-6.1-terra','stopReason':parts.any((p)=>p['type'] == 'tool_call') ? 'toolUse':'stop',
      'usage':{'input':0,'output':0,'cacheRead':0,'cacheWrite':0,'totalTokens':0,'cost':{'input':0,'output':0,'cacheRead':0,'cacheWrite':0,'total':0}}}}];
}
Json _piUsage(Json usage) {
  final input=usage['input_tokens'] as num? ?? 0,output=usage['output_tokens'] as num? ?? 0;
  final read=usage['cached_input_tokens'] as num? ?? 0,write=usage['cache_write_tokens'] as num? ?? 0;
  return {'input':(input-read-write).clamp(0,double.maxFinite),'output':output,'cacheRead':read,'cacheWrite':write,
    'totalTokens':input+output,'reasoning':usage['reasoning_tokens'] ?? 0,
    'cost':{'input':0,'output':0,'cacheRead':0,'cacheWrite':0,'total':0}};
}
Json _piAssistant(List<Json> items,int now,Json config,Json usage) {
  final messages=[for(final item in items)..._piMessages(item,now,config)];
  final content=[for(final message in messages)...message['content'] as List];
  return {...messages.first,'content':content,'usage':_piUsage(usage),
    'stopReason':content.any((p)=>p['type'] == 'toolCall') ? 'toolUse':'stop'};
}
