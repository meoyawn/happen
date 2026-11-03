part of '../storage.dart';
const architecture='codex';
extension _NativeSession on TaskStore {
  void initializeNative() {
    native=CodexSqlite(db,taskId);
    final columns=db.select('PRAGMA table_info(rollout_lines)').map((row)=>row['name']).toSet();
    if(!columns.contains('happen_context')) {
      db.execute('ALTER TABLE rollout_lines ADD COLUMN happen_context TEXT');
      db.execute('ALTER TABLE rollout_lines ADD COLUMN happen_seq INTEGER');
    }
  }
  void prepareNative() {native.projectAfterCanonicalCommit();}
  List<Json> nativeContext({required int after}) => [
    for(final row in db.select('SELECT happen_context FROM rollout_lines WHERE happen_seq >= ? AND happen_context IS NOT NULL ORDER BY ordinal',[after]))
      ...(jsonDecode(row['happen_context'] as String) as List).map(jsonObject),
  ];
  void persistNative(List<Json> records,Json changes,Json next) {
    final calls=jsonObject(next['codexCalls'] ?? {});
    var transaction=false,recorded=false;
    void begin() {
      if(transaction)return;
      db.execute('BEGIN');transaction=true;
    }
    try {
      for(final record in records) {
        final data=jsonObject(record['data']),type=record['type'];
        final items=contextItems(record),lines=<Json>[];
        final timestamp=record['created_at'] as String,now=DateTime.parse(timestamp).millisecondsSinceEpoch;
        final turn=next['turnID'] as String? ?? '$taskId:initial';
        Json event(String type,Json data) => {'type':'event_msg','payload':{'type':type,'turn_id':turn,...data}};
        Json completed(Json item,{int? started}) => event('item_completed',{
          'thread_id':taskId,'item':item,'started_at_ms':started ?? now,'completed_at_ms':now});
        if(type == 'task.created')lines.add({'type':'session_meta','payload':{
          'id':taskId,'timestamp':timestamp,'cwd':data['cwd'],'originator':'happen-cli',
          'cli_version':'0.1.0','source':'exec','model_provider':data['provider'],'history_mode':'paginated'}});
        if(type == 'turn.started')lines.add(event('task_started',{'started_at':now~/1000}));
        for(final item in items) {
          final value=ConversationItem.fromJson(item);
          final wire=gptInput([value]);
          for(final response in wire)lines.add({'type':'response_item','payload':response});
          if(value.role == 'user' && value.native['harness'] == null) {
            lines.add(completed({'type':'UserMessage','id':value.id,
              'content':[for(final part in value.content)if(part['type'] == 'text'){'type':'text','text':part['text'],'text_elements':[]}]}));
          }
          if(value.role == 'assistant') {
            final text=value.content.where((p)=>p['type'] == 'text').map((p)=>p['text']).join('\n');
            if(text.isNotEmpty)lines.add(completed({'type':'AgentMessage','id':value.id,
              'content':[{'type':'Text','text':text}],'phase':value.calls.isEmpty ? 'final_answer':'commentary'}));
            final reasoning=value.content.where((p)=>p['type'] == 'reasoning').map((p)=>p['text']).toList();
            if(reasoning.isNotEmpty)lines.add(completed({'type':'Reasoning','id':value.id,'summary_text':reasoning,'raw_content':[]}));
          }
        }
        if(type == 'host_tool.started') {
          calls[data['id'] as String]={'name':data['name'],'arguments':data['arguments'],'started':now};
        }
        if(type == 'host_tool.completed') {
          final call=jsonObject(calls.remove(data['id']) ?? {}),name=call['name'] as String? ?? '';
          final mcp=RegExp(r'^mcp__(.*?)__(.+)$').firstMatch(name);
          final pieces=name.split('.');
          final server=mcp?.group(1) ?? (pieces.length > 1 ? pieces.first:null);
          final tool=mcp?.group(2) ?? (pieces.length > 1 ? pieces.skip(1).join('.'):null);
          final output=data['output'];
          final result=output is Map ? jsonObject(output):
            {'content':[{'type':'text','text':output is String ? output:jsonEncode(output)}],'isError':false};
          final duration=now-(call['started'] as int? ?? now);
          if(server != null && tool != null)lines.add(completed({'type':'McpToolCall','id':data['id'],'server':server,
            'tool':tool,'arguments':call['arguments'],
            'status':data.containsKey('error') ? 'failed':'completed',
            if(data.containsKey('error'))'error':{'message':data['error'].toString()}
            else 'result':result,'duration':{'secs':duration~/1000,'nanos':(duration%1000)*1000000}},started:call['started'] as int?));
        }
        if(type == 'turn.completed' || type == 'turn.failed' || type == 'turn.cancelled') {
          lines.add(event(type == 'turn.cancelled' ? 'turn_aborted':'task_complete',{
            'completed_at':now~/1000,if(type == 'turn.failed')'error':{'message':data['error'].toString()}}));
        }
        if(lines.isNotEmpty) {
          begin();recorded=true;
          final first=(db.select('SELECT coalesce(max(ordinal),-1)+1 AS n FROM rollout_lines').single['n'] as int);
          native.record(lines,timestamp:timestamp);
          if(items.isNotEmpty) {
            // The SQLite translation stores the provider-neutral reconstruction
            // beside the canonical RolloutLine, not as an invented rollout type.
            db.execute('UPDATE rollout_lines SET happen_context=?,happen_seq=? WHERE ordinal IS ?',
              [jsonEncode(items),record['seq'],first]);
          }
        } else if(items.isNotEmpty)throw StateError('Context has no native rollout record');
      }
      next['codexCalls']=calls;
      // Match paginated rollout filtering: notifications such as MCP begin,
      // model start and streaming deltas do not create canonical writes.
      // Their small routing state joins the next retained record's transaction.
      if(recorded || changes.isNotEmpty) {
        begin();persistRuntime(next,changes);db.execute('COMMIT');
      }
    } catch(_) {if(transaction)db.execute('ROLLBACK');rethrow;}
    if(recorded)native.projectAfterCanonicalCommit();
  }
}
