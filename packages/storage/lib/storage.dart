import 'dart:convert';
import 'dart:io';

import 'package:ai/ai.dart';
import 'package:protocol/protocol.dart';
import 'package:telemetry/telemetry.dart';
import 'src/codex_native.dart';
import 'package:openai/openai.dart' show gptInput;

export 'src/owner.dart' show startStore,importHistory;
export 'src/session_reader.dart' show readSession,listSessions;

part 'src/native_adapter.dart';

/// One owner and one WAL SQLite database per session. These experimental
/// branches implement CLI execution and resumption with the reference backend.
class TaskStore {
  TaskStore(this.directory,this.taskId,{bool create=true,bool inMemory=false}) {
    validateTaskId(taskId);
    final folder=Directory('$directory/tasks/$taskId');
    if(!inMemory && !create && !File('${folder.path}/history.sqlite').existsSync()) {
      throw StateError('Task does not exist: $taskId');
    }
    if(!inMemory)folder.createSync(recursive:true);
    db=openTracedDatabase(inMemory ? ':memory:':'${folder.path}/history.sqlite');
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('PRAGMA synchronous=NORMAL');
    db.execute('PRAGMA foreign_keys=ON');
    db.execute('PRAGMA cache_size=-512');
    db.execute('PRAGMA busy_timeout=0');
    db.execute('''CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL) STRICT;
      CREATE TABLE IF NOT EXISTS happen_runtime(singleton INTEGER PRIMARY KEY CHECK(singleton IS 1),data TEXT NOT NULL) STRICT;
      CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY,value TEXT NOT NULL,time_created INTEGER NOT NULL,time_updated INTEGER NOT NULL) STRICT;''');
    final row=db.select('SELECT data FROM happen_runtime').firstOrNull;
    state=row == null ? {'sourceSeq':0,'eventSeq':0,'window':'$taskId:0','pendingInputs':<String,dynamic>{}} :
      jsonObject(jsonDecode(row['data'] as String));
    _instructions=metadata('_instructions') as String?;
    initializeNative();
  }
  final String directory,taskId;
  late final TracedDatabase db;
  late Json state;
  String? _instructions;
  late final CodexSqlite native;
  bool closed=false;
  void close() {if(closed)return;closed=true;db.close();}
  int get lastSequence => state['sourceSeq'] as int;
  Object? metadata(String key) {
    final row=db.select('SELECT value FROM metadata WHERE key IS ?',[key]).firstOrNull;
    return row == null ? null:jsonDecode(row['value'] as String);
  }
  Json append(String type,Json data,{Json metadata=const {}}) =>
      appendBatch([{'type':type,'data':data}],metadata:metadata).single;
  List<Json> appendBatch(List<Json> values,{Json metadata=const {}}) => traceSync('storage.commit',() {
    if(values.isEmpty)throw const FormatException('Empty history transaction');
    // Validate the complete caller batch before a backend can admit a tool.
    for(final value in values) {
      final type=requiredString(value,'type');jsonEncode(jsonObject(value['data']));
      if(type == 'model.started' || type == 'model.completed')requiredString(jsonObject(value['data']),'assistantMessageID');
    }
    final next=jsonObject(jsonDecode(jsonEncode(state))),records=<Json>[];
    var instructions=_instructions;
    final now=DateTime.now().toUtc().toIso8601String();
    next['created'] ??= DateTime.parse(now).millisecondsSinceEpoch;
    next['updated']=DateTime.parse(now).millisecondsSinceEpoch;
    for(final value in values) {
      final data=jsonObject(value['data']),type=value['type'];
      next['sourceSeq']=(next['sourceSeq'] as int)+1;
      if(type == 'context.compacted') {next['window']=newId();next['contextStart']=next['sourceSeq'];}
      final record=<String,dynamic>{
        'seq':next['sourceSeq'],'id':newId(),'window_id':next['window'],'type':type,'created_at':now,'data':data};
      final pending=jsonObject(next['pendingInputs'] ?? {});
      if(type == 'input.pending')pending[data['id'] as String]=data;
      if(type == 'input.committed')pending.remove(data['message_id']);
      if(type == 'input.discarded')for(final id in data['ids'] as List) {pending.remove(id);}
      if(type == 'input.delivery' && pending[data['id']] is Map)pending[data['id']]['delivery']=data['delivery'];
      next['pendingInputs']=pending;
      if(type == 'model.completed')next['tokens']=sessionTokens(jsonObject(data['usage'] ?? {}));
      if(type == 'tool_runtime.started')next['runtimeID']=data['id'];
      if(type == 'turn.started')next['turnID']=record['id'];
      if(instructions != null)next['system']=instructions;
      record['session_events']=sessionEvents(taskId,record,next);
      instructions=next.remove('system') as String? ?? instructions;
      if(type == 'host_tool.completed')(next['toolMessages'] as Map?)?.remove(data['id']);
      if(type == 'tool.completed') {
        for(final part in data['item']?['content'] as List? ?? []) {
          if(part['type'] == 'tool_result')(next['toolMessages'] as Map?)?.remove(part['call_id']);
        }
      }
      records.add(record);
    }
    persistNative(records,{...metadata,if(instructions != _instructions)'_instructions':instructions},next);
    state=next;
    _instructions=instructions;
    return records;
  },category:'storage',attributes:{'storage.architecture':architecture,'storage.events':values.length});

