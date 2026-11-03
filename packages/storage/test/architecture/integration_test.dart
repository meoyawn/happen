import 'dart:convert';
import 'dart:io';

import 'package:ai/ai.dart';
import 'package:protocol/protocol.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:storage/storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late TaskStore store;
  setUp(() {
    temp=Directory.systemTemp.createTempSync('happen-native-integration-');
    store=TaskStore(temp.path,'test-session');
  });
  tearDown(() {store.close();temp.deleteSync(recursive:true);});
  final config=<String,dynamic>{'provider':'openai','model':'gpt-6.1-terra','cwd':'/tmp','provider_settings':{'reasoning':'max'}};
  void seed() {store.append('task.created',config,metadata:{'config':config});}
  Json started(String id) => {'assistantMessageID':id};
  Json reply(String id,List<Json> output) => {'assistantMessageID':id,'output':output,'usage':{'input_tokens':4,'output_tokens':3}};
  final user=ConversationItem.user('Open and close https://example.com/').toJson();
  final answer=ConversationItem(role:'assistant',content:[
    {'type':'text','text':'Opening.'},
    {'type':'tool_call','id':'call-1','name':'exec','namespace':'functions','input':'await chrome.new_page({url:"https://example.com/"})','format':'text',
      'native':{'gpt':{'id':'ctc_test','type':'custom_tool_call','status':'completed'}}},
  ]).toJson();
  final result=ConversationItem(role:'tool',content:[
    {'type':'tool_result','call_id':'call-1','name':'exec','namespace':'functions','output':'page 2 closed','is_error':false},
  ]).toJson();
  test('CLI contract: exact model input, configuration and KV survive close and reopen',() {
    seed();store.append('input.committed',{'item':user});
    store.append('model.started',started('assistant-1'));
    store.appendBatch([
      {'type':'model.completed','data':reply('assistant-1',[answer])},
      {'type':'tool.started','data':{'call_id':'call-1','name':'exec','input':'source code'}},
    ]);
    store.append('host_tool.started',{'id':'host-1','parent_call_id':'call-1','name':'mcp__chrome_devtools__new_page','arguments':{'url':'https://example.com/'}});
    store.append('host_tool.completed',{'id':'host-1','parent_call_id':'call-1','name':'mcp__chrome_devtools__new_page','output':'page 2'});
    store.append('tool.completed',{'item':result});
    store.keyValue('set',{'key':'persisted','value':{'id':2}});
    expect(store.modelContext(),[user,answer,result]);
    final before=store.modelSnapshot();store.close();store=TaskStore(temp.path,'test-session',create:false);
    expect(store.modelContext(),[user,answer,result]);
    expect(store.modelSnapshot(),before);expect(store.metadata('config'),config);
    expect(store.keyValue('get',{'key':'persisted'}),{'id':2});
    expect(Directory('${temp.path}/tasks/test-session').listSync().whereType<File>().map((f)=>f.path.split('/').last),
      everyElement(isIn(['history.sqlite','history.sqlite-wal','history.sqlite-shm'])));
    expect(store.db.select("SELECT name FROM sqlite_master WHERE name IN ('events','conversation_events','conversation_parts','session_projection')"),isEmpty);
  });
  test('CLI contract: invalid caller batch leaves no new context or sequence',() {
    seed();final before=store.modelSnapshot();
    expect(()=>store.appendBatch([{'type':'input.committed','data':{'item':user}},{'data':{}}]),throwsA(anything));
    expect(store.modelSnapshot(),before);
    store.close();store=TaskStore(temp.path,'test-session',create:false);expect(store.modelSnapshot(),before);
  });
  test('CLI contract: durable tool intent is visible before invocation and result after completion',() {
    seed();store.append('input.committed',{'item':user});
    final reasoning=ConversationItem(role:'assistant',content:[
      {'type':'reasoning','text':'Planning','native':{'gpt':{'channel':'summary','type':'summary_text'}}},
    ],native:{'gpt':{'type':'reasoning','id':'rs_test','encrypted_content':'opaque_checkpoint'}}).toJson();
    store.append('model.started',started('assistant-1'));
    store.appendBatch([{'type':'model.completed','data':reply('assistant-1',[reasoning,answer])},
      {'type':'tool.started','data':{'call_id':'call-1','name':'exec','input':'source'}}]);
    final reader=sqlite3.open('${temp.path}/tasks/test-session/history.sqlite',mode:OpenMode.readOnly);
    try {
      final tables=reader.select("SELECT name FROM sqlite_master WHERE type IS 'table'").map((r)=>r['name']).toSet();
      final before=reader.select('PRAGMA data_version').single.values.single;
      store.append('host_tool.started',{'id':'host-1','parent_call_id':'call-1','name':'mcp__chrome_devtools__new_page','arguments':{'url':'https://example.com/'}});
      if(tables.contains('rollout_lines')) {
        // Codex's paginated rollout policy drops McpToolCallBegin, so this
        // transient notification must not cause a hidden adapter transaction.
        expect(reader.select('PRAGMA data_version').single.values.single,before);
      }
      if(tables.contains('tasks')) {
        final task=jsonDecode(reader.select("SELECT record FROM tasks WHERE json_extract(record,'\$.input.call.id') IS 'host-1'").single['record'] as String);
        expect(task['state']['status'],'running');expect(task['state']['checkpoint']['phase'],'execute');
      } else if(tables.contains('session_message')) {
        final data=jsonDecode(reader.select("SELECT data FROM session_message WHERE id IS 'assistant-1'").single['data'] as String);
        expect((data['content'] as List).where((p)=>p['id'] == 'host-1').single['state']['status'],'running');
      } else {
        expect(reader.select("SELECT line FROM rollout_lines WHERE json_extract(line,'\$.payload.type') IS 'custom_tool_call'"),isNotEmpty);
      }
      store.append('host_tool.completed',{'id':'host-1','parent_call_id':'call-1','name':'mcp__chrome_devtools__new_page','output':'page 2'});
      store.append('tool.completed',{'item':result});expect(store.modelContext().last,result);
      if(tables.contains('tasks')) {
        final row=reader.select("SELECT record FROM tasks WHERE json_extract(record,'\$.input.kind') IS 'model'").single;
        final task=jsonDecode(row['record'] as String);
        expect(task['version'],3);expect(task['state']['outcome']['result']['kind'],'model');
        final entry=jsonDecode(reader.select("SELECT record FROM entries WHERE json_extract(record,'\$.kind') IS 'pi.assistant'").single['record'] as String);
        expect(entry['model'],hasLength(1));expect(entry['model'][0]['usage']['input'],4);
        final content=entry['model'][0]['content'] as List;
        expect(content.first,containsPair('thinkingSignature',isA<String>()));
        final signature=jsonDecode(content.first['thinkingSignature'] as String);
        expect(signature['id'],'rs_test');expect(signature['encrypted_content'],'opaque_checkpoint');
        expect(signature['summary'],[{'type':'summary_text','text':'Planning'}]);
        expect(content.last['id'],'call-1|ctc_test');
        expect(task['input']['callId'],'call-1|ctc_test');
        final resultEntry=jsonDecode(reader.select("SELECT record FROM entries WHERE json_extract(record,'\$.kind') IS 'pi.tool-result'").single['record'] as String);
        expect(resultEntry['model'][0]['toolCallId'],'call-1|ctc_test');
        final usage=reader.select("SELECT content FROM document_revisions WHERE document_id IN (SELECT id FROM documents WHERE kind IS '\"pi.usage\"')").single;
        expect(jsonDecode(usage['content'] as String)['models']['openai/gpt-6.1-terra']['output'],3);
      } else if(tables.contains('rollout_lines')) {
        final item=jsonDecode(reader.select("SELECT item_json FROM thread_items WHERE item_type IS 'mcpToolCall'").single['item_json'] as String);
        expect(item['server'],'chrome_devtools');expect(item['tool'],'new_page');
        expect(item['durationMs'],isNonNegative);
        final agent=jsonDecode(reader.select(r"SELECT line FROM rollout_lines WHERE json_extract(line,'$.payload.item.type') IS 'AgentMessage'").single['line'] as String);
        expect(agent['payload']['item']['content'],[{'type':'Text','text':'Opening.'}]);
      }
    } finally {reader.close();}
  });
  test('CLI contract: compaction replaces the model window on reopen',() {
    seed();store.append('input.committed',{'item':user});
    final summary=ConversationItem.user('Summary of previous actions.').toJson();
    store.append('context.compacted',{'input':[summary],'summary':'Summary of previous actions.'});
    store.append('input.committed',{'item':user});
    expect(store.modelContext(),[summary,user]);
    store.close();store=TaskStore(temp.path,'test-session',create:false);expect(store.modelContext(),[summary,user]);
  });
}