  // Only small application state and changed settings cross the native commit
  // boundary. There is no retained Happen source-event log or old UI projection.
  void persistRuntime(Json next,Json changes) => traceSync('storage.adapter.state',() {
    for(final entry in changes.entries) {
      db.execute('''INSERT INTO metadata VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value''',
        [entry.key,jsonEncode(entry.value)]);
    }
    db.execute('INSERT INTO happen_runtime VALUES (1,?) ON CONFLICT(singleton) DO UPDATE SET data=excluded.data',[jsonEncode(next)]);
  },category:'storage');

  List<Json> modelContext() => nativeContext(after:state['contextStart'] as int? ?? 0);
  Json modelSnapshot() => {
    'input':modelContext(),'requestTools':metadata('request_tools'),'through':state['eventSeq'],
    'sourceThrough':lastSequence,'windowID':state['window'],'effectiveReasoning':metadata('effective_reasoning'),
    'tokens':state['tokens'],'created':state['created'],'updated':state['updated'],'archived':metadata('archived_at') != null,
  };
  List<Json> startToolRuntime(String id) {
    if(state['runtimeID'] == id)return [];
    final input=modelContext().map(ConversationItem.fromJson).toList();
    final completed=input.expand((item)=>item.content).where((part)=>part['type'] == 'tool_result').map((p)=>p['call_id']).toSet();
    return appendBatch([
      for(final call in input.expand((item)=>item.calls))if(!completed.contains(call.id))
        {'type':'tool.completed','data':{'item':ConversationItem.toolResult(call,
          'Interrupted before a durable result. Side effects may have occurred; inspect state before retrying.',isError:true).toJson()}},
      {'type':'tool_runtime.started','data':{'id':id}},
    ]);
  }
  Future<Object?> prepareSession({required CancellationToken cancellation}) async {
    cancellation.throwIfCancelled();prepareNative();return null;
  }
  Json inbox() => {'data':jsonObject(state['pendingInputs'] ?? {}).values.map((value)=>jsonObject(value)).toList()};
  Json? discardSessionInbox(String reason) {
    final ids=jsonObject(state['pendingInputs'] ?? {}).keys.toList();
    return ids.isEmpty ? null:append('input.discarded',{'ids':ids,'reason':reason});
  }
  Json? changeSessionInbox(String id,{String? delivery}) {
    final source=id.replaceFirst(RegExp(r'^msg_'),'');
    if(!jsonObject(state['pendingInputs'] ?? {}).containsKey(source))throw StateError('Message is no longer pending');
    return delivery == null ? append('input.discarded',{'ids':[source],'reason':'deleted'}):
      append('input.delivery',{'id':source,'delivery':delivery});
  }
  List<Json> commitSessionSteering(List<String> ids,{required String effort,required bool reasoningUpdates}) {
    final pending=jsonObject(state['pendingInputs'] ?? {});
    return appendBatch([for(final id in ids)if(pending[id] case final Json input)
      {'type':'input.committed','data':{'message_id':id,'delivery':'steer','item':ConversationItem.user(input['prompt'] as String).toJson()}}]);
  }
  Object? keyValue(String method,Json params) {
    final key=params['key'] as String?;
    if(method == 'get') {
      final row=db.select('SELECT value FROM kv WHERE key IS ?',[key]).firstOrNull;
      return row == null ? null:jsonDecode(row['value'] as String);
    }
    if(method == 'set') {
      final now=DateTime.now().millisecondsSinceEpoch;
      db.execute('INSERT INTO kv VALUES (?,?,?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value,time_updated=excluded.time_updated',
        [requiredString(params,'key'),jsonEncode(params['value']),now,now]);return null;
    }
    if(method == 'remove') {db.execute('DELETE FROM kv WHERE key IS ?',[key]);return null;}
    if(method == 'scan') {
      final prefix=params['prefix'] as String? ?? '',limit=(params['limit'] as int? ?? 100).clamp(1,1000);
      final rows=db.select("SELECT key,value FROM kv WHERE key >= ? AND substr(key,1,?) IS ? AND (? IS NULL OR key > ?) ORDER BY key LIMIT ?",
        [prefix,prefix.length,prefix,params['after'],params['after'],limit+1]);
      final selected=rows.take(limit).toList();
      return {'entries':[for(final row in selected){'key':row['key'],'value':jsonDecode(row['value'] as String)}],
        if(rows.length > limit)'next':selected.last['key']};
    }
    throw ArgumentError('Unknown KV operation $method');
  }
}

List<Json> contextItems(Json record) =>
    modelContextItems(record['type'] as String,jsonObject(record['data'])).map((item)=>item.toJson()).toList();
